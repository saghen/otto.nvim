--- Built-in Claude provider (Anthropic Messages API + PKCE paste OAuth / ANTHROPIC_API_KEY).

local anthropic = require('otto.providers.anthropic')
local oauth = require('otto.auth.oauth')

local MODELS = {
  {
    id = 'claude-opus-4-6',
    context_window = 1000000,
    max_output = 64000,
    efforts = { 'low', 'medium', 'high', 'max' },
    pricing = { input = 15, output = 75, cache_read = 1.5, cache_write = 18.75 },
  },
  {
    id = 'claude-sonnet-4-6',
    context_window = 1000000,
    max_output = 64000,
    efforts = { 'low', 'medium', 'high', 'max' },
    pricing = { input = 3, output = 15, cache_read = 0.3, cache_write = 3.75 },
  },
  {
    id = 'claude-haiku-4-5',
    context_window = 200000,
    max_output = 64000,
    efforts = { 'low', 'medium', 'high' },
    pricing = { input = 0.8, output = 4, cache_read = 0.08, cache_write = 1.0 },
  },
}

return anthropic.new({
  id = 'claude',
  name = 'Anthropic / Claude',
  env = { 'ANTHROPIC_API_KEY' },
  models = MODELS,
  oauth = oauth.pkce_flow({
    authorize_url = 'https://claude.ai/oauth/authorize',
    token_url = 'https://console.anthropic.com/v1/oauth/token',
    redirect_uri = 'https://console.anthropic.com/oauth/code/callback',
    client_id = '9d1c250a-e61b-44d9-88ed-5944d1962f5e',
    scope = 'org:create_api_key user:profile user:inference',
    encoding = 'json',
    auth_params = { code = 'true' },
    prompt = 'Paste code#state from browser: ',
    parse_input = function(trimmed, pkce)
      local code, state = trimmed:match('^([^#]+)#?(.*)$')
      if state ~= '' and state ~= pkce.state then error('OAuth state mismatch', 0) end
      return { code = code, state = state ~= '' and state or pkce.state }
    end,
  }),
})
