-- The private working tree, live buffer and decisions have distinct lifetimes.
-- A checkpoint advances only the first two. Repeated scans cannot replay a
-- rejected change, and no disk write is needed to keep a visible change.
local api, uv = vim.api, vim.uv
local range = require('llmfe.range')
local scope = require('llmfe.scope')
local targets = require('llmfe.targets')
local merge = require('llmfe.native.merge')
local stamp = require('llmfe.inventory').stamp
local M = {}

local function format(buf)
  local b = vim.bo[buf]
  return { fileformat = b.fileformat, bomb = b.bomb, eol = b.endofline, fix = b.fixendofline }
end

local function set_format(buf, f)
  if not f then return end
  local b = vim.bo[buf]
  b.fileformat, b.bomb, b.endofline, b.fixendofline = f.fileformat, f.bomb, f.eol, f.fix
  b.modified = true
end

local function text(buf)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  for _, line in ipairs(lines) do
    if line:find('\n', 1, true) then return end
  end
  return table.concat(lines, '\n')
end

-- A native tool can create a file in a new directory. Loading its buffer
-- must not create that directory or follow a symlink through an ancestor.
local function permitted(plan, path)
  if path == '' then return true end
  return require('llmfe.native_files').permitted(plan.root, path, plan.exclude, not uv.fs_lstat(path))
end

local function valid(plan, t)
  local buf = t.buf
  return buf
    and api.nvim_buf_is_loaded(buf)
    and api.nvim_buf_get_name(buf) == t.path
    and vim.bo[buf].buftype == ''
    and not vim.bo[buf].binary
    and permitted(plan, t.path)
end

local function target(edit, run, change)
  local plan, name = edit.plan, change.path
  local t = plan.native.files[name]
  if t then
    if not valid(plan, t) then return nil, 'stale' end
    return t
  end
  local unnamed = run.unnamed and run.unnamed.path == name
  local path = unnamed and '' or vim.fs.joinpath(plan.root, name)
  if not permitted(plan, path) then return nil, 'excluded' end
  local buf = unnamed and run.unnamed.buf or scope.loaded(path)
  local created = false
  if not buf then
    created = change.new and vim.fn.bufnr(path) == -1
    buf = vim.fn.bufadd(path)
    if buf < 1 or not pcall(vim.fn.bufload, buf) then return nil, 'buffer' end
  end
  if run.cancelled then return nil, 'cancelled' end
  t = {
    id = name,
    relative = name,
    path = path,
    buf = buf,
    ns = edit.ns,
    linewise = true,
    kind = change.new and 'new' or 'file',
    created = created,
    stamp = stamp(uv.fs_lstat(path)),
  }
  if not valid(plan, t) then return nil, 'buffer' end
  t.modified, t.format = vim.bo[buf].modified, format(buf)
  t.initial = not t.modified and text(buf) or nil
  plan.native.files[name] = t
  plan.targets[#plan.targets + 1] = t
  return t
end

local function clean(t)
  if
    t.initial
    and not t.written
    and stamp(uv.fs_lstat(t.path)) == t.stamp
    and vim.deep_equal(format(t.buf), t.format)
    and text(t.buf) == t.initial
  then
    vim.bo[t.buf].modified = false
  end
end

local function span(buf, row, stop)
  return { buf = buf, row = row, end_row = stop, col = 0, end_col = 0, linewise = true }
end

local function unmark(h)
  if h.span and api.nvim_buf_is_loaded(h.span.buf) then
    api.nvim_buf_del_extmark(h.span.buf, h.span.ns, h.span.mark)
  end
end

local function anchor(h, row, n)
  unmark(h)
  local t = h.target
  h.span = range.track(span(t.buf, row, row + n), t.ns, true)
end

function M.expected(h) return h.visible and h.variants[h.visible] or h.old end

function M.current(plan, h)
  if not valid(plan, h.target) then return nil, 'buffer' end
  local pos, reason = range.position(h.span)
  if not pos then return nil, reason end
  local ok, live = pcall(range.read, pos)
  if not ok then return nil, 'stale' end
  local stale = pos.col ~= 0 or pos.end_col ~= 0 or not vim.deep_equal(live, M.expected(h))
  local expected = h.visible and h.evidence[h.visible].format or h.old_format
  local options = expected and format(pos.buf)
  if expected and not vim.deep_equal(options, expected) then stale = true end
  return pos, stale, live, options
end

local function replace(pos, lines, f, create_blank)
  api.nvim_buf_call(pos.buf, function()
    if create_blank or not vim.deep_equal(range.read(pos), lines) then range.apply(pos, lines) end
    if f and not vim.deep_equal(format(pos.buf), f) then set_format(pos.buf, f) end
  end)
end

local function past(update, h)
  local pos = range.position(h.span)
  if not pos or pos.row < update.row or pos.end_row > update.stop or pos.col ~= 0 or pos.end_col ~= 0 then
    return
  end
  if not vim.deep_equal(range.read(pos), M.expected(h)) then return end
  return pos
end

local function splice(lines, start, stop, replacement)
  local out = start > 0 and vim.list_slice(lines, 1, start) or {}
  vim.list_extend(out, replacement)
  if stop < #lines then vim.list_extend(out, lines, stop + 1) end
  return out
end

-- The editor can change individual options between tool writes. Preserve
-- those options on the undo side, alongside the original, unedited text.
local function undo_format(h)
  if not h.old_format then return end
  local shown = h.visible and h.evidence[h.visible].format or h.old_format
  local undo = vim.deepcopy(h.old_format)
  for key, value in pairs(format(h.target.buf)) do
    if value ~= shown[key] then undo[key] = value end
  end
  return undo
end

-- Lift an earlier edit into the new interval, retaining its original undo
-- text and all comparable versions. Never infer consent from visible text.
local function versions(h, u, run)
  local original = u.old
  for i = #u.previous, 1, -1 do
    local prev = u.previous[i]
    if prev.extra then h.extra = true end
    local position = past(u, prev)
    if not position or prev.conflict or prev.decision == 'rejected' and run.focus ~= prev then
      h.conflict = true
    elseif not h.conflict then
      local from, to = position.row - u.row, position.end_row - u.row
      original = splice(original, from, to, prev.old)
      h.old_format = undo_format(prev) or h.old_format
      if #u.previous == 1 then
        for j, variant in ipairs(prev.variants) do
          h.variants[j] = splice(u.old, from, to, variant)
          h.evidence[j] = prev.evidence[j]
        end
      end
    end
  end
  h.old = h.conflict and u.old or original
end

local function outside(run, name, u)
  local focus = run.location
  if not run.selected then return not run.targets[name] end
  if name ~= focus.path then return true end
  local last = u.original + u.removed
  if u.original < focus.row or last > focus.stop then return true end
  if not focus.linewise then
    if u.original == focus.row and focus.col > 0 then
      if not u.old[1] or not u.new[1] or u.old[1]:sub(1, focus.col) ~= u.new[1]:sub(1, focus.col) then
        return true
      end
    end
    if last == focus.stop then
      local suffix = u.old[#u.old] and u.old[#u.old]:sub(focus.end_col + 1) or ''
      if suffix ~= '' and not vim.endswith(u.new[#u.new] or '', suffix) then return true end
    end
  end
  return false
end

local function update_format(t, change, prior)
  if change.eol == nil then return end
  local current = format(t.buf)
  local f = {
    fileformat = change.fileformat,
    bomb = change.bomb,
    eol = change.eol,
    fix = (current.fix or prior and not prior.eol and t.format.fix or false) and change.eol,
  }
  if not f.fileformat or vim.deep_equal(current, f) then return end
  local base = prior
    or not change.new
      and {
        eol = change.old_eol,
        fileformat = change.old_fileformat,
        bomb = change.old_bomb,
      }
  local conflict = false
  if base then
    for _, key in ipairs({ 'eol', 'fileformat', 'bomb' }) do
      if f[key] == base[key] then
        f[key] = current[key]
      elseif current[key] ~= base[key] and current[key] ~= f[key] then
        conflict = true
      end
    end
    if f.eol == current.eol then f.fix = current.fix end
    if vim.deep_equal(f, current) then return end
  end
  return f, conflict
end

-- Several tools can write the same text with different line endings.
-- The buffer has only one set of file options. Keep its undo state in
-- one hunk across all of those writes, even if another line also changed.
local function format_owner(plan, t, updates, kept)
  for _, u in ipairs(updates) do
    for _, h in ipairs(u.previous) do
      if h.old_format then return u end
    end
  end
  for i, h in ipairs(kept) do
    if h.old_format or #kept == 1 and #updates == 0 and not h.decision then
      local pos, stale, live = M.current(plan, h)
      if not pos then return end
      table.remove(kept, i)
      local u = {
        first = h.first,
        last = h.last,
        original = h.first,
        removed = h.last - h.first,
        row = pos.row,
        stop = pos.end_row,
        old = live,
        new = M.expected(h),
        previous = { h },
        blank = h.evidence[h.visible or h.variant].blank_file,
        conflict = stale,
      }
      local index = 1
      while updates[index] and updates[index].row < u.row do
        index = index + 1
      end
      table.insert(updates, index, u)
      return u
    end
  end
  if #updates == 0 then
    local row = api.nvim_buf_line_count(t.buf) - 1
    updates[1] = {
      first = row,
      last = row,
      original = row,
      removed = 0,
      row = row,
      stop = row,
      old = {},
      new = {},
      previous = {},
    }
  end
  return updates[1]
end

local endings = { unix = 'LF', dos = 'CRLF', mac = 'CR' }
local function format_detail(before, after)
  if not before or not after then return end
  local details = {}
  if before.fileformat ~= after.fileformat then
    details[#details + 1] = endings[before.fileformat] .. ' → ' .. endings[after.fileformat]
  end
  if before.bomb ~= after.bomb then details[#details + 1] = after.bomb and '+BOM' or '−BOM' end
  if before.eol ~= after.eol then details[#details + 1] = after.eol and '+EOL' or '−EOL' end
  if #details > 0 then return table.concat(details, '  ') end
end

local function revise(run, t, u, f, blocked)
  local prior = #u.previous == 1 and u.previous[1]
  if
    prior
    and prior.decision == 'rejected'
    and prior ~= run.focus
    and not f
    and vim.deep_equal(u.old, prior.old)
    and (vim.deep_equal(u.new, prior.old) or vim.deep_equal(u.new, prior.variants[prior.committed]))
  then
    -- A revert can temporarily remove the change from the cumulative diff.
    -- Keep the rejected interval through that gap and a later reintroduction.
    prior.first, prior.last = u.first, u.last
    return prior
  end
  local h = {
    first = u.first,
    last = u.last,
    offset = u.original,
    target = t,
    variants = {},
    evidence = {},
    conflict = u.conflict or blocked,
    extra = outside(run, t.relative, u),
  }
  versions(h, u, run)
  if f then h.old_format = h.old_format or format(t.buf) end
  local evidence = {
    refs = {},
    report = run.report,
    log = run.activity.log,
    references = run.references,
    refinement = run.refinement,
    blank_file = u.blank,
    format = f or not h.conflict and h.old_format and format(t.buf) or nil,
  }
  evidence.format_detail = format_detail(h.old_format, evidence.format)
  h.variant = #h.variants + 1
  h.variants[h.variant], h.evidence[h.variant] = u.new, evidence
  if not h.conflict then
    replace(span(t.buf, u.row, u.stop), u.new, f, u.blank)
    h.visible = h.variant
  end
  for _, prior in ipairs(u.previous) do
    unmark(prior)
  end
  if
    not h.conflict
    and not u.blank
    and vim.deep_equal(h.old, u.new)
    and vim.deep_equal(h.old_format, evidence.format)
  then
    return
  end
  anchor(h, u.row, #M.expected(h))
  return h
end

-- Called once at the start of a new *user* turn, including refinement.
-- Subsequent tool completions use the preceding private revision as base.
function M.begin(edit, run)
  run.seen = {}
  for _, h in ipairs(edit.hunks or {}) do
    local pos = range.position(h.span)
    if pos then
      h.first, h.last = pos.row, pos.end_row
    end
  end
end

local function reconcile(edit, run, change, batch)
  local name = change.path
  local prior = run.seen[name]
  if change.withdrawn and (change.new or not run.focus) then
    -- Unwind the exact preview, including a new file's placeholder line
    -- and format. An absent file has no line endings to merge. Decisions
    -- and later typing still go through the ordinary three-way comparison.
    local t = edit.plan.native.files[name]
    local hunks = batch.by_file[t]
    if hunks and not t.written and not vim.iter(hunks):any(function(h) return h.decision end) then
      local restored, reason = M.rollback({ plan = edit.plan, hunks = hunks })
      if restored or reason == 'empty' then
        for _, h in ipairs(hunks) do
          unmark(h)
        end
        batch.by_file[t], batch.updated = nil, true
        return true
      end
    end
  end
  if
    prior
    and prior.after == change.after
    and prior.eol == change.eol
    and prior.bomb == change.bomb
    and prior.fileformat == change.fileformat
  then
    return true
  end
  local t, reason = target(edit, run, change)
  if not t then return nil, reason end
  local live = text(t.buf)
  if not live or not scope.is_text(live) then return nil, 'binary' end
  local base = prior and prior.after or change.before or ''
  local siblings = batch.by_file[t] or {}
  local updates, kept, revisions = merge.plan(base, live, change.after, siblings)
  local f, format_conflict = update_format(t, change, prior)
  if change.new and not change.withdrawn and change.after == '' then
    -- Both an empty file and a single line break look like the initial
    -- Neovim placeholder. Materialize a real line so :w preserves bytes.
    if not prior then
      local lines = vim.split(live, '\n', { plain = true })
      updates[1] = {
        first = 0,
        last = 1,
        original = 0,
        removed = 0,
        row = 0,
        stop = #lines,
        old = lines,
        new = { '' },
        previous = {},
        conflict = live ~= '',
      }
    end
    if updates[1] then updates[1].blank = true end
    f = f or format(t.buf)
  end
  local owner = f and format_owner(edit.plan, t, updates, kept)
  if f and not owner then return nil, 'stale' end
  local blocked = targets.locked(t.buf) or not run.ws:current(name)
  if t.created and not prior and vim.bo[t.buf].modified then blocked = true end
  for i = #updates, 1, -1 do
    local u = updates[i]
    local h = revise(run, t, u, u == owner and f or nil, blocked or u == owner and format_conflict)
    if h then
      kept[#kept + 1] = h
      if batch.active and vim.tbl_contains(u.previous, batch.active) then batch.active = h end
    end
  end
  if #kept == 0 then clean(t) end
  batch.by_file[t], batch.updated = kept, true
  if run.selected and name == run.location.path then merge.relocate(run.location, revisions) end
  run.seen[name] = change
  return true
end

function M.count(edit)
  edit.applied, edit.decisions = 0, {}
  for _, h in ipairs(edit.hunks or {}) do
    if h.decision then
      if h.decision == 'accepted' then edit.applied = edit.applied + 1 end
      edit.decisions[#edit.decisions + 1] = h.decision
    end
  end
  local report = edit.inspection
  if report then
    report.decisions = {
      accepted = edit.applied,
      rejected = #edit.decisions - edit.applied,
      remaining = #(edit.hunks or {}) - #edit.decisions,
    }
  end
end

function M.sync(edit, run, changes)
  local present, problems, operations = {}, {}, {}
  local batch = { by_file = {}, active = edit.hunks and edit.hunks[edit.index] }
  for _, h in ipairs(edit.hunks or {}) do
    local file = batch.by_file[h.target] or {}
    file[#file + 1], batch.by_file[h.target] = h, file
  end
  local function process(change)
    local ok, success, reason = pcall(reconcile, edit, run, change, batch)
    if not success or not ok then
      problems[#problems + 1] = change.path .. '  ' .. (ok and reason or tostring(success))
    end
  end
  for _, change in ipairs(changes) do
    if run.cancelled then return end
    if change.kind == 'text' then
      present[change.path] = true
      process(change)
    else
      operations[#operations + 1] = change
    end
  end
  -- The scan is cumulative. A missing previously edited path means the
  -- agent reverted it, removed it or changed it to a disk-only operation.
  for name, old in pairs(run.seen) do
    if not present[name] then
      process({
        path = name,
        kind = 'text',
        withdrawn = true,
        before = old.before,
        after = old.before or '',
        new = old.new,
        fileformat = old.old_fileformat,
        bomb = old.old_bomb,
        eol = old.old_eol,
        old_fileformat = old.fileformat,
        old_bomb = old.bomb,
        old_eol = old.eol,
      })
      run.seen[name] = nil
    end
  end
  if batch.updated then
    local hunks = {}
    for _, file in pairs(batch.by_file) do
      vim.list_extend(hunks, file)
    end
    table.sort(hunks, function(a, b)
      if a.target == b.target then return a.first < b.first end
      return a.target.relative < b.target.relative
    end)
    edit.hunks, edit.index = #hunks > 0 and hunks or nil, #hunks > 0 and 1 or nil
    edit.plan.native.hunks = edit.hunks
    for i, h in ipairs(hunks) do
      if batch.active == h then
        edit.index = i
        break
      end
    end
    M.count(edit)
  end
  return operations, problems
end

function M.decide(edit, h, accept)
  local pos, stale, live, options = M.current(edit.plan, h)
  if not pos then return nil, 'stale' end
  if stale then
    if
      not accept
      and options
      and pos.col == 0
      and pos.end_col == 0
      and vim.deep_equal(live, M.expected(h))
    then
      h.old_format = undo_format(h)
    else
      -- The caller has confirmed a conflict or is declining it. Preserve
      -- the user's exact version as the rollback side of that decision.
      h.old, h.visible, h.old_format = live, nil, options
      anchor(h, pos.row, #live)
    end
  end
  local next_version = accept and h.variant or nil
  if h.visible ~= next_version then
    if targets.locked(pos.buf) then return nil, 'readonly' end
    local replacement = accept and h.variants[h.variant] or h.old
    local f = accept and h.evidence[h.variant].format or h.old_format
    if not pcall(replace, pos, replacement, f, accept and h.evidence[h.variant].blank_file) then
      return nil, 'buffer'
    end
    anchor(h, pos.row, #replacement)
    h.visible = next_version
    if not accept then clean(h.target) end
  end
  h.decision, h.committed = accept and 'accepted' or 'rejected', h.variant
  h.evidence[h.variant].decision = h.decision
  h.conflict = false
  M.count(edit)
  return true
end

-- Check every hunk before touching any buffer. A late user edit must never
-- be reverted as part of the group, even when a sibling is still pristine.
function M.rollback(group)
  local changes = {}
  for _, h in ipairs(group.hunks or {}) do
    if h.visible then
      local pos, stale = M.current(group.plan, h)
      if not pos or stale then return nil, 'stale' end
      if targets.locked(pos.buf) then return nil, 'readonly' end
      changes[#changes + 1] = { h = h, pos = pos, format = format(pos.buf) }
    end
  end
  if #changes == 0 then return nil, 'empty' end
  table.sort(changes, function(a, b)
    if a.pos.buf ~= b.pos.buf then return a.pos.buf < b.pos.buf end
    return a.pos.row > b.pos.row
  end)
  for i, c in ipairs(changes) do
    if not pcall(replace, c.pos, c.h.old, c.h.old_format) then
      for j = i - 1, 1, -1 do
        local prev = changes[j]
        prev.pos.end_row = prev.pos.row + #prev.h.old
        pcall(replace, prev.pos, M.expected(prev.h), prev.format)
        anchor(prev.h, prev.pos.row, #M.expected(prev.h))
      end
      return nil, 'rollback'
    end
  end
  local checked = {}
  for _, c in ipairs(changes) do
    if not checked[c.h.target] then
      clean(c.h.target)
      checked[c.h.target] = true
    end
  end
  return true
end

return M
