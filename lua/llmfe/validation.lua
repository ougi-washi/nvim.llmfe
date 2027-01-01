local diagnostics = require('llmfe.diagnostics')
local patch = require('llmfe.patch')
local project = require('llmfe.project')
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local M = {}

local function denied(code, path, line, message)
  return nil, code, { {
    path = path or '', line = line or 1, last = line or 1,
    source = 'scope', severity = 'error', message = message or code,
  } }
end

local function lines(text) return vim.split(text, '\n', { plain = true }) end

-- Work in the same byte coordinates as nvim_buf_set_text. An extra LF
-- represents the boundary after Neovim's last line, including a blank line.
function M.splice(span, old, replacement)
  local function encode(xs)
    if #xs == 0 then return '' end
    return table.concat(xs, '\n') .. (span.linewise and '\n' or '')
  end
  return { span = span, before = encode(old), after = encode(replacement) }
end

function M.overlay(text, edits)
  local offsets, source = { [0] = 1 }, text .. '\n'
  for i in source:gmatch('\n()') do offsets[#offsets + 1] = i end
  for _, e in ipairs(edits) do
    local s = e.span
    if not offsets[s.row] or not offsets[s.end_row] then return nil, 'stale' end
    if s.linewise and (s.col ~= 0 or s.end_col ~= 0) then return nil, 'stale' end
    e.first, e.stop = offsets[s.row] + s.col, offsets[s.end_row] + s.end_col
    if e.first > e.stop or source:sub(e.first, e.stop - 1) ~= e.before then return nil, 'stale' end
  end
  -- A characterwise insertion can precede a deletion at the same byte
  -- when the first selected line is empty. Both refer to the original.
  table.sort(edits, function(a, b)
    if a.first == b.first then return a.stop < b.stop end
    return a.first < b.first
  end)
  local pieces, cursor, previous = {}, 1
  for _, e in ipairs(edits) do
    if e.first < cursor or (e.first == previous and e.first == e.stop) then return nil, 'overlap' end
    pieces[#pieces + 1] = source:sub(cursor, e.first - 1)
    pieces[#pieces + 1] = e.after
    cursor, previous = e.stop, e.first
  end
  pieces[#pieces + 1] = source:sub(cursor)
  return table.concat(pieces):sub(1, -2)
end

function M.file(t, source, result)
  return {
    id = t.id, ids = { t.id }, path = t.relative, new = t.kind == 'new', ft = source.ft,
    before = source.text, after = result, revision = source.revision,
    fingerprint = source.fingerprint, after_fingerprint = vim.fn.sha256(result),
  }
end

function M.inspect(report, plan, config, phase)
  local keys = {}
  for _, file in ipairs(report.files) do
    keys[#keys + 1] = file.path .. '\0' .. file.fingerprint .. file.after_fingerprint
  end
  table.sort(keys)
  report.fingerprint = vim.fn.sha256(table.concat(keys, '\0'))
  report.diagnostics = {}
  report.error = diagnostics.check(report, plan, config, phase)
  return report.error
end

local function changed_rows(t, hunks, edits)
  for _, h in ipairs(hunks) do
    if h.target == t then
      local row, stale = targets.relocate(h.offset, #h.old, t.changes)
      if stale then return nil, 'stale' end
      local pos = { row = row, end_row = row + #h.old, col = 0, end_col = 0, linewise = true }
      edits[#edits + 1] = M.splice(pos, h.old, h.variants[1])
    end
  end
  return true
end

local function stage(group, t, replacement, hunks)
  if group.result or not t.span and #group.ids > 0 then return nil, 'overlap' end
  group.ids[#group.ids + 1] = t.id
  if not t.span then
    if t.text ~= group.source.text then return changed_rows(t, hunks, group.edits) end
    group.result = replacement
    return true
  end
  local span = t.span
  if span.mark then
    span = range.position(span)
    if not span then return nil, 'stale' end
  end
  local empty = span.linewise and span.row == span.end_row
  if empty and not (t.revision and t.text == '') then return nil, 'stale' end
  local old = empty and {} or lines(t.text)
  local new = span.linewise and replacement == '' and {} or lines(replacement)
  group.edits[#group.edits + 1] = M.splice(span, old, new)
  return true
end

-- A recurring, exact identifier substitution is a dependency candidate,
-- not proof that two names refer to the same symbol. Never auto-apply it.
local function words(xs)
  local entries = {}
  for _, line in ipairs(xs) do
    for word in line:gmatch('[%a_\128-\255][%w_\128-\255]*') do entries[#entries + 1] = word end
  end
  return entries
end

function M.relate(hunks, evidence)
  if #hunks < 2 then return end
  local substitutions, facts = {}, {}
  for _, key in ipairs({ 'resolved_symbols', 'inspected_callers' }) do
    for _, item in ipairs(evidence and evidence[key] or {}) do
      if item.matched and item.method == 'lsp' then
        local list = facts[item.path] or {}
        list[#list + 1] = item
        facts[item.path] = list
      end
    end
  end
  local function record(key, index)
    local group = substitutions[key] or {}
    if group[#group] ~= index then group[#group + 1] = index end
    substitutions[key] = group
  end
  for i, h in ipairs(hunks) do
    h.links = nil
    local a, b = words(h.old), words(h.variants[h.variant])
    local first = h.offset + 1 + (h.target.span and h.target.span.row or 0)
    for _, item in ipairs(facts[h.target.relative] or {}) do
      if item.last >= first and item.line < first + #h.old and vim.tbl_contains(a, item.symbol) then
        record(item.symbol, i)
      end
    end
    if #a == #b then
      for j, token in ipairs(a) do
        if token ~= b[j] then record(token .. '\0' .. b[j], i) end
      end
    end
  end
  for _, members in pairs(substitutions) do
    if #members > 1 then
      for _, index in ipairs(members) do
        local h = hunks[index]
        h.links = h.links or {}
        h.links[#h.links + 1] = members
      end
    end
  end
end

local function instructed(instruction, actions)
  for word in instruction:lower():gmatch('%a+') do
    if actions[word] then return true end
  end
end
local deletions = {
  remove = true, delete = true, clear = true, erase = true, wipe = true,
  drop = true, purge = true, empty = true, truncate = true,
}
local whole = {
  all = true, contents = true, everything = true, entire = true, file = true, buffer = true, whole = true,
}
local function clearing(instruction)
  -- A request to remove one thing isn't consent to erase its entire file.
  local first = vim.trim(instruction:match('[^\n]*')):lower()
  if deletions[first] then return true end
  if first:find('%f[%a]not%f[%A]') or first:find("n't") then return false end
  return instructed(first, deletions) and instructed(first, whole)
end

function M.policy(before, after, instruction, work)
  if project.sensitive(before, work) or project.sensitive(after, work) then return 'excluded' end
  if before:find('%S') and not after:find('%S') and not clearing(instruction or '') then return 'deletion' end
end
local formatting = {
  format = true, reformat = true, whitespace = true, tabs = true, spaces = true,
  indent = true, indentation = true, reindent = true, align = true, trim = true,
  normalize = true, cleanup = true, style = true, spacing = true, trailing = true,
}

-- Only detached layout-only hunks are suspect. Indentation on a line with
-- substantive changes, or a directly selected region, may be necessary.
local function stray_format(hunks, instruction)
  if #hunks < 2 or instructed(instruction, formatting) then return end
  local layout, substantive
  for _, h in ipairs(hunks) do
    if h.target.kind == 'file' and not h.target.revision then
      local new, same = h.variants[h.variant], true
      if #new ~= #h.old then same = false end
      for i, line in ipairs(h.old) do
        if not same or vim.trim(line) ~= vim.trim(new[i]) then same = false break end
      end
      if same then layout = h else substantive = true end
    end
  end
  if substantive then return layout end
end

-- Validate all editable regions together. Never hand partial selections to
-- parsers as if they were standalone files, including on a refinement.
function M.check(plan, proposal, config, work)
  local hunks, problem, replacements = patch.build(plan.targets, proposal, work)
  if not hunks then return denied(problem) end
  local report = { hunks = hunks, replacements = replacements, files = {}, stale = false }
  local instruction = plan.instruction or ''
  local formatting_hunk = stray_format(hunks, instruction)
  if formatting_hunk then
    return denied('format', formatting_hunk.target.relative, formatting_hunk.offset + 1, 'unrelated formatting')
  end
  local groups, ordered = {}, {}
  for _, t in ipairs(plan.targets) do
    if replacements[t] then
      local group = groups[t.path]
      if not group then
        local source, err = targets.source(plan, t)
        if not source then return denied(err, t.relative) end
        if work then work:checkpoint() end
        group = { source = source, target = t, edits = {}, ids = {} }
        groups[t.path], ordered[#ordered + 1] = group, group
      end
      local ok, err = stage(group, t, replacements[t], hunks)
      if not ok then
        if err ~= 'stale' then return denied(err, t.relative) end
        group.stale = true
      end
    end
  end
  for _, group in ipairs(ordered) do
    local source, t, after, err = group.source, group.target, group.result, nil
    if not after and not group.stale then after, err = M.overlay(source.text, group.edits) end
    if group.stale or err == 'stale' then
      -- Keep a non-actionable stale marker so ,a can refresh the exact range.
      report.stale = true
    elseif not after then
      return denied(err, t.relative)
    elseif source.text ~= after then
      local blocked = M.policy(source.text, after, instruction, work)
      if blocked then
        return denied(blocked, t.relative, 1, blocked == 'deletion' and 'unexpected removal of all file contents' or nil)
      end
      local file = M.file(t, source, after)
      file.ids = group.ids
      report.files[#report.files + 1] = file
      if work then work:checkpoint() end
    end
  end
  M.relate(hunks, plan.evidence)
  local err = M.inspect(report, plan, config)
  if err then return nil, err, report.diagnostics end
  -- An adapter can yield or change another buffer while inspecting the
  -- candidate. Never transfer its verdict to an unexamined revision.
  if (work or config.semantic) and not report.stale then
    for _, group in ipairs(ordered) do
      local latest, reason = targets.source(plan, group.target, group.source)
      if not latest then return denied(reason, group.target.relative) end
      if latest.revision ~= group.source.revision or latest.fingerprint ~= group.source.fingerprint then
        report.stale = true
        break
      end
    end
  end
  if report.stale then
    for _, h in ipairs(hunks) do h.stale = true end
    report.syntax, report.semantic, report.diagnostics = 'skipped', 'skipped', {}
  end
  return report
end

return M
