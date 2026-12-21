--- Runtime configuration for otto harness.

--- @class otto.config.Compact
--- @field keep_tokens integer
--- @field reserve_tokens? integer

--- @class otto.Config
--- @field model? string
--- @field effort? string
--- @field providers table<string, table>
--- @field compact otto.config.Compact

--- @type otto.Config
local DEFAULTS = {
  model = nil,
  effort = nil,
  providers = {},
  compact = {
    keep_tokens = 20000,
    reserve_tokens = nil,
  },
}

local M = vim.deepcopy(DEFAULTS)

--- Reset or apply configuration overrides.
--- @param opts? table
function M.setup(opts)
  local merged = vim.tbl_deep_extend('force', vim.deepcopy(DEFAULTS), opts or {})
  for k in pairs(M) do
    if k ~= 'setup' then M[k] = nil end
  end
  for k, v in pairs(merged) do
    M[k] = v
  end
end

return M
