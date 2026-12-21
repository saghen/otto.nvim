--- Built-in Antigravity / Google provider (Gemini protocol + PKCE paste OAuth / GEMINI_API_KEY).

local google = require('otto.providers.google')
local oauth = require('otto.auth.oauth')

local MODELS = {
  {
    id = 'gemini-2.5-pro',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'low', 'medium', 'high' },
    pricing = { input = 1.25, output = 10, cache_read = 0.3125 },
  },
  {
    id = 'gemini-2.5-flash',
    context_window = 1048576,
    max_output = 65536,
    efforts = { 'low', 'medium', 'high' },
    pricing = { input = 0.15, output = 0.6, cache_read = 0.0375 },
  },
}

return google.new({
  id = 'antigravity',
  name = 'Google / Antigravity',
  env = { 'GEMINI_API_KEY' },
  models = MODELS,
  oauth = oauth.pkce_flow(
    function()
      return {
        authorize_url = 'https://accounts.google.com/o/oauth2/v2/auth',
        token_url = 'https://oauth2.googleapis.com/token',
        redirect_uri = 'https://codeassist.google.com/authcode',
        client_id = vim.env.OTTO_GOOGLE_CLIENT_ID or '',
        client_secret = vim.env.OTTO_GOOGLE_CLIENT_SECRET,
        scope = 'https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.email',
        auth_params = { access_type = 'offline', prompt = 'consent' },
      }
    end
  ),
})
