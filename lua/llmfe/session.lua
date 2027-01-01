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
  group.adapters = group.adapters or {}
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

function Session:history(root, exclude, project, plan)
  return self:project(root):history(exclude, project, plan)
end

-- An independent review must start without a generator session ID. Forks
-- share only the transport. A stateless callback already has a clean input.
function Session:reviewer()
  if self.group.fork then
    local fresh = M.new(self.config, self.group)
    if fresh ~= self then
      fresh.ephemeral = true
      return fresh
    end
  end
  if not self.retains_context then return self end
end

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
  if not self.ephemeral and self == self.group.primary then return self:project(root):id(policy) end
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
  -- A fork must never start, resume, or stop an in-use conversation.
  if self.group.adapters[a] then return nil, self.ephemeral and 'review' or 'busy' end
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
  local native = type(self.config.provider) == 'string'
    and not (self.config.providers or {})[self.config.provider]
  local reviews = caps.review == true or (native and caps.review ~= false)
  if self.ephemeral and not reviews then
    call(a.stop)
    return nil, 'review'
  end
  local resumed, problem = call(a.resume, self:resume_id(root, policy))
  if not resumed then
    call(a.stop)
    return nil, problem
  end
  self.group.fork = self.group.fork or a.fork
  self.group.adapters[a] = true
  self.group.live = (self.group.live or 0) + 1
  self.adapter, self.root = a, root
  self.serial = caps.parallel == false or (caps.history == true and caps.parallel ~= true)
  self.retains_context = caps.history == true
  self.caps = {
    structured = caps.structured == true and 'schema' or 'validated_json',
    history = self.retains_context,
    incremental = self.retains_context and caps.incremental == true,
    parallel = a.fork ~= nil or not self.serial,
    cancellation = type(a.cancel) == 'function' and caps.cancellation ~= false,
    effort = caps.effort == true,
    review = reviews,
    fresh = a.fork ~= nil or not self.retains_context,
    verification = 'plugin',
  }
  self.policy = policy
  self.can_compact = caps.compact ~= false and type(a.compact) == 'function'
  return true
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

function Session:cancel(id)
  for i = #self.queue, 1, -1 do
    if not id or self.queue[i].id == id then table.remove(self.queue, i) end
  end
  for key in pairs(self.tasks) do
    if not id or key == id then
      self.tasks[key] = nil
      call(self.adapter.cancel, key)
    end
  end
  if not id or self.owner == id then self.owner = nil end
  if not id and self.compacting then self:disconnect() end
  self:drain()
end

function Session:disconnect()
  if self.compacting and self.compacting.view then self.compacting.view:stop() end
  self.compacting = nil
  if self.adapter then
    self.group.adapters[self.adapter] = nil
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

function Session:request(root, request, cb, authorize)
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
      run = function() self:request(root, request, cb, authorize) end,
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
    if not reason and not request.detached and not self.ephemeral and self == self.group.primary
        and not self:project(root):set_id(id, request.policy) then
      self.warning = 'state'
    end
    cb(reason, result, id)
    self:drain()
  end
  local function dispatch(issue)
    if self.tasks[key] ~= task then return end
    if issue then return done(issue) end
    local ok, reason = call(self.adapter.request, request, vim.schedule_wrap(done))
    if not ok then done(reason) end
  end
  -- Check after the turn has a slot. An ignore rule, live dependency or
  -- approved range may have changed while the stream was busy.
  if authorize then return authorize(dispatch) end
  dispatch()
end

-- Never race the next edit against the provider's history rewrite.
function Session:finish(root, decisions, policy, exclude)
  if #decisions == 0 then return end
  if not self:project(root):save() then self.warning = 'state' end
  if
    self.group.suspended
    or self.config.memory.compact ~= 'after_review'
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
        self:finish(root, decisions, policy, exclude)
        self:drain()
      end,
    })
    return
  end
  local view = require('llmfe.project').new({ root = root, targets = {}, exclude = exclude or self.config.exclude })
  local task = { view = view }
  self.compacting = task
  local function done(reason)
    if self.compacting ~= task then return end
    self.compacting = nil
    if reason then self.warning = 'compact' end
    self:drain()
  end
  -- Review and the single-stream queue can outlive the permissions that
  -- admitted these paths. Reauthorize the actual inputs at dispatch.
  view:run(function()
    local paths, seen = {}, {}
    local function include(name, new)
      if not name or name == '' or seen[name] then return end
      seen[name] = true
      local path = vim.fs.joinpath(root, name)
      paths[#paths + 1] = { relative = name, path = path,
        kind = new and not vim.uv.fs_lstat(path) and 'new' or 'file' }
      view:checkpoint()
    end
    for _, decision in ipairs(decisions) do
      include(decision.path, decision.new_file)
      local refs = decision.references
      if refs and not seen[refs] then
        seen[refs] = true
        for _, ref in ipairs(refs) do include(ref.path) end
      end
    end
    return view:authorize(paths, false)
  end, function(allowed, err)
    view:stop()
    task.view = nil
    if self.compacting ~= task then return end
    if not allowed then return done(err) end
    local ok, reason = call(self.adapter.compact, vim.json.encode(memory.pack(decisions)), vim.schedule_wrap(done))
    if not ok then done(reason) end
  end)
end

return M
