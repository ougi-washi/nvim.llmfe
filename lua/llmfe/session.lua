local M = {}
local memory = require('llmfe.memory')
local Session = {}
Session.__index = Session

function M.new(config) return setmetatable({ config = config, projects = {} }, Session) end

function Session:project(root)
  if not self.projects[root] then self.projects[root] = memory.open(root, self.config) end
  return self.projects[root]
end

function Session:history(root, exclude, project) return self:project(root):history(exclude, project) end

function Session:references(root, exclude, targets)
  local refs, related = {}, {}
  for _, t in ipairs(targets) do
    related[t.relative or ''] = true
  end
  for _, record in ipairs(self:history(root, exclude)) do
    for _, ref in ipairs(record.references or {}) do
      if ref.explicit or related[record.path] then refs[#refs + 1] = ref end
    end
  end
  return memory.references(refs)
end

function Session:record(root, decision)
  if not self:project(root):append(decision) then self.warning = 'state' end
end

function Session:forget(root)
  if self.root == root then self:stop() end
  local ok, err = self:project(root):forget()
  self.projects[root] = nil
  return ok, err
end

local function adapter(config)
  if type(config.provider) == 'table' then return config.provider end
  local custom = (config.providers or {})[config.provider]
  if custom then return custom end
  local builtins = { codex = true, opencode = true, claude = true, pi = true, acp = true, ['local'] = true }
  if not builtins[config.provider] then return nil, 'provider' end
  return require('llmfe.providers.' .. config.provider).new()
end

local function call(fn, ...)
  if not fn then return true end
  local ok, value, err = pcall(fn, ...)
  if not ok then return nil, 'provider' end
  if value == false or (not value and err) then return nil, err or 'provider' end
  return true
end

function Session:open(root, policy)
  if self.root == root and self.policy == policy and self.adapter then return true end
  if self.adapter and self.adapter.switch_project then
    local switched, err = call(self.adapter.switch_project, root, self:project(root):id(policy))
    if switched then
      self.root, self.policy = root, policy
      return true
    end
    -- Only a still-draining interrupt requires replacing the process.
    if err ~= 'busy' then return nil, err end
  end
  self:stop()
  local ok, a = pcall(adapter, self.config)
  if not ok or type(a) ~= 'table' or type(a.request) ~= 'function' then return nil, 'provider' end
  local opts = vim.tbl_extend('force', self.config, { root = root })
  local started, err = call(a.start, opts)
  local valid, caps = true, {}
  if started then
    if a.capabilities then
      valid, caps = pcall(a.capabilities)
    end
    if not valid or type(caps) ~= 'table' then
      err = 'capabilities'
    elseif
      caps.isolated == false
      or caps.isolation == false
      or caps.shell
      or caps.writes
      or (caps.tools and (type(caps.tools) ~= 'table' or next(caps.tools)))
    then
      err = 'isolation'
    elseif opts.effort and not caps.effort then
      err = 'effort'
    elseif opts.model and not caps.model then
      err = 'model'
    elseif opts.fast and not caps.fast then
      err = 'fast'
    end
  end
  if err then
    call(a.stop)
    return nil, err
  end
  local resumed, problem = call(a.resume, self:project(root):id(policy))
  if not resumed then
    call(a.stop)
    return nil, problem
  end
  self.adapter, self.root = a, root
  self.retains_context = caps.history == true
  self.policy = policy
  self.can_compact = caps.compact ~= false and type(a.compact) == 'function'
  return true
end

local function release(task)
  if task.timer and not task.timer:is_closing() then task.timer:close() end
end

function Session:cancel()
  self.waiting = nil
  local task = self.task
  if task then
    self.task = nil
    release(task)
    call(self.adapter.cancel, task.id)
  end
end

function Session:stop()
  self:cancel()
  if self.compacting then
    release(self.compacting)
    self.compacting = nil
  end
  if self.adapter then call(self.adapter.stop) end
  self.adapter, self.root = nil, nil
end

function Session:request(root, request, cb)
  if self.task or self.waiting then return cb('busy') end
  if self.compacting then
    self.waiting = function() self:request(root, request, cb) end
    return
  end
  local ready, err = self:open(root, request.policy)
  if not ready then return cb(err) end
  local task = { id = request.id }
  self.task = task
  local function done(reason, result, id)
    if self.task ~= task then return end
    self.task = nil
    release(task)
    if not reason and not self:project(root):set_id(id, request.policy) then self.warning = 'state' end
    cb(reason, result, id)
  end
  task.timer = vim.defer_fn(function()
    if self.task == task then
      self:stop()
      cb('timeout')
    end
  end, self.config.timeout)
  local ok, reason = call(self.adapter.request, request, vim.schedule_wrap(done))
  if not ok then done(reason) end
end

-- Never race the next edit against the provider's history rewrite.
function Session:finish(root, decisions)
  if #decisions == 0 then return end
  if not self:project(root):save() then self.warning = 'state' end
  if
    self.config.memory.compact ~= 'after_review'
    or not self.adapter
    or not self.can_compact
    or self.root ~= root
  then
    return
  end
  local accepted = false
  for _, d in ipairs(decisions) do
    accepted = accepted or d.accepted
  end
  if not accepted then return end
  local task = {}
  self.compacting = task
  local function done(reason)
    if self.compacting ~= task then return end
    self.compacting = nil
    release(task)
    local waiting = self.waiting
    self.waiting = nil
    if reason then self.warning = 'compact' end
    if reason == 'timeout' then self:stop() end
    if waiting then waiting() end
  end
  task.timer = vim.defer_fn(function() done('timeout') end, self.config.timeout)
  local ok, reason =
    call(self.adapter.compact, vim.json.encode(memory.recent(decisions)), vim.schedule_wrap(done))
  if not ok then done(reason) end
end

return M
