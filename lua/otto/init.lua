local config = require('otto.config')
local providers = require('otto.providers')

local M = {}

local initialized = false

--- Configure otto and register built-in providers (idempotent).
--- @param opts? table
function M.setup(opts)
  config.setup(opts)
  if not initialized then
    initialized = true
    providers.register_builtins()
  end
end

--- Create a new session and open its buffer.
--- @param opts? otto.session.Opts | string Display name or full session options
function M.new(opts)
  if not initialized then M.setup() end
  require('otto.view').new(type(opts) == 'string' and { name = opts } or opts)
end

--- Open a buffer for an `otto.Session` or `otto://` URI.
--- @param target otto.Session | string
function M.open(target)
  if not initialized then M.setup() end
  require('otto.view').open(target)
end

--- Append a `path:first-last` reference for the current file to the most recent session input.
--- @param first integer
--- @param last integer
function M.send(first, last)
  local path = vim.fn.expand('%:.')
  M.append(first == last and ('`%s:%d`'):format(path, first) or ('`%s:%d-%d`'):format(path, first, last))
end

--- Append text to the target or most recently used session input (or a new one) and enter insert mode.
--- @param text string
--- @param session_bufnr? integer
function M.append(text, session_bufnr)
  if not initialized then M.setup() end
  require('otto.view').append(text, session_bufnr)
end

--- Register (or replace) a session command, run as `:Otto <name>` and from the palette.
--- @param cmd otto.Command
function M.command(cmd) require('otto.view.ui.commands').register(cmd) end

return M
