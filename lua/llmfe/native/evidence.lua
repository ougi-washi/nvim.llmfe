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

function M.resolve(view, requests)
  local files = require('llmfe.native_files')
  local stamp = require('llmfe.inventory').stamp
  local cache, lines, stale = {}, {}, false
  local function read(file)
    local info = vim.uv.fs_lstat(file)
    if not info or info.type ~= 'file' or info.nlink ~= 1 then return end
    local raw = files.read(file, stamp(info))
    if not scope.is_text(raw) or project.sensitive(raw) then return end
    raw = raw:gsub('^\239\187\191', ''):gsub('\r\n', '\n'):gsub('\n$', '')
    return vim.split(raw, '\n', { plain = true })
  end
  for i, ref in ipairs(requests) do
    local path = ref.path
    if not cache[path] then
      cache[path] = {}
      if not scope.excluded(path, view.exclude) then
        local ok, rows = pcall(files.at, view.path, path, false, read)
        if ok and rows then cache[path] = rows end
        local key = view.written[path] or view.stamps[path]
        if key and stamp(vim.uv.fs_lstat(view.root .. '/' .. path)) ~= key then stale = true end
      end
    end
    lines[i] = cache[path][ref.line] or false
  end
  return { lines = lines, stale = stale, read_bytes = view.filter.bytes() }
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
  local defects, pass, pending = {}, false, {}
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
        local path, row = location(proof, run.edit.plan)
        ev.note, ev.refs, ev.line = note, {}, line
        pending[ev] = path and { path = path, line = row, last = row, relation = 'review' } or nil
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
    if row == 'BLOCKED' then return defects, false, pending end
  end
  return defects, pass or #defects > 0, pending
end

function M.attach(run, pending, done)
  local owners, refs = {}, {}
  for ev, ref in pairs(pending or {}) do
    owners[#owners + 1], refs[#refs + 1] = ev, ref
  end
  return run.ws:evidence(refs, function(err, result)
    if run.cancelled then return end
    if result then
      if result.stale and run.batch then run.batch.changed = true end
      run.report.metrics.read_bytes = result.read_bytes
      for i, line in ipairs(result.lines) do
        if line then
          local ref = refs[i]
          ref.text = line
          owners[i].refs, run.refs[#run.refs + 1] = { ref }, ref
        end
      end
    end
    done(err)
  end)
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
