-- Public, optional reviewer annotations. A location belongs to exactly one
-- hunk in the reviewed revision. Never attach a file-wide guess to siblings.
local scope = require('llmfe.scope')
local project = require('llmfe.project')
local M = {}

local function location(value, plan)
  local path, n = vim.trim(value):gsub('`', ''):match('^(.-):(%d+)$')
  if not path then return end
  path = scope.relative(plan.root, path) or path:gsub('^%./', '')
  local line = tonumber(n)
  if line and line > 0 and not scope.excluded(path, plan.exclude) then return path, line end
end

local function reference(run, value, cache)
  local path, line = location(value, run.edit.plan)
  if not path then return end
  if not cache[path] then
    local file = vim.fs.joinpath(run.ws.path, path)
    if not scope.allowed(run.ws.path, file, run.edit.plan.exclude) then return end
    local text = scope.read(file)
    if not text or project.sensitive(text) then return end
    cache[path] = vim.split(text, '\n', { plain = true })
  end
  if not cache[path][line] then return end
  return { path = path, line = line, last = line, relation = 'review', text = cache[path][line] }
end

local function find(run, name, line)
  if not run.seen[name] then return end
  local match
  for _, h in ipairs(run.edit.hunks or {}) do
    if h.target.relative == name and line > h.first and line <= math.max(h.first + 1, h.last) then
      if match then return end
      match = h
    end
  end
  return match
end

function M.read(run, text)
  local defects, pass, cache = {}, false, {}
  local r = run.report
  if type(text) ~= 'string' or not scope.is_text(text) or project.sensitive(text) then
    return defects, false
  end
  for raw in vim.gsplit(text, '\n', { plain = true }) do
    local row = vim.trim(raw):gsub('^[-*]%s+', ''):gsub('%*%*', '')
    local address, note, proof = row:match('^WHY%s+(.-)%s*|%s*(.-)%s*|%s*(.+)$')
    if address and note:find('%S') then
      local name, line = location(address, run.edit.plan)
      local h = name and find(run, name, line)
      if h then
        local ev = h.evidence[#h.variants]
        local ref = reference(run, proof, cache)
        ev.note, ev.refs, ev.line = note, ref and { ref } or {}, line
        if ref then run.refs[#run.refs + 1] = ref end
        ev.revision = run.fingerprint
      end
    end
    local where, defect = row:match('^FIX%s+(.-)%s*|%s*(.+)$')
    if where then
      local name, line = location(where, run.edit.plan)
      if name and defect:find('%S') then
        defects[#defects + 1] = name .. ':' .. line .. '  ' .. defect
        r.findings[#r.findings + 1] = {
          path = name,
          line = line,
          last = line,
          message = defect,
          severity = 'error',
          source = 'review',
        }
      end
    end
    if row == 'PASS' then pass = true end
    if row == 'BLOCKED' then return defects, false end
  end
  return defects, pass or #defects > 0
end

-- A verified hint requires explicit check coverage of this hunk, a known
-- evidence location and the same saved/unsaved versions that actually ran.
function M.hint(edit, h, stale)
  local ev = h.evidence[h.variant]
  local ref = ev.refs[1]
  local note = ev.note or h.target.relative .. ':' .. (h.first + 1)
  if ev.blank_file then
    note = note .. (ev.format.eol and '  ·  ↵' or '  ·  0 B')
  elseif ev.format_detail then
    note = ev.format_detail .. '  ·  ' .. note
  end
  local proof = ref and (ref.path .. ':' .. ref.line) or '?'
  local checked = edit.plan.native.verified
  local verified = checked
    and checked.mapped[ev]
    and ref
    and not stale
    and not h.conflict
    and h.visible == h.variant
    and checked.guard:current(ref.path)
  return { note = note, proof = proof, verified = verified == true, pending = edit.run and not ev.note }
end

return M
