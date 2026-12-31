local collect = require('llmfe.context').collect
local lookup = require('llmfe.lookup')
local prompt = require('llmfe.prompt')
local M = {}

-- A directory listing or a search hit in an unrelated file cannot satisfy a
-- requested read. A corrected path may be one of the automatic alternatives.
local function observe(missing, queries, results)
  local found = false
  for i, result in ipairs(results) do
    local q = queries[i]
    if #result.items > 0 then found = true end
    if (q.op == 'read' or q.op == 'expand') and not (result.items[1] and result.items[1].text) then
      local candidates = { [q.path] = true }
      for _, item in ipairs(result.items) do
        candidates[item.path] = true
      end
      missing[q.path] = candidates
    end
  end
  for _, result in ipairs(results) do
    if result.op == 'read' or result.op == 'expand' then
      for _, item in ipairs(result.items) do
        for path, candidates in pairs(missing) do
          if candidates[item.path] or vim.fs.basename(path) == vim.fs.basename(item.path) then
            missing[path] = nil
          end
        end
      end
    end
  end
  return found
end

-- Keep paths and ranges for inspection and future retrieval, never the
-- excerpts themselves. Later, directly requested evidence has priority.
local function add(parts, refs, explicit)
  for _, part in ipairs(parts) do
    if part.text and part.path ~= '' then
      local last = part.line + select(2, part.text:gsub('\n', ''))
      for i = #refs, 1, -1 do
        local old = refs[i]
        if old.path == part.path and old.line == part.line then table.remove(refs, i) end
      end
      refs[#refs + 1] = {
        path = part.path,
        line = part.line,
        last = last,
        explicit = explicit or part.relation == 'requested' or part.relation == 'previous lookup',
      }
      if #refs > 256 then table.remove(refs, 1) end
    end
  end
end

-- Stateless providers need earlier findings to follow chains. Native
-- sessions already retain prior turns and only need incremental results.
local function advance(project, context, previous, results, budget)
  local keep, seen = {}, {}
  local function key(item) return table.concat({ item.path, item.line, item.offset or 0 }, '\0') end
  for _, r in ipairs(results) do
    for _, item in ipairs(r.items) do
      budget = budget - #(item.text or item.path)
      if item.text then seen[key(item)] = true end
    end
  end
  local function refresh(part)
    if budget <= 0 or not part.text or part.path == '' or seen[key(part)] then return end
    local count = 1 + select(2, part.text:gsub('\n', ''))
    local current = project:read(part.path, part.line, count, budget, part.offset)
    if current then
      current.relation = part.relation
      seen[key(part)] = true
      keep[#keep + 1] = current
      budget = budget - #current.text
    end
  end
  for _, r in ipairs(previous) do
    for _, item in ipairs(r.items) do
      refresh(item)
    end
  end
  for _, part in ipairs(context) do
    refresh(part)
  end
  return keep
end

function M.start(config, session, origin, plan, revision, progress, cb)
  local finished, project, cancel_collect, timer
  local context, history, refs, requested = {}, {}, {}, {}
  local turns, misses, missing = 0, 0, {}
  local exploration = config.context_bytes > 0 and { results = {} } or nil
  local function release(timeout)
    finished = true
    if timer and not timer:is_closing() then timer:close() end
    if cancel_collect then cancel_collect() end
    session:cancel(plan.request_id, timeout)
  end
  local function complete(err, proposal)
    if finished then return end
    release(err == 'timeout')
    cb(err, proposal, refs)
  end
  local submit
  local function receive(err, output)
    if finished then return end
    if err then return complete(err) end
    local value, problem = lookup.decode(output, config.max_bytes)
    if not value then return complete(problem) end
    if value.proposal then
      if misses > 0 or next(missing) then return complete('context') end
      return complete(nil, value.proposal)
    end
    if not exploration then return complete('context') end
    local fresh = {}
    for _, q in ipairs(value.queries) do
      if not requested[q.signature] then
        requested[q.signature] = true
        q.signature = nil
        fresh[#fresh + 1] = q
      end
    end
    if #fresh == 0 then return complete('context') end
    local reading = 0
    for _, q in ipairs(fresh) do
      if q.op == 'read' or q.op == 'expand' then reading = reading + 1 end
    end
    progress(
      reading > 0 and ('reading ' .. reading .. (reading == 1 and ' file' or ' files')) or 'searching',
      refs
    )
    local policy = project.policy
    lookup.batch(project, fresh, config.context_bytes, function(results, reason)
      if finished then return end
      if reason then return complete(reason) end
      if project.policy ~= policy then return complete('context') end
      local found = observe(missing, fresh, results)
      for _, result in ipairs(results) do
        add(result.items, refs, true)
      end
      misses = found and 0 or misses + 1
      if misses >= 2 then return complete('context') end
      project:run(function()
        local allowed, err = project:authorize(plan.targets, true)
        if not allowed then return nil, err end
        if session.retains_context then
          context, history = {}, {}
        else
          context = advance(project, context, exploration.results, results, config.context_bytes)
          history = session:history(plan.root, plan.exclude, project)
        end
        return true
      end, function(ok, err)
        if not ok then return complete(err) end
        exploration.results = results
        exploration.paths = nil
        exploration.lookup = vim.json.encode({ queries = fresh, edits = {} })
        submit()
      end)
    end)
  end
  submit = function()
    turns = turns + 1
    progress('generating', refs)
    local request =
      prompt.build(plan.request_id, plan, context, history, revision, config.memory, exploration)
    request.round = turns
    request.policy = project.policy
    plan.policy = project.policy
    request.lookup = exploration and exploration.lookup
    session:request(plan.root, request, receive)
  end
  timer = vim.defer_fn(function() complete('timeout') end, config.timeout)
  progress('searching', refs)
  cancel_collect = collect(config, origin, plan, function(parts, err, view)
    if finished then return end
    if err then return complete(err) end
    project, context = view, parts
    if exploration then exploration.paths = view.preview end
    history = session:history(plan.root, plan.exclude, exploration and view or nil)
    add(parts, refs, false)
    submit()
  end)
  return release
end

return M
