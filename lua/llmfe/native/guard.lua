-- Recheck the verifier's complete snapshot after the reviewer finishes.
-- Expire it on later filesystem or buffer changes without rescanning the
-- project on every movement between hunks. Reviews share directory watches.
local api, uv = vim.api, vim.uv
local snapshot = require('llmfe.verify_snapshot')
local scope = require('llmfe.scope')
local inventory = require('llmfe.inventory')
local Guard, watches = {}, {}
Guard.__index = Guard

local function subscribe(self, path)
  local watch = watches[path]
  if not watch then
    local handle = uv.new_fs_event()
    if not handle then return false end
    watch = { handle = handle, subscribers = {} }
    local ok = handle:start(path, {}, function()
      for guard in pairs(watch.subscribers) do
        if not guard.changed then
          guard.changed = true
          vim.schedule(function() guard:expire() end)
        end
      end
    end)
    if not ok then
      handle:close()
      return false
    end
    handle:unref()
    watches[path] = watch
  end
  watch.subscribers[self] = true
  self.watches[path] = watch
  return true
end

function Guard:close()
  if self.closed then return end
  self.closed = true
  if self.events then api.nvim_del_autocmd(self.events) end
  for path, watch in pairs(self.watches) do
    watch.subscribers[self] = nil
    if not next(watch.subscribers) then
      watches[path] = nil
      watch.handle:close()
    end
  end
end

function Guard:expire()
  if self.closed then return end
  self:close()
  if self.ready then self.expired() end
end

local function matches(self, name, buf)
  local path = self.root .. '/' .. name
  local stat = uv.fs_lstat(path)
  if stat and (stat.type ~= 'file' or uv.fs_realpath(path) ~= path) then return false end
  local src = { key = inventory.stamp(stat) }
  if buf then
    if
      not api.nvim_buf_is_loaded(buf)
      or api.nvim_buf_get_name(buf) ~= path
      or vim.bo[buf].binary
      or vim.bo[buf].buftype ~= ''
    then
      return false
    end
    src.buf, src.key = buf, 'b:' .. buf .. ':' .. api.nvim_buf_get_changedtick(buf)
  end
  return self.stamps[name] == snapshot.stamp(src, stat)
end

function Guard:current(proof)
  if self.closed or self.changed then return false end
  -- APIs can edit a hidden buffer before TextChanged ever fires.
  for name, buf in pairs(self.live) do
    if not matches(self, name, buf) then
      self:expire()
      return false
    end
  end
  if not self.live[proof] and not matches(self, proof, scope.loaded(self.root .. '/' .. proof)) then
    self:expire()
    return false
  end
  return true
end

local function observe(self, view)
  self.live = view.live
  local exclude = view.exclude
  self.events = api.nvim_create_autocmd({
    'BufReadPost',
    'BufNewFile',
    'BufFilePost',
    'BufUnload',
    'BufWritePost',
    'TextChanged',
    'TextChangedI',
    'TextChangedP',
  }, {
    callback = function(event)
      local name = scope.relative(self.root, api.nvim_buf_get_name(event.buf))
      if not name or scope.excluded(name, exclude) or vim.bo[event.buf].buftype ~= '' then return end
      if event.event == 'BufUnload' or not matches(self, name, event.buf) then self:expire() end
    end,
  })
  for path in pairs(view.inventory.dirs) do
    if self.closed or not subscribe(self, path) then return false end
    view:checkpoint()
  end
  local info = self.root .. '/.git/info'
  return not view.git or not uv.fs_stat(info) or subscribe(self, info)
end

function Guard.check(plan, receipt, refs, expired, done)
  local view = require('llmfe.project').new(plan)
  local self = setmetatable({
    root = plan.root,
    stamps = receipt.stamps,
    watches = {},
    expired = expired,
  }, Guard)
  view:run(function()
    if not snapshot.current(view, receipt, function(project) return observe(self, project) end) then
      return false
    end
    -- A citation in the private tree can already be stale when the trusted
    -- check starts. A recent test of other bytes cannot verify that citation.
    local lines = {}
    for _, ref in ipairs(refs) do
      if not lines[ref.path] then
        local doc = view:document(ref.path)
        if not doc then return false end
        lines[ref.path] = doc.lines or vim.split(doc.text, '\n', { plain = true })
      end
      if lines[ref.path][ref.line] ~= ref.text then return false end
      view:checkpoint()
    end
    return true
  end, function(ok)
    view:stop()
    if not ok or self.closed or self.changed then
      self:close()
      return done(nil)
    end
    self.ready = true
    done(self)
  end)
  return function()
    view:stop()
    self:close()
  end
end

return Guard
