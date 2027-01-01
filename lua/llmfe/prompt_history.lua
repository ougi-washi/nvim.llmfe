-- Keep the user's recall list separate from provider memory. A draft must
-- never become model input until the user explicitly submits it.
local Journal = require('llmfe.journal')
local M = {}

local function safe(text)
  return type(text) == 'string' and text:find('%S')
    and require('llmfe.scope').is_text(text) and not require('llmfe.project').sensitive(text)
end

function M.open(root, session)
  local history = {}
  if not session.config.memory.persist then return history end
  local journal = Journal.open(root, 'prompts')
  local ok = journal:read(function(text)
    if safe(text) and text ~= history[#history] then history[#history + 1] = text end
  end)
  if not ok then session.warning = 'state' end
  history.save = function(text)
    if safe(text) and not journal:append(text) then session.warning = 'state' end
  end
  return history
end

function M.forget(root, history)
  -- An InsertLeave callback may still be queued for a cancelled prompt.
  if history then history.save = nil end
  return Journal.open(root, 'prompts'):forget()
end

return M
