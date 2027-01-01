local api = vim.api
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local validation = require('llmfe.validation')
local M = {}

-- Decisions stay individual and undoable. Keep one guard per file, including
-- unopened targets. Recheck the joint projection if a guard or choice changes.
local function state(edit)
  if edit.plan.transaction then return edit.plan.transaction end
  local initial = edit.plan.validation
  local tx = { files = {}, ordered = {}, dirty = not initial or initial.stale, syntax = false }
  local original = {}
  for _, file in ipairs(initial and initial.files or {}) do
    original[file.path] = {
      text = file.before, fingerprint = file.fingerprint, revision = file.revision, ft = file.ft,
    }
    if file.syntax and file.syntax ~= 'unavailable' then tx.syntax = true end
  end
  for _, h in ipairs(edit.hunks) do
    local t = h.target
    if not tx.files[t.path] then
      local group = { target = t, current = original[t.relative] }
      tx.files[t.path], tx.ordered[#tx.ordered + 1] = group, group
    end
  end
  edit.plan.transaction = tx
  return tx
end

local function refresh(edit, tx)
  for _, group in ipairs(tx.ordered) do
    local last = group.current
    local live, err = targets.source(edit.plan, group.target, last)
    if not live then return nil, err end
    if not last or live.revision ~= last.revision or live.fingerprint ~= last.fingerprint or live.ft ~= last.ft then
      tx.dirty = true
      if group.original and last and live.fingerprint ~= last.fingerprint then group.manual = true end
      if group.original and live.buf and not vim.bo[live.buf].modified then group.written = true end
    end
    if live.ft and live.ft ~= '' and (not last or live.ft ~= last.ft) then tx.syntax = true end
    group.current = live
  end
  return true
end

local function pending(edit, tx)
  local changes, report = {}, { files = {} }
  for i, h in ipairs(edit.hunks) do
    if not h.decision or i == edit.index then
      local t = h.target
      local group = tx.files[t.path]
      local pos
      if group.current.buf or t.buf then
        if not h.span then
          local buf, err = targets.bind(edit.plan, edit.hunks, h, true)
          if not buf then return nil, err or 'stale' end
        end
        local span, stale = targets.position(h)
        if not span then return nil, stale end
        if stale then return nil, 'stale' end
        pos = span
      else
        if group.current.text ~= t.text then return nil, 'stale' end
        pos = { row = h.offset, col = 0, end_row = h.offset + #h.old, end_col = 0, linewise = true }
      end
      local edits = changes[group] or {}
      edits[#edits + 1] = validation.splice(pos, targets.expected(h), h.variants[h.variant])
      changes[group] = edits
    end
  end
  for _, group in ipairs(tx.ordered) do
    local after, err = group.current.text, nil
    if changes[group] then after, err = validation.overlay(after, changes[group]) end
    if not after then return nil, err end
    if changes[group] then
      local h = edit.hunks[edit.index]
      local variant = h.target.path == group.target.path and h.evidence and h.evidence[h.variant]
      local instruction = variant and variant.refinement or edit.plan.instruction
      local blocked = validation.policy(group.current.text, after, instruction)
      if blocked then return nil, blocked end
    end
    local original = group.original or group.current
    if after ~= original.text then report.files[#report.files + 1] = validation.file(group.target, original, after) end
  end
  local err = validation.inspect(report, edit.plan, edit.config)
  if err then return nil, err end
  tx.dirty = false
  -- A configured adapter may yield to the editor. Its result only describes
  -- the exact sources it received.
  if edit.config.semantic then
    local ok, reason = refresh(edit, tx)
    if not ok or tx.dirty then return nil, reason or 'stale' end
  end
  return true
end

-- Undo or a manual replacement of an accepted definition can invalidate
-- an upcoming consumer even when every byte of that consumer still matches.
local function lost_partner(edit, tx, h)
  for _, members in ipairs(h.links or {}) do
    for _, i in ipairs(members) do
      local prior = edit.hunks[i]
      if prior ~= h and prior.decision == 'accepted' and tx.files[prior.target.path].manual then
        local span, stale = targets.position(prior)
        if not span or stale then return true end
        local ok, current = pcall(range.read, span)
        if not ok or not vim.deep_equal(current, targets.expected(prior)) then return true end
      end
    end
  end
end

function M.check(edit)
  local tx = state(edit)
  local ok, err = refresh(edit, tx)
  if not ok then return nil, err end
  local h = edit.hunks[edit.index]
  if tx.variant ~= h.variants[h.variant] then
    if h.decision == 'rejected' or tx.reconsidering or #h.variants > 1 or h.rebased then
      validation.relate(edit.hunks, edit.plan.evidence)
      tx.dirty = true
    end
    tx.reconsidering = h.decision ~= nil
    tx.variant = h.variants[h.variant]
  end
  if h.stale or lost_partner(edit, tx, h) then return nil, 'stale' end
  if tx.dirty then return pending(edit, tx) end
  return true
end

function M.hint(edit)
  local h = edit.hunks[edit.index]
  local tx = state(edit)
  if tx.warning then return '↔ ' .. tx.warning end
  if h.links then return '↔ ' .. #h.links[1] end
end

function M.fingerprints(edit, h)
  local group = state(edit).files[h.target.path]
  local original = group.original or group.current
  return original and original.fingerprint or h.target.source_fingerprint,
    group.current and group.current.fingerprint
end

-- These options can dirty a file without moving its changedtick. Never
-- clear a user's format change when reverting just the reviewed text.
local function format(buf)
  local b = vim.bo[buf]
  return { b.fileformat, b.fileencoding, b.bomb, b.endofline, b.fixendofline }
end

function M.decide(edit, accept)
  local tx = state(edit)
  local h = edit.hunks[edit.index]
  local revert = not accept and h.decision == 'accepted'
  if not accept and not revert then
    tx.dirty = true
    h.decision, h.committed = 'rejected', h.variant
    return true
  end
  local ok, err
  if revert then
    ok, err = refresh(edit, tx)
  else
    ok, err = M.check(edit)
  end
  if not ok then return nil, err end
  local group = tx.files[h.target.path]
  local modified = vim.bo[h.target.buf].modified
  local original_format = group.format or format(h.target.buf)
  ok, err = targets.apply(edit.plan, edit.hunks, edit.index, revert and h.old or h.variants[h.variant])
  if not ok then return nil, err end
  h.decision, h.committed = accept and 'accepted' or 'rejected', h.variant
  if revert then tx.dirty = true end
  if not group.original then group.original, group.modified, group.format = group.current, modified, original_format end
  local live = targets.source(edit.plan, group.target)
  if live then
    group.current = live
    if revert and not group.manual and not group.modified and not group.written
        and live.text == group.original.text and vim.deep_equal(group.format, format(h.target.buf)) then
      vim.bo[h.target.buf].modified = false
    end
    if tx.syntax and #edit.decisions < #edit.hunks - 1 then
      local file = validation.file(group.target, group.original, live.text)
      tx.warning = validation.inspect({ files = { file } }, edit.plan, {})
    end
  else
    tx.dirty = true
  end
  return true
end

local function replace(buf, text, clean)
  api.nvim_buf_call(buf, function()
    vim.go.undolevels = vim.go.undolevels
    api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(text, '\n', { plain = true }))
    if clean then vim.bo[buf].modified = false end
  end)
end

-- This closure retains neither the editor nor its conversation. Guard every
-- participating buffer before the first write, and compensate on API failure.
local function rollback(plan, records)
  local policy = { root = plan.root, exclude = plan.exclude }
  local used
  return function()
    if used then return nil, 'empty' end
    for _, item in ipairs(records) do
      local source, err = targets.source(policy, item.target)
      if not source then return nil, err end
      if source.revision ~= item.revision or source.fingerprint ~= item.fingerprint then return nil, 'stale' end
      if targets.locked(item.target.buf) then return nil, 'readonly' end
    end
    for i, item in ipairs(records) do
      local clean = item.clean and vim.deep_equal(item.format, format(item.target.buf))
      if not pcall(replace, item.target.buf, item.before, clean) then
        for j = i - 1, 1, -1 do
          local previous = records[j]
          pcall(replace, previous.target.buf, previous.after, false)
        end
        return nil, 'rollback'
      end
    end
    used = true
    return true
  end
end

-- Extmarks also track accepted text. Inverse splices allow a rollback to
-- preserve unrelated edits made while a different hunk was being reviewed.
local function inverse(edit, group)
  if not group.manual then return group.original.text end
  local reversed = {}
  for _, h in ipairs(edit.hunks) do
    if h.decision == 'accepted' and h.target.path == group.target.path then
      local span, stale = targets.position(h)
      if not span or stale then return end
      reversed[#reversed + 1] = validation.splice(span, targets.expected(h), h.old)
    end
  end
  return validation.overlay(group.current.text, reversed)
end

function M.finish(edit)
  local tx, records = state(edit), {}
  local count = #edit.decisions
  local result = {
    files = {}, accepted = edit.applied, rejected = count - edit.applied,
    remaining = #edit.hunks - count, partial = edit.applied < #edit.hunks,
  }
  local _, err = refresh(edit, tx)
  if err then
    result.stale = true
    validation.inspect(result, edit.plan, edit.config, 'final')
    result.error = err
    return result
  end
  local safe = true
  for _, group in ipairs(tx.ordered) do
    local t, live = group.target, group.current
    if group.original and live and group.original.text ~= live.text then
      result.files[#result.files + 1] = validation.file(t, group.original, live.text)
      local before = inverse(edit, group)
      if not before then
        safe = false
      else
        records[#records + 1] = {
          target = { kind = t.kind, path = t.path, buf = t.buf, bind_absent = t.bind_absent },
          revision = live.revision, fingerprint = live.fingerprint, after = live.text, before = before,
          format = group.format,
          clean = not group.manual and not group.written and not group.modified and vim.bo[t.buf].modified,
        }
      end
    end
    if group.manual then result.partial = true end
  end
  validation.inspect(result, edit.plan, edit.config, 'final')
  if safe and #records > 0 then return result, rollback(edit.plan, records) end
  return result
end

return M
