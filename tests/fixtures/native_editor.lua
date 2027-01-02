-- Scripted turns exercise the real editor, workspace worker and mount.
-- Provider integration tests separately run the installed CLIs.
local api, fn = vim.api, vim.fn
local llmfe = require('llmfe')
local T = { root = fn.tempname(), calls = {}, llmfe = llmfe, api = api, fn = fn }
fn.mkdir(T.root, 'p')
vim.g.mapleader = ','
local function stub(provider)
  return {
    new = function(config)
      local adapter = { config = config }
      function adapter:run(request, output, done)
        assert(not self.closed)
        local argv = assert(config.wrap({ '/usr/bin/true' }))
        local path, patch
        for i, value in ipairs(argv) do
          if value == '--bind' or value == '--ro-bind' then
            if argv[i + 2] == T.root then
              assert(argv[2] == '--target')
              path = '/proc/' .. argv[3] .. '/root' .. argv[i + 1]
            end
            if argv[i + 2]:match('^/tmp/llmfe%-native%-%w+$') then patch = argv[i + 1] .. '/changes.patch' end
          end
        end
        assert(path and path ~= T.root)
        if config.readonly then assert(not request.session_id and patch) end
        local call = {
          adapter = self,
          request = request,
          output = output,
          done = done,
          path = path,
          patch = patch,
          prompt = request.prompt,
          reviewer = config.readonly,
          provider = provider,
        }
        function call:write(name, lines)
          assert(not self.reviewer)
          T.write(name, lines, self.path)
        end
        function call:checkpoint() self.output({ kind = 'checkpoint' }) end
        function call:finish(text, err, id)
          self.done(err, { text = text or '', session_id = id or (self.reviewer and 'review' or 'edit') })
        end
        T.calls[#T.calls + 1] = call
        return function() call.cancelled = true end
      end
      function adapter:close() self.closed = true end
      return adapter
    end,
  }
end
for _, provider in ipairs({ 'opencode', 'codex' }) do
  package.loaded['llmfe.providers.native_' .. provider] = stub(provider)
end

function T.write(path, lines, base)
  local file = (base or T.root) .. '/' .. path
  fn.mkdir(vim.fs.dirname(file), 'p')
  assert(fn.writefile(lines, file) == 0)
end

function T.open(name, lines)
  if lines then T.write(name, lines) end
  vim.cmd('hide edit ' .. fn.fnameescape(T.root .. '/' .. name))
  return api.nvim_get_current_buf()
end

local isolate = require('llmfe.native_isolate')
local runtime = isolate.runtime
isolate.runtime = function(provider) return runtime(provider, '/usr/bin/true') end

function T.setup(options, selection)
  require('llmfe.model').load = function() return selection or { provider = 'codex', model = 'example' } end
  local config = { root = T.root, memory = { persist = false } }
  llmfe.setup(vim.tbl_extend('force', config, options or {}))
end

function T.wait(test, description)
  local ok = vim.wait(10000, test, 3)
  assert(
    ok,
    (description or '') .. ' ' .. vim.inspect({ llmfe.status(), llmfe.report(), fn.execute('messages') })
  )
end

function T.take(readonly)
  T.wait(function() return #T.calls > 0 or llmfe.status().phase == 'error' end, 'provider')
  local call = table.remove(T.calls, 1)
  assert(call and call.reviewer == (readonly or false), vim.inspect(call or llmfe.status()))
  return call
end

function T.idle()
  T.wait(function() return llmfe.status().running == 0 end, 'completion')
end

function T.feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
function T.lines(buf) return api.nvim_buf_get_lines(buf or 0, 0, -1, true) end
function T.contents(buf) return table.concat(T.lines(buf), '\n') end
function T.buffer(name) return require('llmfe.scope').loaded(T.root .. '/' .. name) end
function T.clean()
  T.setup()
  fn.delete(T.root, 'rf')
end
return T
