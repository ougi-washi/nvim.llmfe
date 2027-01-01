-- Neovim UIs may answer asynchronously. Serialize prompts across native
-- sessions and discard answers addressed to a cancelled request.
local M = {}
local queue, active = {}, nil

local function next_question()
  if active then return end
  active = table.remove(queue, 1)
  local item = active
  if not item then return end
  local event = item.event
  local function resolve(answer)
    if active ~= item then return end
    active = nil
    if not item.owner.cancelled then event.reply(answer) end
    vim.schedule(next_question)
  end
  local prompt = item.title .. ' · ' .. (event.title or event.kind)
  if event.detail and event.detail ~= '' then prompt = prompt .. '\n' .. event.detail end
  local ok
  if event.choices then
    ok = pcall(vim.ui.select, event.choices, { prompt = prompt }, function(_, index) resolve(index) end)
  else
    ok = pcall(vim.ui.input, { prompt = prompt .. ' ' }, resolve)
  end
  if not ok then resolve(nil) end
end

function M.ask(owner, title, event)
  -- A provider may resolve an individual prompt elsewhere while another
  -- question is waiting. Its late UI callback must be harmless.
  event.dismiss = function() M.cancel(owner, event) end
  queue[#queue + 1] = { owner = owner, title = title, event = event }
  vim.schedule(next_question)
end

function M.cancel(owner, event)
  local function matches(item) return item and item.owner == owner and (not event or item.event == event) end
  for i = #queue, 1, -1 do
    if matches(queue[i]) then table.remove(queue, i) end
  end
  if matches(active) then
    active = nil
    vim.schedule(next_question)
  end
end

return M
