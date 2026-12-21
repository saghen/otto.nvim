--- Built-in Antigravity / Google AI Ultra provider (Interactions API + DPoP OAuth / GEMINI_API_KEY fallback).

local config = require('otto.config')
local dpop = require('otto.auth.dpop')
local google = require('otto.providers.google')
local google_interactions = require('otto.providers.google_interactions')
local http = require('otto.http')
local oauth = require('otto.auth.oauth')
local util = require('otto.util')

local AUTHORIZE_URL = 'https://accounts.google.com/o/oauth2/v2/auth'
local TOKEN_URL = 'https://oauth2.googleapis.com/token'
local QUOTA_SCOPE = 'https://www.googleapis.com/auth/generative-language.peruserquota'
local SCOPES = 'openid email profile ' .. QUOTA_SCOPE
local CALLBACK_PATH = '/oauth2callback'
local CALLBACK_TIMEOUT_MS = 10 * 60 * 1000
local SIGN_IN_AGAIN = 'Your Google AI Ultra plan sign-in is no longer valid. Run /login to sign in again.'
local UNPAID_NOTICE =
  "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms (https://ai.google.dev/gemini-api/terms#unpaid-services): Google may log and review prompts and responses."

local MODELS = {
  {
    id = 'gemini-4-carbon',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'low', 'medium', 'high' },
    pricing = { input = 4, output = 20, cache_read = 0.2 },
  },
  {
    id = 'gemini-4-neon',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'low', 'medium', 'high', 'xhigh' },
    pricing = { input = 3, output = 15, cache_read = 0.15 },
  },
  {
    id = 'gemini-helium',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'minimal', 'low', 'medium', 'high', 'xhigh' },
    pricing = { input = 1.5, output = 7.5, cache_read = 0.075 },
  },
  {
    id = 'gemini-4-hydrogen',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'low', 'medium', 'high', 'xhigh' },
    pricing = { input = 1.5, output = 7.5, cache_read = 0.075 },
  },
  {
    id = 'gemini-3.5-flash-lite',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'minimal', 'low', 'medium', 'high' },
    pricing = { input = 0.3, output = 2.5, cache_read = 0.03 },
  },
}

local function resolve_client()
  local cfg = config.providers and config.providers.antigravity or nil
  local client_id = (cfg and cfg.client_id) or vim.env.OTTO_GOOGLE_CLIENT_ID
  local client_secret = (cfg and cfg.client_secret) or vim.env.OTTO_GOOGLE_CLIENT_SECRET
  vim.print(client_id, client_secret)
  if type(client_id) ~= 'string' or client_id == '' or type(client_secret) ~= 'string' or client_secret == '' then
    error('Google OAuth client not configured: set OTTO_GOOGLE_CLIENT_ID and OTTO_GOOGLE_CLIENT_SECRET', 0)
  end
  return { client_id = client_id, client_secret = client_secret }
end

local function describe_token_error(prefix, status, body)
  local parts = { prefix .. ':', tostring(status) }
  if type(body) == 'table' then
    if type(body.error) == 'string' and body.error ~= '' then parts[#parts + 1] = body.error end
    if type(body.error_description) == 'string' and body.error_description ~= '' then
      parts[#parts + 1] = body.error_description
    end
  end
  return table.concat(parts, ' ')
end

local function has_scope(scope_str, required)
  if type(scope_str) ~= 'string' then return false end
  for s in scope_str:gmatch('%S+') do
    if s == required then return true end
  end
  return false
end

local function check_id_token(id_token, expected_nonce, client_id)
  if type(id_token) ~= 'string' or id_token == '' then error('Google sign-in returned no ID token', 0) end
  local claims = oauth.jwt_payload(id_token)
  if type(claims) ~= 'table' then error('Google sign-in returned an invalid ID token', 0) end
  local issuer_ok = claims.iss == 'https://accounts.google.com' or claims.iss == 'accounts.google.com'
  local not_expired = (tonumber(claims.exp) or 0) * 1000 > util.epoch_ms() - 60000
  if not issuer_ok or claims.aud ~= client_id or claims.nonce ~= expected_nonce or not not_expired then
    error('Google sign-in returned an ID token that failed validation', 0)
  end
end

local function access_expiry(body) return util.epoch_ms() + (tonumber(body.expires_in) or 3599) * 1000 end

local function post_token(client, params, dpop_proof)
  local req_params = vim.tbl_extend('force', {}, params, {
    client_id = client.client_id,
    client_secret = client.client_secret,
  })
  local res, decoded = http.post(TOKEN_URL, req_params, 'form', {
    Accept = 'application/json',
    DPoP = dpop_proof,
  })
  local body = type(decoded) == 'table' and decoded
    or { error = 'HTTP ' .. tostring(res.status), error_description = res.body }
  return {
    status = res.status,
    body = body,
    nonce = res.headers and res.headers['dpop-nonce'] or nil,
    server_time = res.headers and oauth.parse_http_date(res.headers['date']) or nil,
  }
end

local function finish_sign_in(client, code, session)
  local jti = oauth.sha256_base64url(code)
  local proof = dpop.create_proof(session.dpop_key, { htu = TOKEN_URL, jti = jti })
  local res = post_token(client, {
    grant_type = 'authorization_code',
    code = code,
    code_verifier = session.verifier,
    redirect_uri = session.redirect_uri,
  }, proof)
  local body = res.body
  if res.status ~= 200 or type(body.access_token) ~= 'string' or type(body.refresh_token) ~= 'string' then
    error(describe_token_error('Google sign-in failed', res.status, body), 0)
  end
  if not has_scope(body.scope, QUOTA_SCOPE) then
    error('Google did not grant access to the Google AI Ultra plan. Try signing in again.', 0)
  end
  check_id_token(body.id_token, session.nonce, client.client_id)
  return {
    type = 'oauth',
    token = body.access_token,
    refresh = body.refresh_token,
    expires = access_expiry(body),
    meta = { dpop_key = session.dpop_key },
  }
end

local function refresh_token(cred)
  local client = resolve_client()
  local dpop_key = dpop.validate_key(cred.meta and cred.meta.dpop_key)
  if not dpop_key then error(SIGN_IN_AGAIN, 0) end

  local proof_claims = {
    nonce = type(cred.meta and cred.meta.dpop_nonce) == 'string' and cred.meta.dpop_nonce or nil,
    iat = nil,
  }

  local function attempt()
    local proof = dpop.create_proof(dpop_key, {
      htu = TOKEN_URL,
      jti = oauth.random_token(24),
      nonce = proof_claims.nonce,
      iat = proof_claims.iat,
    })
    return post_token(client, { grant_type = 'refresh_token', refresh_token = cred.refresh }, proof)
  end

  local res = attempt()
  for _ = 1, 2 do
    if res.body.error == 'use_dpop_nonce' and res.nonce and proof_claims.nonce ~= res.nonce then
      proof_claims.nonce = res.nonce
    elseif res.body.error == 'invalid_dpop_proof' and proof_claims.iat == nil and res.server_time then
      proof_claims.iat = res.server_time
    else
      break
    end
    res = attempt()
  end

  local body = res.body
  if res.status ~= 200 or type(body.access_token) ~= 'string' then
    if body.error == 'invalid_grant' or body.error == 'unauthorized_client' then error(SIGN_IN_AGAIN, 0) end
    error(describe_token_error('Google token refresh failed', res.status, body), 0)
  end

  local next_meta = vim.deepcopy(cred.meta or {})
  next_meta.dpop_key = dpop_key
  next_meta.dpop_nonce = res.nonce or proof_claims.nonce
  return {
    type = 'oauth',
    token = body.access_token,
    refresh = type(body.refresh_token) == 'string' and body.refresh_token or cred.refresh,
    expires = access_expiry(body),
    meta = next_meta,
  }
end

local function build_auth_url(client, redirect_uri, challenge, state, nonce)
  return AUTHORIZE_URL
    .. '?'
    .. vim.uri.encode_query({
      client_id = client.client_id,
      redirect_uri = redirect_uri,
      response_type = 'code',
      scope = SCOPES,
      code_challenge = challenge,
      code_challenge_method = 'S256',
      state = state,
      nonce = nonce,
    })
end

local function is_remote_session()
  return (vim.env.SSH_CONNECTION and vim.env.SSH_CONNECTION ~= '') or (vim.env.SSH_TTY and vim.env.SSH_TTY ~= '')
end

local antigravity_oauth = {
  start = function(_, opts)
    local client = resolve_client()
    local pkce = oauth.pkce()
    local state = oauth.random_token(32)
    local nonce = oauth.random_token(32)
    local dpop_key = dpop.create_key()
    local use_paste = (opts and opts.manual) or is_remote_session()

    local cb = nil
    if not use_paste then
      local ok, server = pcall(oauth.callback_server, {
        host = '127.0.0.1',
        port = 0,
        path = CALLBACK_PATH,
        state = state,
        provider_name = 'Google AI Ultra plan',
        timeout_ms = CALLBACK_TIMEOUT_MS,
        complete = function(code)
          return finish_sign_in(client, code, {
            verifier = pkce.verifier,
            nonce = nonce,
            dpop_key = dpop_key,
            redirect_uri = cb.redirect_uri,
          })
        end,
      })
      if ok then
        cb = server
      else
        use_paste = true
      end
    end

    if cb then
      return {
        kind = 'poll',
        url = build_auth_url(client, cb.redirect_uri, pkce.challenge, state, nonce),
        notice = UNPAID_NOTICE,
        finish = function() return util.finally(cb.wait, cb.close) end,
      }
    end

    local redirect_uri = 'http://127.0.0.1:9000' .. CALLBACK_PATH
    return {
      kind = 'paste',
      url = build_auth_url(client, redirect_uri, pkce.challenge, state, nonce),
      prompt = 'Paste final redirect URL from browser: ',
      notice = UNPAID_NOTICE,
      finish = function(input)
        local trimmed = vim.trim(input or '')
        if trimmed == '' then error('cancelled', 0) end
        local params = oauth.parse_query(trimmed)
        if params.state ~= state then error('Sign-in state mismatch', 0) end
        if params.error == 'access_denied' then error('Sign-in was canceled', 0) end
        if params.error then error('Google sign-in failed: ' .. params.error, 0) end
        if not params.code or params.code == '' then error('Missing authorization code', 0) end
        return finish_sign_in(client, params.code, {
          verifier = pkce.verifier,
          nonce = nonce,
          dpop_key = dpop_key,
          redirect_uri = redirect_uri,
        })
      end,
    }
  end,
  refresh = function(_, cred) return refresh_token(cred) end,
}

local interactions_provider = google_interactions.new({ id = 'antigravity', models = MODELS })
local gemini_provider = google.new({ id = 'antigravity', models = MODELS })

return {
  id = 'antigravity',
  name = 'Google / Antigravity',
  env = { 'GEMINI_API_KEY' },
  models = MODELS,
  oauth = antigravity_oauth,
  call = function(self, req, model, cred, stream)
    local target = (cred and cred.type == 'oauth') and interactions_provider or gemini_provider
    local delegate = vim.tbl_extend('force', {}, target, {
      base_url = self.base_url,
      headers = self.headers,
      path = self.path,
    })
    return delegate:call(req, model, cred, stream)
  end,
}
