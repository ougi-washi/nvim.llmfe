-- An inline view of public model output. The complete response travels
-- separately through the normal protocol decoder and validation pipeline.
local scope = require('llmfe.scope')
local inspector = require('llmfe.inspector')
local Activity = {}
Activity.__index = Activity

local stages = {
  generate = '…', self_review = 'review', independent_review = 'independent review', correct = 'correct',
}
local fields = {
  before = '−', after = '+', cause = '!', consequence = '!', correction = '↻',
  dependency = '↔', evidence = '↳', questions = '?', assumptions = '~',
  requirement = '◇', condition = '◇', expected = '◇', example = '◇',
}
local escapes = { n = '\n', r = '\n', t = ' ', b = ' ', f = ' ' }

-- A suffix sufficient for the screen, independent of transcript length.
local function tail(s)
  local bytes = vim.o.columns * 4
  if #s > bytes then return '…' .. s:sub(-bytes):gsub('^[\128-\191]+', '') end
  return s
end

local function latest(text, more)
  local value = tail(text .. tail(more))
  if not value:find('[\r\n]') then return value, value end
  local last = value:match('^.*[\r\n]([^\r\n]*)$')
  local shown = vim.trim(value)
  return last, shown:match('^.*[\r\n]([^\r\n]*)$') or shown
end

local function describe(self)
  local path = self.path or self.default_path
  self.message = self.sign .. ' ' .. (path and path .. '  ' or '') .. self.detail
end

local function field(self, more)
  local key, shown = self.key
  self.value, shown = latest(self.value, more)
  local value = vim.trim(shown)
  if value == '' then return end
  if key == 'target' then
    self.path = self.paths[value]
    if self.detail then describe(self) end
  elseif key == 'op' then
    self.op = value
    self.message = value .. ' …'
  elseif key == 'path' or key == 'query' then
    if key == 'path' then self.path = value end
    if self.detail then
      describe(self)
    else
      self.message = (self.op or '↳') .. '  ' .. value
    end
  elseif fields[key] then
    self.sign, self.detail = fields[key], value
    describe(self)
  end
end

-- Track quoted fields across arbitrary chunk boundaries. Skip structure,
-- expose the actual replacement/query rather than the JSON envelope.
local function structured(self, chunk)
  local s = self.pending and self.pending .. chunk or chunk
  self.pending = nil
  local i = 1
  while i <= #s do
    if self.quoted then
      local j = s:find('["\\]', i)
      if not j or j > i then field(self, s:sub(i, j and j - 1 or -1)) end
      if not j then return end
      if s:byte(j) == 34 then
        self.quoted, self.last, self.key = false, self.value, nil
        i = j + 1
      else
        local esc = s:sub(j + 1, j + 1)
        local n = esc == 'u' and 6 or 2
        if j + n - 1 > #s then self.pending = s:sub(j) return end
        if esc == 'u' then
          local cp = tonumber(s:sub(j + 2, j + 5), 16)
          if cp and cp >= 0xd800 and cp <= 0xdbff then
            self.surrogate = cp
          else
            if cp and cp >= 0xdc00 and cp <= 0xdfff and self.surrogate then
              cp = 0x10000 + (self.surrogate - 0xd800) * 1024 + cp - 0xdc00
            end
            self.surrogate = nil
            if cp and cp > 0 and (cp < 0xd800 or cp > 0xdfff) then field(self, vim.fn.nr2char(cp)) end
          end
        else
          field(self, escapes[esc] or esc)
        end
        i = j + n
      end
    else
      local j = s:find('["%[%]:{}]', i)
      if not j then return end
      local c = s:sub(j, j)
      if c == '"' then
        self.quoted, self.value = true, ''
        self.key = self.key or self.array
      elseif c == ':' then
        self.key = self.last
      elseif c == '[' then
        self.array, self.key = self.key, nil
      elseif c == ']' then
        self.array, self.key = nil, nil
      else
        self.key, self.op, self.path, self.detail = nil, nil, nil, nil
      end
      i = j + 1
    end
  end
end

function Activity.new(edit, origin, instruction)
  local source = scope.relative(origin.root, origin.path) or ''
  local log = require('llmfe.transcript').new(edit.workspace, origin.root, source, instruction)
  if edit.config.model then log:event('› ', require('llmfe.model').label(edit.config, true)) end
  local provider = edit.config.provider
  if type(provider) ~= 'string' or require('llmfe.project').sensitive(provider) then provider = 'model' end
  return setmetatable({
    edit = edit, log = log, provider = provider, started = vim.uv.hrtime(),
    source = source ~= '' and source or '[buffer]',
  }, Activity)
end

function Activity:visible()
  local message = self.message or self.provider .. '  ' .. self.source
  if not scope.is_text(message) then return end
  message = message:gsub('%c', ' ')
  if require('llmfe.project').sensitive(message) then return '[redacted]' end
  return message
end

function Activity:draw()
  local edit = self.edit
  if edit.activity ~= self or not edit.run and edit.phase ~= 'generating' then return end
  local message = self:visible()
  if not message then return end
  local buf, row = edit:location()
  if self.anchor then
    local pos = require('llmfe.range').position(self.anchor)
    if pos then buf, row = pos.buf, math.min(pos.row, vim.api.nvim_buf_line_count(pos.buf) - 1) end
  end
  local view = edit.run and edit.run.progress or edit.view
  view:progress(buf, row, message, edit.workspace, self.action)
  inspector.refresh(edit.workspace, self.log)
end

function Activity:native(actor, event)
  if event.kind == 'message' then
    self.log:public(event.text)
    self.action = actor .. '  '
    local shown
    self.public, shown = latest(self.public or '', event.text)
    if shown:find('%S') then self.message = actor .. '  ' .. vim.trim(shown) end
  else
    self.public = nil
    self.action = actor .. '  ' .. event.action .. '  '
    self.message = vim.trim(table.concat({ actor, event.action, event.detail or '' }, '  '))
    self.log:event('› ', self.message, event.progress)
  end
  if self.queued then return end
  self.queued = true
  vim.schedule(function()
    self.queued = nil
    self:draw()
  end)
end

function Activity:stage(stage, query)
  if query then
    local path = query.path or ''
    if (query.line or 0) > 0 then path = path .. ':' .. query.line end
    self.message = vim.trim(table.concat({ query.op, path, query.query or '' }, '  '))
  else
    local label = ({ searching = 'context', generating = 'queued', reviewing = 'review',
      correcting = 'correct', checking = 'check' })[stage] or stage
    self.message = label .. '  ' .. self.source
  end
  self:draw()
end

function Activity:start(stage, targets)
  local paths = {}
  for _, t in ipairs(targets) do paths[t.id] = t.relative ~= '' and t.relative or self.source end
  self.log:start(stage, paths)
  self.stream = { paths = paths, default_path = #targets == 1 and paths[targets[1].id] or nil }
  self.message = self.provider .. '  ' .. stages[stage] .. '  ' .. self.source
  self:draw()
end

function Activity:append(text, kind)
  if not self.stream or type(text) ~= 'string' or text == '' or kind and kind ~= 'commentary' then return end
  local stream = self.stream
  if kind ~= 'commentary' and not stream.format then
    local initial = text:match('%S')
    if not initial then return end
    stream.format = initial == '{' and 'json' or 'plain'
  end
  if kind == 'commentary' or stream.format == 'plain' then
    self.log:append(text, kind)
    local shown
    stream.plain, shown = latest(stream.plain or '', text)
    if shown:find('%S') then stream.message = vim.trim(shown) end
  else
    structured(stream, text)
    self.log:preview(stream.message)
  end
  if stream.message then self.message = stream.message end
  -- Coalesce rapid deltas. Late callbacks cannot overwrite a new request,
  -- approval, result or the user's next review.
  if self.queued then return end
  self.queued = true
  vim.schedule(function()
    self.queued = nil
    if self.stream then self:draw() end
  end)
end

function Activity:answer(value, output)
  self.stream = nil
  self.log:answer(value, output)
  inspector.refresh(self.edit.workspace, self.log)
end

function Activity:finish(status)
  self.stream = nil
  self.log:finish(status)
  self.edit.activity = nil
end

return Activity
