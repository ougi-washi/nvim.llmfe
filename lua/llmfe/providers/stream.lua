-- Shared lifetime for line-oriented providers. Protocol drivers own framing,
-- authentication handshakes and native cancellation/compaction semantics.
local process = require('llmfe.providers.process')
local Client = {}
Client.__index = Client

-- Both CLIs read their system prompt from a file. Keep the full prompt
-- out of argv. Pi reloads it when switching sessions, so its lifetime
-- must match the child, including initialization and spawn failures.
function Client:prompt_file(text)
  local fd, path = vim.uv.fs_mkstemp(vim.fn.tempname() .. '.XXXXXX')
  if not fd then return end
  self.prompt_path = path
  local written = vim.uv.fs_write(fd, text, 0)
  local closed = vim.uv.fs_close(fd)
  if written == #text and closed then return path end
end

function Client:send(frame)
  local sent, reason = self.proc:send(frame)
  if not sent then self:disconnect(reason) end
end

function Client:next_id()
  self.seq = self.seq + 1
  return tostring(self.seq)
end

function Client:done(err, output)
  local job = self.job
  if not job then return end
  self.job = nil
  if job.cancelled then
    err, output = 'cancelled', nil
  end
  process.settled(job)
  job.cb(err, output, self.id)
  if self.next_job then
    local next_job = self.next_job
    self.next_job = nil
    next_job.run()
  end
end

function Client:disconnect(err)
  if self.proc then self.proc:stop() end
  if self.prompt_path then
    vim.uv.fs_unlink(self.prompt_path)
    self.prompt_path = nil
  end
  self.proc, self.ready, self.state = nil, false, {}
  self:done(err)
end

-- A missing persisted session cannot be changed on an already-started
-- Claude CLI. Only retry when it explicitly rejected the resume operation.
function Client:fresh()
  local job = self.job
  if not job or job.cancelled or job.retried then return self:disconnect('session') end
  self.job, self.id = nil, nil
  self:disconnect('session')
  self:request(job.req, job.cb)
  if self.job then self.job.retried = true end
end

function Client:submit()
  if not self.job then return end
  if self.job.cancelled then return self:done('cancelled') end
  if self.job.req.catalog then return self:disconnect('protocol') end
  self.ready = true
  process.activity(self.job.req, 'waiting', self.state.model or self.config.model or 'model response')
  self.driver.submit(self, self.job.req)
end

function Client:request(req, cb)
  if self.job then
    self.next_job = process.queue(self.job, self.next_job, function() self:request(req, cb) end, cb, req.id)
    return
  end
  if self.proc and (not self.ready or not self.proc:alive()) then self:disconnect('exit') end
  self.job = { req = req, cb = cb }
  if self.proc then
    if self.state.activate then
      self.ready, self.state.activate = false, nil
      return self.driver.activate(self)
    end
    return self:submit()
  end
  self.cwd = process.workspace(self.driver.workspace_key or self.config.root)
  if not self.cwd then return self:done('workspace') end
  self.state = {}
  local argv, env = self.driver.command(self, req)
  if not argv then return self:disconnect(env or 'command') end
  process.activity(req, 'starting', 'CLI')
  local proc, err
  proc, err = process.spawn(argv, {
    cwd = self.cwd,
    env = env,
    on_message = function(msg)
      if proc == self.proc and not pcall(self.driver.message, self, msg) then self:disconnect('protocol') end
    end,
    on_error = function(reason)
      if proc == self.proc then self:disconnect(reason) end
    end,
    on_exit = function()
      if proc == self.proc then self:disconnect('exit') end
    end,
  })
  if not proc then return self:disconnect(err) end
  self.proc = proc
  process.activity(req, 'checking', self.config.model or 'model')
  self.driver.initialize(self)
end

function Client:cancel(id)
  if self.next_job and self.next_job.id == id then
    local next_job = self.next_job
    self.next_job = nil
    return next_job.cb('cancelled')
  end
  local job = self.job
  if not job or not job.req or job.req.id ~= id or job.cancelled then return end
  process.interrupt(job, function(reason) self:disconnect(reason) end)
  if self.ready then self.driver.cancel(self) end
end

return function(driver)
  local c = setmetatable({ driver = driver, seq = 0 }, Client)
  local a = {}
  function a.start(config) c.config = config end
  function a.resume(id) c.id = id end
  if driver.activate then
    function a.switch_project(root, id)
      if c.job then return false, 'busy' end
      c.config.root, c.id, c.state.activate = root, id, true
      return true
    end
  end
  function a.capabilities()
    return { model = true, effort = driver.effort, compact = driver.compact ~= nil, history = true,
      structured = driver.structured, incremental = true }
  end
  function a.request(req, cb)
    if not pcall(c.request, c, req, cb) then c:disconnect('protocol') end
  end
  function a.catalog(cb, notify) return process.catalog(c, a, cb, notify) end
  function a.cancel(id) c:cancel(id) end
  if driver.compact then
    function a.compact(decisions, cb)
      if c.job then
        c.next_job = process.queue(c.job, c.next_job, function() a.compact(decisions, cb) end, cb)
        return
      end
      if not c.ready or not c.proc:alive() then return cb('session') end
      c.job = { compact = true, cb = cb }
      if not pcall(driver.compact, c, decisions) then c:disconnect('compact') end
    end
  end
  function a.stop()
    local next_job = c.next_job
    c.next_job, c.id = nil, nil
    c:disconnect('stopped')
    if next_job then next_job.cb('stopped') end
  end
  return a
end
