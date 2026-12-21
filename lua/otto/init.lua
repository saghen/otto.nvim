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

return M
