--- Credential store (`0600`) and per-provider OAuth refresh serialization.

local util = require('otto.util')

--- @class otto.auth.Credential
--- @field type 'api_key' | 'oauth' | 'headers'
--- @field token? string
--- @field refresh? string
--- @field expires? integer
--- @field headers? table<string, string>
--- @field meta? table

--- @alias otto.auth.OAuthStep
--- | { kind: 'paste', url: string, prompt?: string, notice?: string, finish: async fun(input: string): otto.auth.Credential }
--- | { kind: 'poll',  url: string, code?: string,   notice?: string, finish: async fun(): otto.auth.Credential }

--- @class otto.auth.OAuth
--- @field start async fun(self: otto.auth.OAuth): otto.auth.OAuthStep
--- @field refresh async fun(self: otto.auth.OAuth, cred: otto.auth.Credential): otto.auth.Credential

local M = {}

local REFRESH_WINDOW_MS = 5 * 60 * 1000
local with_refresh_lock = util.keyed_mutex()
local DEFAULT_ROOT = vim.fs.joinpath(vim.fn.stdpath('data'), 'otto', 'auth')

--- @return string
function M.root() return M.dir or DEFAULT_ROOT end

--- @param provider_id string
--- @return string
local function cred_path(provider_id) return vim.fs.joinpath(M.root(), provider_id .. '.json') end

--- @param provider_id string
--- @return otto.auth.Credential?
local function read_stored_cred(provider_id)
  local content = util.read_file(cred_path(provider_id))
  if not content or content == '' then return nil end
  local decoded = util.json_decode(content)
  if not decoded or type(decoded.type) ~= 'string' then return nil end
  return decoded
end

--- Atomically persist credential with `0600` permissions in a `0700` dir (fast-event safe).
--- @param provider_id string
--- @param cred otto.auth.Credential
function M.set(provider_id, cred)
  util.write_atomic(cred_path(provider_id), vim.json.encode(cred), { mode = 384, dir_mode = 448 })
end

--- Remove stored credential for a provider.
--- @param provider_id string
function M.delete(provider_id) pcall(vim.uv.fs_unlink, cred_path(provider_id)) end

--- @param cred otto.auth.Credential
--- @param force? boolean
--- @return boolean
local function needs_refresh(cred, force)
  if cred.type ~= 'oauth' or not cred.refresh then return false end
  if force then return true end
  return cred.expires ~= nil and (cred.expires - util.epoch_ms()) <= REFRESH_WINDOW_MS
end

--- Resolve active credential for a provider, refreshing OAuth tokens when needed.
--- @async
--- @param provider otto.Provider
--- @param opts? { force_refresh?: boolean }
--- @return otto.auth.Credential?
function M.get(provider, opts)
  if not provider.env and not provider.oauth and not provider.resolve_auth then return nil end

  if provider.resolve_auth then
    local cred = provider:resolve_auth(opts)
    if cred then return cred end
  end

  local cred = read_stored_cred(provider.id)
  if cred then
    local force = opts and opts.force_refresh
    if provider.oauth and needs_refresh(cred, force) then
      return with_refresh_lock(provider.id, function()
        local latest = read_stored_cred(provider.id) or cred
        -- Skip refresh if another coroutine/process already rotated or replaced the token on disk.
        if not needs_refresh(latest, force and latest.token == cred.token) then return latest end
        local ok, refreshed = util.pcall(provider.oauth.refresh, provider.oauth, latest)
        if not ok then
          error(util.error('auth', ('OAuth refresh failed for %s: %s'):format(provider.id, tostring(refreshed))), 0)
        end
        M.set(provider.id, refreshed)
        return refreshed
      end)
    end
    return cred
  end

  if provider.env then
    for _, var in ipairs(provider.env) do
      local val = vim.env[var]
      if val and val ~= '' then return { type = 'api_key', token = val } end
    end
  end

  error(util.error('auth', ('no credentials configured for provider %q'):format(provider.id)), 0)
end

return M
