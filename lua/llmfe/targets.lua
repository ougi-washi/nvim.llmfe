local api = vim.api
local scope = require('llmfe.scope')
local range = require('llmfe.range')
local M = {}

local function allowed(plan, t)
  if t.path ~= '' then
    local ok, err = scope.allowed(plan.root, t.path, plan.exclude, t.kind == 'new' or t.bind_absent)
    if not ok then return nil, err end
  end
  if
    t.buf
    and (
      not api.nvim_buf_is_loaded(t.buf)
      or api.nvim_buf_get_name(t.buf) ~= t.path
      or vim.bo[t.buf].buftype ~= ''
      or vim.bo[t.buf].binary
    )
  then
    return nil, 'buffer'
  end
  return true
end

local function loaded(path)
  local buf = vim.fn.bufnr(path)
  if buf > 0 and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == path then return buf end
end

-- Use the same source identity as project excerpts. This inspection reads
-- only metadata and must be preceded by a scope check.
function M.revision(path, buf)
  buf = buf or loaded(path)
  if buf then return ('b:%d:%d'):format(buf, api.nvim_buf_get_changedtick(buf)) end
  local stat = vim.uv.fs_lstat(path)
  if stat then return vim.fn.sha256(require('llmfe.inventory').stamp(stat)) end
end

-- Check the path even on a cache hit. A buffer's changedtick cannot detect
-- replacement of the file (or an ancestor) by a symlink.
function M.source(plan, t, previous)
  local ok, err = allowed(plan, t)
  if not ok then return nil, err end
  local buf = t.buf or (t.span and t.span.buf) or (t.path ~= '' and loaded(t.path) or nil)
  local revision, text, ft
  local limit = math.max(plan.max_bytes or 0, 8 * 1024 * 1024)
  if buf then
    if not api.nvim_buf_is_loaded(buf) or api.nvim_buf_get_name(buf) ~= t.path or vim.bo[buf].buftype ~= '' then
      return nil, 'buffer'
    end
    if vim.bo[buf].binary then return nil, 'binary' end
    revision = M.revision(t.path, buf)
    ft = vim.bo[buf].filetype
    if previous and previous.revision == revision and previous.ft == ft then return previous end
    if api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf)) > limit + 1 then return nil, 'max_bytes' end
    local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
    for _, line in ipairs(lines) do
      if line:find('\n', 1, true) then return nil, 'binary' end
    end
    text = table.concat(lines, '\n')
    if not scope.is_text(text) then return nil, 'binary' end
  elseif t.kind == 'new' then
    text, revision = '', 'absent'
  else
    if t.bind_absent or t.path == '' then return nil, 'buffer' end
    revision = M.revision(t.path)
    if not revision then return nil, 'missing' end
    if previous and previous.revision == revision then return previous end
    text, err = scope.read(t.path, limit)
    if not text then return nil, err end
  end
  if (not ft or ft == '') and vim.g.did_load_filetypes and t.path ~= '' then
    local matched, name = pcall(vim.filetype.match, { filename = t.path })
    if matched and name then ft = name end
  end
  return { text = text, revision = revision, fingerprint = vim.fn.sha256(text), ft = ft, buf = buf }
end

-- A file-wide request doesn't know which rows to anchor until the reply.
-- Record changed row ranges, never buffer contents. Drop the journal once
-- the hunks have their own extmarks. Don't guess positions after a reload.
local watching = {}

local function watch(t)
  local buf = t.buf
  local readers = watching[buf]
  if not readers then
    readers = {}
    local function invalidate()
      for target in pairs(readers) do
        target.changes, readers[target] = nil, nil
      end
    end
    if not api.nvim_buf_attach(buf, false, {
      on_lines = function(_, _, _, first, last, finish)
        if not next(readers) then
          watching[buf] = nil
          return true
        end
        local event = { first, last, finish - last }
        for target in pairs(readers) do
          local changes = target.changes
          if #changes < 1024 then
            changes[#changes + 1] = event
          else
            target.changes, readers[target] = nil, nil
          end
        end
      end,
      on_reload = invalidate,
      on_detach = function()
        invalidate()
        watching[buf] = nil
      end,
    }) then return end
    watching[buf] = readers
  end
  readers[t], t.changes = true, {}
end

local function unwatch(t)
  local readers = watching[t.buf]
  if readers then readers[t] = nil end
  t.changes = nil
end

function M.release(plan)
  if not plan then return end
  for _, t in ipairs(plan.targets) do unwatch(t) end
end

function M.relocate(offset, length, changes)
  if not changes or #changes == 0 then return offset, true end
  for _, event in ipairs(changes) do
    local first, last, delta = unpack(event)
    if length == 0 and first <= offset and last >= offset then return offset, true end
    if last <= offset then
      offset = offset + delta
    elseif first < offset + length then
      return offset, true
    end
  end
  return offset, false
end

function M.snapshot(config, origin, plan)
  plan.max_bytes = config.max_bytes
  local budget = config.max_bytes
  for i, t in ipairs(plan.targets) do
    t.id = 'file_' .. i
    t.ns = origin.span and origin.span.ns
    t.linewise = true
    if t.kind == 'selection' then
      t.buf, t.span, t.text = origin.buf, origin.span, origin.text
      t.linewise = t.span.linewise
    elseif t.kind == 'new' then
      t.text = ''
    elseif t.bind_absent or t.path == '' then
      t.buf = t.path == '' and origin.buf or loaded(t.path)
      if not t.buf then return nil, 'missing' end
      if api.nvim_buf_get_offset(t.buf, api.nvim_buf_line_count(t.buf)) > budget + 1 then
        return nil, 'max_bytes'
      end
      t.text = table.concat(api.nvim_buf_get_lines(t.buf, 0, -1, true), '\n')
    else
      t.buf = loaded(t.path)
      local text, err = scope.read(t.path, budget)
      if not text then return nil, err end
      t.text = text
    end
    local ok, err = allowed(plan, t)
    if not ok then return nil, err end
    if not scope.is_text(t.text) then return nil, 'binary' end
    budget = budget - #t.text
    if budget < 0 then return nil, 'max_bytes' end
    if t.kind == 'selection' then
      local source, problem = M.source(plan, t)
      if not source then return nil, problem end
      t.source_fingerprint, t.source_revision = source.fingerprint, source.revision
    else
      t.source_fingerprint = vim.fn.sha256(t.text)
      t.source_revision = M.revision(t.path, t.buf) or 'absent'
    end
    if t.kind == 'file' and t.buf then watch(t) end
  end
  return true
end

local function around(buf, row)
  local n = api.nvim_buf_line_count(buf)
  return {
    before = row > 0 and api.nvim_buf_get_lines(buf, row - 1, row, true)[1] or false,
    after = row < n and api.nvim_buf_get_lines(buf, row, row + 1, true)[1] or false,
  }
end

-- Attach all changes in one file together, before the first acceptance can
-- shift the remaining rows. Other files stay unloaded until their turn.
local function anchor(hunks, target)
  local buf = target.buf
  local count = api.nvim_buf_line_count(buf)
  local base = { buf = buf, ns = target.ns, row = 0, col = 0, end_row = count, end_col = 0, linewise = true }
  if target.span then
    local live, err = range.position(target.span)
    if not live then return nil, err end
    base = live
  end
  local ok, contents = pcall(range.read, base)
  if not ok then return nil, 'stale' end
  local changed = table.concat(contents, '\n') ~= target.text
  for _, h in ipairs(hunks) do
    if h.target == target then
      local offset, stale = h.offset, changed
      if changed and target.kind == 'file' then offset, stale = M.relocate(offset, #h.old, target.changes) end
      local row = math.min(count, base.row + offset)
      if h.byte == nil then
        local finish = math.min(count, row + #h.old)
        h.span = range.track({
          buf = buf, row = row, col = 0, end_row = finish, end_col = 0, linewise = true,
        }, target.ns)
        if #h.old == 0 then h.neighbors = around(buf, row) end
      elseif changed then
        h.span = range.track(vim.deepcopy(base))
      else
        local col = h.byte + (h.offset == 0 and base.col or 0)
        local ec = #h.old[#h.old] + (#h.old == 1 and col or 0)
        h.span = range.track({
          buf = buf,
          ns = target.ns,
          row = row,
          col = col,
          end_row = row + #h.old - 1,
          end_col = ec,
          linewise = false,
        })
        if #h.old == 1 and h.old[1] == '' then h.neighbors = around(buf, row) end
      end
      -- A response rejected before verification stays non-actionable even
      -- if the text happens to match again when a paused review is opened.
      h.stale = h.stale or stale
    end
  end
  unwatch(target)
  return true
end

function M.bind(plan, hunks, h, loaded_only)
  local t = h.target
  local ok, err = allowed(plan, t)
  if not ok then return nil, err end
  if not t.buf then
    local buf = loaded(t.path)
    if not buf and loaded_only then return end
    if not buf then
      local previous = vim.fn.bufnr(t.path)
      buf = vim.fn.bufadd(t.path)
      if buf < 1 then return nil, 'buffer' end
      if t.kind == 'new' and previous == -1 then t.created = true end
      local success = pcall(vim.fn.bufload, buf)
      if not success or not api.nvim_buf_is_loaded(buf) then return nil, 'buffer' end
    end
    t.buf = buf
    if t.kind == 'new' and vim.bo[buf].modified then return nil, 'exists' end
    ok, err = allowed(plan, t)
    if not ok then return nil, err end
  end
  if not h.span then
    ok, err = anchor(hunks, t)
    if not ok then return nil, err end
  end
  return t.buf
end

-- A transaction already has an authorized snapshot for every file. Its
-- combined overlay checks the old bytes in one pass. Keep just position
-- and insertion guards here to avoid repeating path I/O for every hunk.
function M.position(h)
  local span, reason = range.position(h.span)
  if not span then return nil, reason end
  local stale = h.stale
  if span.linewise and (span.col ~= 0 or span.end_col ~= 0) then
    -- Keep the original proposal blocked. A subsequent explicit refinement
    -- must nevertheless address the complete lines returned by range.read.
    stale, span.col, span.end_col = true, 0, 0
  end
  if h.neighbors and not vim.deep_equal(h.neighbors, around(span.buf, span.row)) then stale = true end
  return span, stale
end

function M.current(plan, h)
  local ok, err = allowed(plan, h.target)
  if not ok then return nil, err end
  local span, stale = M.position(h)
  if not span then return nil, stale end
  local success, lines = pcall(range.read, span)
  if not success then return nil, 'stale' end
  return span, stale or not vim.deep_equal(lines, h.old), lines
end

function M.locked(buf) return vim.bo[buf].readonly or not vim.bo[buf].modifiable end

function M.apply(plan, hunks, index)
  local h = hunks[index]
  local span, stale = M.current(plan, h)
  if not span then return nil, stale end
  if stale then return nil, 'stale' end
  local name = h.target.relative
  if name and name ~= '' and scope.ignored(plan.root, name, {}, false, true) then return nil, 'excluded' end
  if M.locked(span.buf) then return nil, 'readonly' end
  if api.nvim_get_current_buf() ~= span.buf then return nil, 'buffer' end
  -- An insertion can border a preceding change. Update its guard only
  -- when the original neighbors still matched immediately before our edit.
  local recheck = {}
  for i = index + 1, #hunks do
    local next_change = hunks[i]
    if next_change.target ~= h.target then break end
    local pos = range.position(next_change.span)
    if pos and pos.row > span.end_row + 2 then break end
    if next_change.neighbors and pos then
      local current, changed = M.current(plan, next_change)
      if current and not changed then recheck[#recheck + 1] = next_change end
    end
  end
  local replacement = h.variants[h.variant]
  local success = pcall(range.apply, span, replacement)
  if not success then return nil, 'apply' end
  -- Track the accepted bytes as well. A later undo or manual correction
  -- must reach the provider before the completed review is compacted.
  if span.linewise then
    span.end_row = span.row + #replacement
  else
    span.end_row = span.row + #replacement - 1
    span.end_col = #replacement[#replacement] + (#replacement == 1 and span.col or 0)
  end
  h.applied = range.track(span)
  for _, following in ipairs(recheck) do
    local position = range.position(following.span)
    if position then following.neighbors = around(span.buf, position.row) end
  end
  return true
end

function M.refresh(h, span, old)
  if span.linewise then
    span.col, span.end_col = 0, 0
  end
  h.old, h.stale, h.variants, h.rebased = old, false, {}, true
  h.neighbors = #old == 0 and around(span.buf, span.row) or nil
  h.span = range.track(span)
end

return M
