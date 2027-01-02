local M = {}

local printable = vim.lpeg.R('\9\13', ' \126', '\128\255') ^ 0 * -vim.lpeg.P(1)

-- This pure function also runs on libuv workers. Keep the input intact so
-- assignments split across lines are checked just like single-line ones.
local function secrets(text)
  if text:find('BEGIN ', 1, true) and text:find('BEGIN [A-Z ]*PRIVATE KEY')
    or text:find('://', 1, true) and text:find('://[^%s/:]+:[^%s/]+@') then return true end
  if text:find('gh', 1, true) or text:find('github_pat_', 1, true) or text:find('sk-', 1, true)
    or text:find('AKIA', 1, true) or text:find('xox', 1, true) then
    for _, prefix in ipairs({ 'gh[pousr]_', 'github_pat_', '%f[%w]sk%-', 'AKIA', 'xox[abprs]%-' }) do
      for value in text:gmatch(prefix .. '([%w_%-]+)') do
        if #value >= 16 then return true end
      end
    end
  end
  if not text:find(':', 1, true) and not text:find('=', 1, true) then return false end
  local secret_keys = { 'apikey', 'password', 'secret', 'accesstoken', 'authtoken', 'privatekey' }
  -- Anchor on token boundaries. Reattempting a greedy match at each byte
  -- of a long identifier would make validation quadratic.
  for name, value in text:gmatch([=[%f[%w_%-]([%w_%-]+)["']?%s*[:=]%s*["']?([^%s",'{};]+)]=]) do
    if #value >= 12 and value:match('^[%w_+%./=%-]+$') then
      local key = name:lower():gsub('[_%-]', '')
      for _, suffix in ipairs(secret_keys) do
        if key:sub(-#suffix) == suffix then return true end
      end
    end
  end
  return false
end

M.printable = printable
M.secrets = secrets

local function asset_candidates()
  local l = vim.lpeg
  local id = l.R('az', 'AZ', '09') + l.S('_-')
  local space = l.R('\0\32') + l.S('\127')
  local url = l.P('://') * (1 - space - l.S('/:')) ^ 1 * ':' * (1 - space - l.S('/@')) ^ 0 * '@'
  local assignment = l.S(':=') * space ^ 0 * l.S([["']]) ^ -1 * (id + l.S('+./=')) ^ 12
  local token_start = l.S('gAsx')
  local marker = l.P('BEGIN') + url + assignment + token_start * id ^ 16
  local skip = (1 - l.S(':=B') - token_start) ^ 0
  return skip * (-marker * 1 * skip) ^ 0 * marker
end

local candidates
function M.asset(raw)
  if printable:match(raw) then return secrets(raw) end
  candidates = candidates or asset_candidates()
  if not candidates:match(raw) then return false end
  return secrets((raw:gsub('[%z\1-\8\14-\31\127]', ' ')))
end

local sanitize = {}
for byte = 0, 255 do
  sanitize[byte] = (byte <= 8 or (byte >= 14 and byte <= 31) or byte == 127) and 32 or byte
end
local function alnum(byte)
  return (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
end
local function key_byte(byte) return alnum(byte) or byte == 95 or byte == 45 end
local function marker_byte(byte) return key_byte(byte) or byte == 43 or byte == 46 or byte == 47 or byte == 61 end
local function space_byte(byte) return byte == 32 or (byte >= 9 and byte <= 13) end
local function quote_byte(byte) return byte == 34 or byte == 39 end
local function value_end(byte)
  return space_byte(byte) or byte == 34 or byte == 39 or byte == 44 or byte == 59 or byte == 123 or byte == 125
end
local function value_byte(byte)
  return alnum(byte)
    or byte == 95
    or byte == 43
    or byte == 46
    or byte == 47
    or byte == 61
    or byte == 45
end
local suffixes = {}
for _, value in ipairs({ 'apikey', 'password', 'secret', 'accesstoken', 'authtoken', 'privatekey' }) do
  local bytes = {}
  for index = 1, #value do bytes[index] = value:byte(index) end
  suffixes[#suffixes + 1] = bytes
end
local github = { 103, 105, 116, 104, 117, 98, 95, 112, 97, 116, 95 }
local private_bytes = { 80, 82, 73, 86, 65, 84, 69, 32, 75, 69, 89 }
local repeated, repeated_count = {}, 0
local function uniform(chunk, byte)
  local key = byte .. ':' .. #chunk
  local expected = repeated[key]
  if not expected then
    if repeated_count >= 8 then
      repeated, repeated_count = {}, 0
    end
    expected = string.rep(string.char(byte), #chunk)
    repeated[key] = expected
    repeated_count = repeated_count + 1
  end
  return chunk == expected
end

local function key_suffix(ring, length, position)
  for _, suffix in ipairs(suffixes) do
    local count = #suffix
    if length >= count then
      local match, index = true, position
      for offset = count, 1, -1 do
        if ring[index] ~= suffix[offset] then
          match = false
          break
        end
        index = index == 1 and 11 or index - 1
      end
      if match then return true end
    end
  end
  return false
end

-- The same detection as asset(), incrementally. Chunk boundaries do not
-- change the result, and memory stays bounded for large assets.
function M.asset_scanner()
  local state = {
    printable = true,
    candidates = false,
    secrets = false,
    begin = 0,
    colon = 0,
    url_phase = 0,
    url_name = 0,
    assignment = 0,
    assignment_count = 0,
    run = 0,
    run_start = 0,
    private_begin = 0,
    private_active = false,
    private_key = 0,
    secret_colon = 0,
    secret_url = 0,
    secret_name = 0,
    secret_pass = 0,
    github_gh = 0,
    github_pat = 0,
    github_sk = 0,
    github_akia = 0,
    github_xox = 0,
    active = { -1, -1, -1, -1, -1 },
    previous_alnum = false,
    assignment_state = 0,
    previous_key = false,
    ring = {},
    ring_length = 0,
    ring_position = 0,
    key_ok = false,
    value_length = 0,
    value_ok = false,
  }

  function state:update(chunk)
    local printable, candidates, secrets = self.printable, self.candidates, self.secrets
    local begin, colon, url_phase, url_name = self.begin, self.colon, self.url_phase, self.url_name
    local assignment, assignment_count = self.assignment, self.assignment_count
    local run, run_start = self.run, self.run_start
    local private_begin, private_active, private_key = self.private_begin, self.private_active, self.private_key
    local secret_colon, secret_url, secret_name, secret_pass =
      self.secret_colon, self.secret_url, self.secret_name, self.secret_pass
    local github_gh, github_pat, github_sk, github_akia, github_xox =
      self.github_gh, self.github_pat, self.github_sk, self.github_akia, self.github_xox
    local active = self.active
    local previous_alnum = self.previous_alnum
    local assignment_state, previous_key = self.assignment_state, self.previous_key
    local ring, ring_length, ring_position = self.ring, self.ring_length, self.ring_position
    local key_ok, value_length, value_ok = self.key_ok, self.value_length, self.value_ok
    local limit = #chunk
    if limit > 64 then
      local first = chunk:byte(1)
      if (first == 0 or first == 32 or alnum(first)) and uniform(chunk, first) then limit = 64 end
    end

    for index = 1, limit do
      local raw = chunk:byte(index)
      local byte = sanitize[raw]
      if byte ~= raw then printable = false end

      if not candidates then
        if begin == 0 then
          if raw == 66 then begin = 1 end
        elseif begin == 1 then
          if raw == 69 then begin = 2 elseif raw == 66 then begin = 1 else begin = 0 end
        elseif begin == 2 then
          if raw == 71 then begin = 3 elseif raw == 66 then begin = 1 else begin = 0 end
        elseif begin == 3 then
          if raw == 73 then begin = 4 elseif raw == 66 then begin = 1 else begin = 0 end
        elseif begin == 4 then
          if raw == 78 then
            candidates, begin = true, 0
          elseif raw == 66 then begin = 1 else begin = 0 end
        end
      end

      if not candidates then
        local found = false
        if colon == 0 then
          if raw == 58 then colon = 1 end
        elseif colon == 1 then
          if raw == 47 then colon = 2 elseif raw == 58 then colon = 1 else colon = 0 end
        elseif colon == 2 then
          if raw == 47 then colon, found = 0, true
          elseif raw == 58 then colon = 1 else colon = 0 end
        end
        if found then
          url_phase, url_name = 1, 0
        elseif url_phase == 1 then
          if not (raw <= 32 or raw == 127) and raw ~= 47 and raw ~= 58 then
            url_name = 1
          elseif raw == 58 and url_name >= 1 then
            url_phase = 2
          else
            url_phase = 0
          end
        elseif url_phase == 2 then
          if raw == 64 then
            candidates, url_phase = true, 0
          elseif (raw <= 32 or raw == 127) or raw == 47 then
            url_phase = 0
          end
        end
      end

      if not candidates then
        if assignment == 0 then
          if raw == 58 or raw == 61 then assignment, assignment_count = 1, 0 end
        elseif assignment == 1 then
          if raw <= 32 or raw == 127 then
          elseif quote_byte(raw) then
            assignment, assignment_count = 2, 0
          elseif marker_byte(raw) then
            assignment, assignment_count = 2, 1
          elseif raw == 58 then
            assignment, assignment_count = 1, 0
          else
            assignment = 0
          end
        else
          if marker_byte(raw) then
            assignment_count = assignment_count + 1
            if assignment_count >= 12 then candidates, assignment = true, 0 end
          elseif raw == 58 then
            assignment, assignment_count = 1, 0
          else
            assignment = 0
          end
        end
      end

      if not candidates then
        if key_byte(raw) then
          run = run + 1
          if run_start == 0 and (raw == 103 or raw == 65 or raw == 115 or raw == 120) then
            run_start = run
          end
          if run_start ~= 0 and run - run_start >= 16 then candidates = true end
        else
          run, run_start = 0, 0
        end
      end

      if not secrets then
        if private_begin == 0 then
          if byte == 66 then private_begin = 1 end
        elseif private_begin == 1 then
          if byte == 69 then private_begin = 2 elseif byte == 66 then private_begin = 1 else private_begin = 0 end
        elseif private_begin == 2 then
          if byte == 71 then private_begin = 3 elseif byte == 66 then private_begin = 1 else private_begin = 0 end
        elseif private_begin == 3 then
          if byte == 73 then private_begin = 4 elseif byte == 66 then private_begin = 1 else private_begin = 0 end
        elseif private_begin == 4 then
          if byte == 78 then private_begin = 5 elseif byte == 66 then private_begin = 1 else private_begin = 0 end
        else
          if byte == 32 then
            private_begin, private_active, private_key = 0, true, 0
          elseif byte == 66 then
            private_begin = 1
          else
            private_begin = 0
          end
        end
        if private_active then
          if (byte >= 65 and byte <= 90) or byte == 32 then
            if byte == private_bytes[private_key + 1] then
              private_key = private_key + 1
              if private_key == 11 then secrets = true end
            elseif byte == 80 then
              private_key = 1
            else
              private_key = 0
            end
          else
            private_active, private_key = false, 0
          end
        end

        if not secrets then
          local found = false
          if secret_colon == 0 then
            if byte == 58 then secret_colon = 1 end
          elseif secret_colon == 1 then
            if byte == 47 then secret_colon = 2 elseif byte == 58 then secret_colon = 1 else secret_colon = 0 end
          elseif secret_colon == 2 then
            if byte == 47 then
              secret_colon, found = 0, true
            elseif byte == 58 then
              secret_colon = 1
            else
              secret_colon = 0
            end
          end
          if found then
            secret_url, secret_name, secret_pass = 1, 0, 0
          elseif secret_url == 1 then
            if not space_byte(byte) and byte ~= 47 and byte ~= 58 then
              secret_name = 1
            elseif byte == 58 and secret_name >= 1 then
              secret_url, secret_pass = 2, 0
            else
              secret_url = 0
            end
          elseif secret_url == 2 then
            if byte == 64 then
              if secret_pass >= 1 then secrets = true end
              secret_url = 0
            elseif not space_byte(byte) and byte ~= 47 then
              secret_pass = 1
            else
              secret_url = 0
            end
          end
        end

        if not secrets then
          if key_byte(byte) then
            for kind = 1, 5 do
              local count = active[kind]
              if count >= 0 then
                count = count + 1
                if count >= 16 then secrets = true end
                active[kind] = count
              end
            end
          else
            for kind = 1, 5 do active[kind] = -1 end
          end
          if not secrets then
            local value = github_gh
            if value == 0 then
              if byte == 103 then value = 1 end
            elseif value == 1 then
              if byte == 104 then
                value = 2
              elseif byte == 103 then
                value = 1
              else
                value = 0
              end
            elseif value == 2 then
              if byte == 112 or byte == 111 or byte == 117 or byte == 115 or byte == 114 then
                value = 3
              elseif byte == 103 then
                value = 1
              else
                value = 0
              end
            elseif byte == 95 then
              value = 0
              if active[1] < 0 then active[1] = 0 end
            elseif byte == 103 then
              value = 1
            else
              value = 0
            end
            github_gh = value

            value = github_pat
            if byte == github[value + 1] then
              value = value + 1
              if value == 11 then
                value = 0
                if active[2] < 0 then active[2] = 0 end
              end
            elseif byte == 103 then
              value = 1
            else
              value = 0
            end
            github_pat = value

            value = github_sk
            if value == 0 then
              if byte == 115 and not previous_alnum then value = 1 end
            elseif value == 1 then
              if byte == 107 then value = 2 elseif byte == 115 and not previous_alnum then value = 1 else value = 0 end
            elseif byte == 45 then
              value = 0
              if active[3] < 0 then active[3] = 0 end
            elseif byte == 115 and not previous_alnum then
              value = 1
            else
              value = 0
            end
            github_sk = value

            value = github_akia
            if value == 0 then
              if byte == 65 then value = 1 end
            elseif value == 1 then
              if byte == 75 then value = 2 elseif byte == 65 then value = 1 else value = 0 end
            elseif value == 2 then
              if byte == 73 then value = 3 elseif byte == 65 then value = 1 else value = 0 end
            elseif byte == 65 then
              value = 1
              if active[4] < 0 then active[4] = 0 end
            else
              value = 0
            end
            github_akia = value

            value = github_xox
            if value == 0 then
              if byte == 120 then value = 1 end
            elseif value == 1 then
              if byte == 111 then value = 2 elseif byte == 120 then value = 1 else value = 0 end
            elseif value == 2 then
              if byte == 120 then value = 3 else value = 0 end
            elseif value == 3 then
              if byte == 97 or byte == 98 or byte == 112 or byte == 114 or byte == 115 then
                value = 4
              elseif byte == 120 then
                value = 1
              else
                value = 0
              end
            elseif byte == 45 then
              value = 0
              if active[5] < 0 then active[5] = 0 end
            elseif byte == 120 then
              value = 1
            else
              value = 0
            end
            github_xox = value
          end
          previous_alnum = alnum(byte)
        end
      end

      if not secrets then
        local consumed = false
        if assignment_state == 1 then
          if key_byte(byte) then
            if byte ~= 95 and byte ~= 45 then
              local lower = (byte >= 65 and byte <= 90) and byte + 32 or byte
              ring_position = ring_position % 11 + 1
              ring[ring_position] = lower
              if ring_length < 11 then ring_length = ring_length + 1 end
            end
            consumed = true
          else
            assignment_state = 2
          end
        elseif assignment_state == 0 then
          if key_byte(byte) and not previous_key then
            assignment_state, ring_length, ring_position = 1, 0, 0
            if byte ~= 95 and byte ~= 45 then
              local lower = (byte >= 65 and byte <= 90) and byte + 32 or byte
              ring_position, ring[1], ring_length = 1, lower, 1
            end
            consumed = true
          end
        end
        if not consumed then
          if assignment_state == 2 then
            if space_byte(byte) then
              assignment_state = 7
            elseif quote_byte(byte) then
              assignment_state = 3
            elseif byte == 58 or byte == 61 then
              key_ok = key_suffix(ring, ring_length, ring_position)
              assignment_state = 4
            elseif key_byte(byte) and not previous_key then
              assignment_state, ring_length, ring_position = 1, 0, 0
              if byte ~= 95 and byte ~= 45 then
                local lower = (byte >= 65 and byte <= 90) and byte + 32 or byte
                ring_position, ring[1], ring_length = 1, lower, 1
              end
            else
              assignment_state = 0
            end
          elseif assignment_state == 3 or assignment_state == 7 then
            if space_byte(byte) then
              assignment_state = 7
            elseif byte == 58 or byte == 61 then
              key_ok = key_suffix(ring, ring_length, ring_position)
              assignment_state = 4
            elseif key_byte(byte) and not previous_key then
              assignment_state, ring_length, ring_position = 1, 0, 0
              if byte ~= 95 and byte ~= 45 then
                local lower = (byte >= 65 and byte <= 90) and byte + 32 or byte
                ring_position, ring[1], ring_length = 1, lower, 1
              end
            else
              assignment_state = 0
            end
          elseif assignment_state == 4 then
            if space_byte(byte) then
            elseif quote_byte(byte) then
              assignment_state = 5
            elseif not value_end(byte) then
              assignment_state, value_length, value_ok = 6, 1, value_byte(byte)
            else
              assignment_state = 0
            end
          elseif assignment_state == 5 then
            if not value_end(byte) then
              assignment_state, value_length, value_ok = 6, 1, value_byte(byte)
            else
              assignment_state = 0
            end
          elseif assignment_state == 6 then
            if not value_end(byte) then
              if value_length < 12 then value_length = value_length + 1 end
              if value_ok and not value_byte(byte) then value_ok = false end
            else
              if value_ok and value_length >= 12 and key_ok then secrets = true end
              assignment_state = 0
            end
          end
        end
        previous_key = key_byte(byte)
      end

      if candidates and secrets then
        self.printable, self.candidates, self.secrets = printable, true, true
        return true
      end
    end

    self.printable, self.candidates, self.secrets = printable, candidates, secrets
    self.begin, self.colon, self.url_phase, self.url_name = begin, colon, url_phase, url_name
    self.assignment, self.assignment_count = assignment, assignment_count
    self.run, self.run_start = run, run_start
    self.private_begin, self.private_active, self.private_key = private_begin, private_active, private_key
    self.secret_colon, self.secret_url, self.secret_name, self.secret_pass =
      secret_colon, secret_url, secret_name, secret_pass
    self.github_gh, self.github_pat, self.github_sk, self.github_akia, self.github_xox =
      github_gh, github_pat, github_sk, github_akia, github_xox
    self.previous_alnum = previous_alnum
    self.assignment_state, self.previous_key = assignment_state, previous_key
    self.ring_length, self.ring_position = ring_length, ring_position
    self.key_ok, self.value_length, self.value_ok = key_ok, value_length, value_ok
    return false
  end

  function state:finish()
    if self.assignment_state == 6 and self.value_ok and self.value_length >= 12 and self.key_ok then
      self.secrets = true
    end
    if self.printable then return self.secrets end
    return self.candidates and self.secrets
  end

  return state
end

return M
