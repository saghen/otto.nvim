--- Built-in Codex provider (OpenAI Responses API + device OAuth / OPENAI_API_KEY).

local http = require('otto.http')
local oauth = require('otto.auth.oauth')
local openai_responses = require('otto.providers.openai_responses')

local ISSUER = 'https://auth.openai.com'
local CLIENT_ID = 'app_EMoamEEZ73f0CkXaXp7hrann'

local OAUTH_CONFIG = {
  token_url = ISSUER .. '/oauth/token',
  client_id = CLIENT_ID,
  parse_meta = function(tokens)
    local claims = oauth.jwt_payload(tokens.id_token) or oauth.jwt_payload(tokens.access_token) or {}
    local auth_claim = type(claims['https://api.openai.com/auth']) == 'table' and claims['https://api.openai.com/auth']
      or {}
    return { account_id = auth_claim.chatgpt_account_id, email = claims.email }
  end,
}

local MODELS = {
  {
    id = 'gpt-5.4',
    context_window = 400000,
    max_output = 128000,
    efforts = { 'low', 'medium', 'high', 'xhigh' },
    pricing = { input = 2.5, output = 15, cache_read = 0.25 },
  },
  {
    id = 'gpt-5.4-mini',
    context_window = 400000,
    max_output = 128000,
    efforts = { 'low', 'medium', 'high' },
    pricing = { input = 0.4, output = 1.6, cache_read = 0.04 },
  },
}

return openai_responses.new({
  id = 'codex',
  name = 'OpenAI / Codex',
  base_url = function(cred)
    if cred and cred.type == 'oauth' then return 'https://chatgpt.com/backend-api/codex' end
    return 'https://api.openai.com/v1'
  end,
  headers = function(cred)
    if cred and cred.type == 'oauth' and cred.meta and cred.meta.account_id then
      return { ['ChatGPT-Account-Id'] = tostring(cred.meta.account_id) }
    end
  end,
  env = { 'OPENAI_API_KEY' },
  models = MODELS,
  oauth = {
    start = function()
      local start_res, device_auth =
        http.post(ISSUER .. '/api/accounts/deviceauth/usercode', { client_id = CLIENT_ID }, 'json')
      if start_res.status ~= 200 or not device_auth or not device_auth.device_auth_id then
        error(('codex device start failed (%d): %s'):format(start_res.status, start_res.body), 0)
      end
      return {
        kind = 'poll',
        url = ISSUER .. '/codex/device',
        code = device_auth.user_code,
        finish = function()
          local poll_result = oauth.poll({
            interval_ms = (tonumber(device_auth.interval) or 5) * 1000,
            step = function()
              local poll_res, poll_body = http.post(
                ISSUER .. '/api/accounts/deviceauth/token',
                { device_auth_id = device_auth.device_auth_id, user_code = device_auth.user_code },
                'json'
              )
              if poll_res.status == 200 and poll_body and poll_body.authorization_code then return poll_body end
              if poll_res.status == 403 or poll_res.status == 404 then return nil, 'pending' end
              error(('codex device poll failed (%d): %s'):format(poll_res.status, poll_res.body), 0)
            end,
          })
          return oauth.exchange(OAUTH_CONFIG, {
            grant_type = 'authorization_code',
            code = poll_result.authorization_code,
            redirect_uri = ISSUER .. '/deviceauth/callback',
            code_verifier = poll_result.code_verifier,
          })
        end,
      }
    end,
    refresh = function(_, cred) return oauth.refresh(OAUTH_CONFIG, cred) end,
  },
})
