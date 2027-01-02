-- Local display only. Persist rendered public replies, never transport
-- envelopes, permission responses, session identifiers or private reasoning.
local Journal = require('llmfe.journal')
local scope = require('llmfe.scope')
local Project = require('llmfe.project')
local M, Log = {}, {}
Log.__index = Log

local function clean(text)
  if type(text) ~= 'string' or not scope.is_text(text) or Project.sensitive(text) then return '[redacted]' end
  if not text:find('\r', 1, true) and not text:find('\v', 1, true) and not text:find('\f', 1, true) then
    return text
  end
  return (text:gsub('\r\n', '\n'):gsub('[\r\v\f]', ' '))
end

local function label(text) return (clean(text):gsub('\n', ' ')) end
M.label = label

local function add(rows, prefix, text)
  if not text or text == '' then return end
  text = clean(text)
  -- A replacement can span a whole file. Defer line splitting and prefix
  -- allocation until the user actually opens the transcript.
  rows[#rows + 1] = text:find('\n', 1, true) and { prefix, text } or prefix .. text
end

local function cache(workspace, root)
  workspace.transcripts = workspace.transcripts or {}
  local state = workspace.transcripts[root]
  if not state then
    state = {
      active = {}, records = {}, session = workspace.group.primary,
      journal = workspace.config.memory.persist and Journal.open(root, 'activity') or nil,
    }
    workspace.transcripts[root] = state
  end
  return state
end

function M.new(workspace, root, path, instruction)
  local state = cache(workspace, root)
  local sec, usec = vim.uv.gettimeofday()
  local header = os.date('%Y-%m-%d %H:%M:%S', sec) .. '  ·  ' .. label(path ~= '' and path or '[buffer]')
  local record = { stamp = ('%010d.%06d'):format(sec, usec), lines = { header .. '  ·  running' } }
  add(record.lines, '❯ ', instruction)
  local log = setmetatable({ state = state, record = record, header = header }, Log)
  state.active[log] = true
  return log
end

local function location(item)
  local path = item.path ~= '' and label(item.path) or '[buffer]'
  local suffix = item.last ~= item.line and '–' .. item.last or ''
  return path .. ':' .. item.line .. suffix
end

local function query(q)
  local path = q.path
  if q.line > 0 then path = path .. ':' .. q.line end
  local parts = { q.op }
  if q.query ~= '' then parts[#parts + 1] = label(q.query) end
  if path ~= '' or q.op == 'list' then parts[#parts + 1] = path ~= '' and label(path) or '.' end
  if q.count > 0 then parts[#parts + 1] = 'count ' .. q.count end
  if q.offset > 0 then parts[#parts + 1] = 'offset ' .. q.offset end
  return '  ' .. table.concat(parts, '  ')
end

local function target(turn, id)
  local name = turn.paths[id] or id
  return name == '' and '[buffer]' or label(name)
end

local function response(rows, turn, value)
  for _, q in ipairs(value.queries or {}) do rows[#rows + 1] = query(q) end
  for _, e in ipairs(value.proposal and value.proposal.edits or {}) do
    -- The protocol envelope is decoded before individual edits are validated.
    if type(e) == 'table' and type(e.target) == 'string' and type(e.before) == 'string'
        and type(e.after) == 'string' and vim.tbl_count(e) == 3 then
      rows[#rows + 1] = '  edit  ' .. target(turn, e.target)
      add(rows, '- ', e.before)
      add(rows, '+ ', e.after)
    else
      rows[#rows + 1] = '  ! invalid edit'
    end
  end
  for _, item in ipairs(value.required_targets or {}) do
    rows[#rows + 1] = '  scope  ' .. location(item)
    add(rows, '    dependency  ', item.dependency)
    add(rows, '    evidence  ', item.evidence)
    add(rows, '    change  ', item.correction)
  end
  for _, item in ipairs(value.findings or {}) do
    rows[#rows + 1] = '  ' .. item.severity .. '  ' .. location(item)
    add(rows, '    cause  ', item.cause)
    add(rows, '    impact  ', item.consequence)
    add(rows, '    evidence  ', item.evidence)
    add(rows, '    fix  ', item.correction)
  end
  for _, s in ipairs(value.assumptions or {}) do add(rows, '  ~ ', s) end
  for _, s in ipairs(value.questions or {}) do add(rows, '  ? ', s) end
  if value.invalid_verification then rows[#rows + 1] = '  ? invalid verification entry ignored' end
  for i, item in ipairs(value.verification or {}) do
    local path = item.target ~= '' and '  ' .. target(turn, item.target) or ''
    local unmapped = value.unmapped and value.unmapped[i]
    if unmapped then path = '  ? unmapped verification target  ' .. label(unmapped) end
    rows[#rows + 1] = '  criterion  ' .. item.kind .. path
    add(rows, '    requirement  ', item.requirement)
    add(rows, '    condition  ', item.condition)
    add(rows, '    example  ', item.example)
    add(rows, '    expected  ', item.expected)
  end
end

local names = {
  generate = 'Generate', correct = 'Correction',
  self_review = 'Self review', independent_review = 'Independent review',
}

-- Native transports emit public text deltas between tool events. Keep
-- chunks until a boundary so a split secret is redacted as a whole.
function Log:public(text)
  if self.closed then return end
  self.deltas = self.deltas or {}
  self.deltas[#self.deltas + 1] = text
end

function Log:event(prefix, text, progress)
  if self.closed then return end
  if progress and progress == self.progress then table.remove(self.record.lines) end
  self.progress = progress
  if self.deltas then
    add(self.record.lines, '  ', table.concat(self.deltas))
    self.deltas = nil
  end
  add(self.record.lines, prefix, text)
end

-- Expand just the selected revision on demand. Its code stays in the
-- review, outside the persistent log, even for a whole-file replacement.
function M.evidence(h)
  local ev = h.evidence[h.variant]
  local title = ('› %s:%d  ·  %d/%d'):format(label(h.target.relative), ev.line or h.first + 1, h.variant, #h.variants)
  local rows = { '', title }
  if ev.format_detail then rows[#rows + 1] = '  ' .. ev.format_detail end
  for _, part in ipairs({ { '- ', h.old }, { '+ ', h.variants[h.variant] } }) do
    if #part[2] > 0 then
      local code = clean(table.concat(part[2], '\n'))
      for line in vim.gsplit(code, '\n', { plain = true }) do rows[#rows + 1] = part[1] .. line end
    end
  end
  rows[#rows + 1] = '  ' .. label(ev.note or '?')
  for _, ref in ipairs(ev.refs) do
    rows[#rows + 1] = ('  ↳ %s:%d  %s'):format(label(ref.path), ref.line, label(ref.text or ''))
  end
  return rows
end

function Log:start(stage, paths)
  if self.closed then return end
  if self.turn then self:answer() end
  self.turn = { paths = paths, text = {}, commentary = {}, heading = '› ' .. names[stage] }
end

function Log:append(text, kind)
  local turn = self.turn
  if not turn or type(text) ~= 'string' or text == '' then return end
  local parts = kind == 'commentary' and turn.commentary or not kind and turn.text
  if parts then parts[#parts + 1] = text end
end

-- While a structured response is incomplete, show its current decoded
-- field. The authoritative complete reply replaces it at turn end.
function Log:preview(message)
  if self.turn then self.turn.preview = message end
end

local function show(rows, turn, live, value, output)
  local start = #rows + 1
  rows[start] = turn.heading
  add(rows, '  ', table.concat(turn.commentary))
  if value then
    -- A provider can finish a turn before the plugin validates a single
    -- edit. Only the request header describes the outcome of validation.
    local status = value.status
    if status == 'complete' then status = nil end
    if #(value.required_targets or {}) > 0 and status ~= 'invalid' then
      status = 'scope request'
    elseif not status and value.proposal and #value.proposal.edits > 0 then
      status = 'proposal'
    end
    if status then rows[start] = rows[start] .. '  ·  ' .. status end
    if value.risk then rows[start] = rows[start] .. '  ·  ' .. value.risk .. ' risk' end
    response(rows, turn, value)
    if #rows == start and rows[start] == turn.heading then rows[start] = rows[start] .. '  ·  ∅' end
  elseif live then
    add(rows, '  ', turn.preview or table.concat(turn.text))
  elseif type(output) == 'string' and not output:match('^%s*[%[{<\x60]') then
    -- A provider can answer in plain language instead of the requested JSON.
    add(rows, '  ', output)
  elseif output ~= nil then
    rows[#rows + 1] = '  ! invalid response'
  end
end

function Log:answer(value, output)
  if not self.turn then return end
  show(self.record.lines, self.turn, false, value, output)
  self.turn = nil
end

function Log:finish(status)
  if self.closed then return end
  self:answer()
  self:event()
  self.closed = true
  local state, record = self.state, self.record
  state.active[self] = nil
  record.lines[1] = self.header .. '  ·  ' .. label(status)
  if status == '! scope' then record.lines[#record.lines + 1] = '! scope  ·  no edit applied' end
  if state.journal then
    if state.journal:append(record) then
      -- Defer reading previous sessions until the user opens the history.
      if not state.loaded then return end
    else
      state.session.warning = 'state'
    end
  end
  state.records[#state.records + 1] = record
end

local function valid_text(text)
  return type(text) == 'string' and not text:find('[\r\v\f]') and scope.is_text(text)
    and not Project.sensitive(text)
end

local function valid(record)
  if type(record) ~= 'table' or type(record.stamp) ~= 'string' or not record.stamp:match('^%d+%.%d+$')
      or not vim.islist(record.lines) or #record.lines == 0 then return false end
  for _, line in ipairs(record.lines) do
    if type(line) == 'table' then
      if not vim.islist(line) or #line ~= 2 or not valid_text(line[2]) then return false end
      line = line[1]
    end
    if not valid_text(line) or line:find('\n', 1, true) then return false end
  end
  return true
end

-- Completed blocks are immutable. While the panel is live, reuse the rows
-- already rendered before the first changed block, including large diffs.
function M.lines(workspace, root, previous, focus)
  local state = cache(workspace, root)
  if not focus and state.journal and not state.loaded then
    local ok = state.journal:read(function(entry)
      if valid(entry) then state.records[#state.records + 1] = entry end
    end)
    if not ok then state.session.warning = 'state' end
    state.loaded = true
  end
  local records = {}
  local function current(log)
    local rows = vim.list_extend({}, log.record.lines)
    if log.turn then show(rows, log.turn, true) end
    if log.deltas then add(rows, '  ', table.concat(log.deltas)) end
    records[#records + 1] = { stamp = log.record.stamp, lines = rows }
  end
  if focus then
    if focus.state == state then current(focus) end
  else
    vim.list_extend(records, state.records)
    for log in pairs(state.active) do current(log) end
    table.sort(records, function(a, b) return a.stamp < b.stamp end)
  end
  local rows, offset, snapshot = {}, 0, { blocks = {}, ends = {} }
  local function append(block)
    local i = #snapshot.blocks + 1
    snapshot.blocks[i] = block
    if previous and previous.blocks[i] == block then
      offset = previous.ends[i]
    else
      previous = nil
      if type(block) == 'string' then
        rows[#rows + 1] = block
      else
        for line in vim.gsplit(block[2], '\n', { plain = true }) do rows[#rows + 1] = block[1] .. line end
      end
    end
    snapshot.ends[i] = offset + #rows
  end
  for _, entry in ipairs(records) do
    if #snapshot.blocks > 0 then append('') end
    for _, block in ipairs(entry.lines) do append(block) end
  end
  return rows, offset, snapshot
end

function M.forget(workspace, root)
  local state = workspace.transcripts and workspace.transcripts[root]
  if state then
    for log in pairs(state.active) do log.closed, log.turn = true, nil end
    workspace.transcripts[root] = nil
  end
  return Journal.open(root, 'activity'):forget()
end

return M
