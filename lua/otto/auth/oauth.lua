--- Reusable OAuth helpers (PKCE, JWT decode, polling, token exchange, PKCE paste flow).

local async = vim.async
local http = require('otto.http')
local util = require('otto.util')

local M = {}

local function base64url_encode(bytes) return (vim.base64.encode(bytes):gsub('%+', '-'):gsub('/', '_'):gsub('=+$', '')) end

local function base64url_decode(str)
  local normalized = str:gsub('-', '+'):gsub('_', '/')
  local remainder = #normalized % 4
  if remainder > 0 then normalized = normalized .. string.rep('=', 4 - remainder) end
  local ok, decoded = pcall(vim.base64.decode, normalized)
  return ok and decoded or nil
end

local function hex_to_bytes(hex)
  return (hex:gsub('..', function(cc) return string.char(tonumber(cc, 16)) end))
end

local function resolve_cfg(cfg) return type(cfg) == 'function' and cfg() or cfg end

--- @param cfg table
--- @param body table
--- @param prev? otto.auth.Credential
--- @return otto.auth.Credential
local function to_credential(cfg, body, prev)
  local expires_in = tonumber(body.expires_in)
  return {
    type = 'oauth',
    token = body.access_token,
    refresh = type(body.refresh_token) == 'string' and body.refresh_token or (prev and prev.refresh or nil),
    expires = expires_in and (util.epoch_ms() + expires_in * 1000) or nil,
    meta = cfg.parse_meta and cfg.parse_meta(body) or (prev and prev.meta or nil),
  }
end

--- Generate PKCE verifier, S256 challenge, and CSRF state.
--- @param verifier? string
--- @return { verifier: string, challenge: string, state: string }
function M.pkce(verifier)
  verifier = verifier or base64url_encode(assert(vim.uv.random(32)))
  return {
    verifier = verifier,
    challenge = base64url_encode(hex_to_bytes(vim.fn.sha256(verifier))),
    state = base64url_encode(assert(vim.uv.random(24))),
  }
end

--- Decode the payload segment of a JWT without signature verification.
--- @param token? string
--- @return table?
function M.jwt_payload(token)
  if type(token) ~= 'string' then return nil end
  local encoded_payload = token:match('^[^.]+%.([^.]+)%.')
  local payload_json = encoded_payload and base64url_decode(encoded_payload) or nil
  if not payload_json then return nil end
  return util.json_decode(payload_json)
end

--- Poll an async step until it returns a value or deadline expires.
--- @async
--- @param opts { interval_ms?: integer, timeout_ms?: integer, step: async fun(): any?, ('pending' | 'slow_down')? }
--- @return any
function M.poll(opts)
  local interval_ms = opts.interval_ms or 5000
  local deadline_ms = opts.timeout_ms and (vim.uv.now() + opts.timeout_ms) or nil
  while true do
    local result, status = opts.step()
    if result ~= nil then return result end
    if status == 'slow_down' then interval_ms = interval_ms + 5000 end
    if deadline_ms and vim.uv.now() >= deadline_ms then error('OAuth polling timed out', 0) end
    async.sleep(interval_ms)
  end
end

--- Exchange an authorization code or refresh token for an `otto.auth.Credential`.
--- @async
--- @param cfg table
--- @param params table<string, any>
--- @param prev? otto.auth.Credential
--- @return otto.auth.Credential
function M.exchange(cfg, params, prev)
  local req_params = vim.deepcopy(params)
  if cfg.client_id and req_params.client_id == nil then req_params.client_id = cfg.client_id end
  if cfg.client_secret and req_params.client_secret == nil then req_params.client_secret = cfg.client_secret end
  local res, decoded = http.post(cfg.token_url, req_params, cfg.encoding or 'form', cfg.headers)
  if res.status < 200 or res.status >= 300 or not decoded or type(decoded.access_token) ~= 'string' then
    local detail = decoded and (decoded.error_description or decoded.error) or res.body
    error(('OAuth token exchange failed (%d): %s'):format(res.status, tostring(detail)), 0)
  end
  return to_credential(cfg, decoded, prev)
end

--- Refresh an OAuth credential using its `refresh` token.
--- @async
--- @param cfg table | fun(): table
--- @param cred otto.auth.Credential
--- @return otto.auth.Credential
function M.refresh(cfg, cred)
  return M.exchange(resolve_cfg(cfg), { grant_type = 'refresh_token', refresh_token = cred.refresh }, cred)
end

--- Build an `otto.auth.OAuth` flow using S256 PKCE + browser paste.
--- @param cfg table | fun(): table
--- @return otto.auth.OAuth
function M.pkce_flow(cfg)
  return {
    start = function()
      local resolved_cfg = resolve_cfg(cfg)
      local pkce = M.pkce()
      local query = vim.tbl_extend('force', {
        client_id = resolved_cfg.client_id,
        response_type = 'code',
        redirect_uri = resolved_cfg.redirect_uri,
        scope = resolved_cfg.scope,
        code_challenge = pkce.challenge,
        code_challenge_method = 'S256',
        state = pkce.state,
      }, resolved_cfg.auth_params or {})
      return {
        kind = 'paste',
        url = resolved_cfg.authorize_url .. '?' .. vim.uri.encode_query(query),
        prompt = resolved_cfg.prompt or 'Paste authorization code from browser: ',
        finish = function(input)
          local trimmed = vim.trim(input or '')
          if trimmed == '' then error('cancelled', 0) end
          local code_params = resolved_cfg.parse_input and resolved_cfg.parse_input(trimmed, pkce) or { code = trimmed }
          local params = vim.tbl_extend('force', {
            grant_type = 'authorization_code',
            redirect_uri = resolved_cfg.redirect_uri,
            code_verifier = pkce.verifier,
          }, code_params)
          return M.exchange(resolved_cfg, params)
        end,
      }
    end,
    refresh = function(_, cred) return M.refresh(cfg, cred) end,
  }
end

return M
