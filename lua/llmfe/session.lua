local M = {}
local memory = require('llmfe.memory')
local Session = {}
Session.__index = Session

-- Forkable adapters isolate each conversation on a common transport.
-- A single-stream adapter shares one scheduler across all editor requests.
function M.new(config, group)
  group = group or {}
  local name = config.provider
  local custom = type(name) == 'table' and name or (config.providers or {})[name]
  local single = custom and not custom.fork or not custom and (name == 'pi' or name == 'claude')
  if single and group.primary then return group.primary end
  group.projects = group.projects or {}
  local self = setmetatable({
    config = config,
    group = group,
    projects = group.projects,
    tasks = {},
    queue = {},
  }, Session)
  group.primary = group.primary or self
  return self
end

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

function Session:detach(root)
  for i = #self.queue, 1, -1 do
    if self.queue[i].root == root then table.remove(self.queue, i) end
  end
  if self.root == root then self:disconnect() end
end

function Session:forget(root)
  self:detach(root)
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

-- Only the primary conversation is resumed across restarts. A sibling
-- never reuses its thread ID or overwrites it in the shared project record.
function Session:resume_id(root, policy)
  if self == self.group.primary then return self:project(root):id(policy) end
end

function Session:open(root, policy)
  if self.root == root and self.policy == policy and self.adapter then return true end
  if self.adapter and self.adapter.switch_project then
    local switched, err = call(self.adapter.switch_project, root, self:resume_id(root, policy))
    if switched then
      self.root, self.policy = root, policy
      return true
    end
    -- Only a still-draining interrupt requires replacing the process.
    if err ~= 'busy' then return nil, err end
  end
  self:disconnect()
  local ok, a
  if self.group.fork then
    ok, a = pcall(self.group.fork)
  else
    ok, a = pcall(adapter, self.config)
  end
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
  local resumed, problem = call(a.resume, self:resume_id(root, policy))
  if not resumed then
    call(a.stop)
    return nil, problem
  end
  self.group.fork = a.fork or self.group.fork
  self.group.live = (self.group.live or 0) + 1
  self.adapter, self.root = a, root
  self.serial = caps.parallel == false or (caps.history == true and caps.parallel ~= true)
  self.retains_context = caps.history == true
  self.policy = policy
  self.can_compact = caps.compact ~= false and type(a.compact) == 'function'
  return true
end

local function release(task)
  if task.timer and not task.timer:is_closing() then task.timer:close() end
end

-- Stateful streams retain the turn through all lookup rounds. Stateless
-- callbacks with the same root and permissions can run independently.
function Session:drain()
  if self.group.suspended or self.compacting or self.owner or next(self.tasks) or #self.queue == 0 then
    return
  end
  local entry = table.remove(self.queue, 1)
  entry.run()
end

function Session:cancel(id, timeout)
  local interrupted = false
  for i = #self.queue, 1, -1 do
    if not id or self.queue[i].id == id then table.remove(self.queue, i) end
  end
  for key, task in pairs(self.tasks) do
    if not id or key == id then
      self.tasks[key] = nil
      release(task)
      interrupted = true
      call(self.adapter.cancel, key)
    end
  end
  if not id or self.owner == id then self.owner = nil end
  if timeout and interrupted and not next(self.tasks) then self:disconnect() end
  self:drain()
end

function Session:disconnect()
  if self.compacting then
    release(self.compacting)
    self.compacting = nil
  end
  if self.adapter then
    call(self.adapter.stop)
    self.group.live = self.group.live - 1
    if self.group.live == 0 then self.group.fork = nil end
  end
  self.adapter, self.root = nil, nil
end

function Session:stop()
  self:cancel()
  self:disconnect()
end

function Session:request(root, request, cb)
  local key = request.id
  if self.tasks[key] then return cb('busy') end
  if
    self.compacting
    or (self.owner and self.owner ~= key)
    or (next(self.tasks) and (self.serial or self.root ~= root or self.policy ~= request.policy))
  then
    table.insert(self.queue, {
      id = key,
      root = root,
      run = function() self:request(root, request, cb) end,
    })
    return
  end
  local ready, err = self:open(root, request.policy)
  if not ready then
    cb(err)
    return self:drain()
  end
  if self.serial and request.round then self.owner = key end
  local task = {}
  self.tasks[key] = task
  local function done(reason, result, id)
    if self.tasks[key] ~= task then return end
    self.tasks[key] = nil
    release(task)
    if not reason and self == self.group.primary and not self:project(root):set_id(id, request.policy) then
      self.warning = 'state'
    end
    cb(reason, result, id)
    self:drain()
  end
  task.timer = vim.defer_fn(function()
    if self.tasks[key] ~= task then return end
    self:cancel(key, true)
    cb('timeout')
  end, self.config.timeout)
  local ok, reason = call(self.adapter.request, request, vim.schedule_wrap(done))
  if not ok then done(reason) end
end

-- Never race the next edit against the provider's history rewrite.
function Session:finish(root, decisions, policy)
  if #decisions == 0 then return end
  if not self:project(root):save() then self.warning = 'state' end
  if
    self.config.memory.compact ~= 'after_review'
    or not self.adapter
    or not self.can_compact
    or self.root ~= root
    or self.policy ~= policy
  then
    return
  end
  local accepted = false
  for _, d in ipairs(decisions) do
    accepted = accepted or d.accepted
  end
  if not accepted then return end
  if self.owner or self.compacting or next(self.tasks) then
    table.insert(self.queue, {
      root = root,
      run = function()
        self:finish(root, decisions, policy)
        self:drain()
      end,
    })
    return
  end
  local task = {}
  self.compacting = task
  local function done(reason)
    if self.compacting ~= task then return end
    self.compacting = nil
    release(task)
    if reason then self.warning = 'compact' end
    if reason == 'timeout' then self:disconnect() end
    self:drain()
  end
  task.timer = vim.defer_fn(function() done('timeout') end, self.config.timeout)
  local ok, reason =
    call(self.adapter.compact, vim.json.encode(memory.recent(decisions)), vim.schedule_wrap(done))
  if not ok then done(reason) end
end

return M
