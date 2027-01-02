local uv = vim.uv
local isolate = require('llmfe.native_isolate')
local M = {}

function M.read(options, done, notify)
  local provider, root = options.provider, options.root or vim.fn.getcwd()
  local private, adapter, cancel, finished
  local function cleanup()
    if adapter then
      if adapter.close then adapter:close() else adapter.stop() end
    end
    if private then uv.fs_rmdir(private) end
  end
  local function complete(err, result)
    if finished then return end
    finished = true
    cleanup()
    done(err, result)
  end
  local function start()
    if provider == 'codex' or provider == 'opencode' then
      local config = {}
      if options.discovery == false then
        local isolated = require('llmfe.providers.' .. provider)
        config.root = require('llmfe.providers.process').workspace(root)
        if not config.root then return complete('workspace') end
        config.wrap = isolated.command or function(argv) return argv end
        config.environment = isolated.environment
      else
        private = uv.fs_mkdtemp('/tmp/llmfe-models-XXXXXX')
        if not private then return complete('workspace') end
        root = uv.fs_realpath(root)
        if not root or not isolate.valid_root(root) then root = private end
        local ws = { provider = provider, root = root, private = private, path = private }
        config.root = root
        config.wrap = function(argv)
          if vim.fn.executable('/usr/bin/bwrap') == 0 then return nil, 'Bubblewrap' end
          return isolate.command(ws, argv, true)
        end
      end
      adapter = require('llmfe.providers.native_' .. provider).new(config)
      cancel = adapter:catalog(complete, notify)
    else
      adapter = require('llmfe.providers.' .. provider).new()
      adapter.start({ root = root, memory = { persist = false }, url = options.url })
      cancel = adapter.catalog(complete, notify)
    end
  end
  if not pcall(start) then complete('provider') end
  return function()
    if finished then return end
    finished = true
    if cancel then cancel() end
    cleanup()
  end
end

return M
