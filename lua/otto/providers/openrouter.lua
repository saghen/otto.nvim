--- Built-in OpenRouter provider (OpenAI Chat Completions + dynamic model catalog).

local http = require('otto.http')
local openai_chat = require('otto.providers.openai_chat')
local providers = require('otto.providers')
local util = require('otto.util')

local DEFAULT_BASE_URL = 'https://openrouter.ai/api/v1'
local CHAT_ENDPOINT = '/api/v1/chat/completions'

--- @param raw table
--- @return boolean
local function supports_chat(raw)
  if vim.endswith(raw.id, ':batch') then return false end
  if type(raw.endpoints) == 'table' and #raw.endpoints > 0 then
    return vim.tbl_contains(raw.endpoints, CHAT_ENDPOINT)
  end
  return true
end

--- @param raw table
--- @return otto.Model
local function map_model(raw)
  local raw_pricing = type(raw.pricing) == 'table' and raw.pricing or nil
  local pricing
  if raw_pricing and tonumber(raw_pricing.prompt) and tonumber(raw_pricing.completion) then
    pricing = {
      input = tonumber(raw_pricing.prompt) * 1e6,
      output = tonumber(raw_pricing.completion) * 1e6,
      cache_read = tonumber(raw_pricing.input_cache_read) and tonumber(raw_pricing.input_cache_read) * 1e6 or nil,
      cache_write = tonumber(raw_pricing.input_cache_write) and tonumber(raw_pricing.input_cache_write) * 1e6 or nil,
    }
  end
  local top_provider = type(raw.top_provider) == 'table' and raw.top_provider or {}
  local supported = type(raw.supported_parameters) == 'table' and raw.supported_parameters or {}
  return {
    id = raw.id,
    context_window = tonumber(raw.context_length) or 128000,
    max_output = tonumber(top_provider.max_completion_tokens) or 16384,
    efforts = vim.tbl_contains(supported, 'reasoning') and { 'low', 'medium', 'high' } or nil,
    pricing = pricing,
  }
end

return openai_chat.new({
  id = 'openrouter',
  name = 'OpenRouter',
  base_url = DEFAULT_BASE_URL,
  env = { 'OPENROUTER_API_KEY' },
  headers = {
    ['HTTP-Referer'] = 'https://github.com/saghen/otto.nvim',
    ['X-Title'] = 'otto.nvim',
  },
  models = function(self, cred)
    local base_url = providers.resolve_base_url(self, cred, nil, DEFAULT_BASE_URL)
    local headers = providers.auth_headers(cred, { Accept = 'application/json' })
    local res = http.request({
      method = 'GET',
      url = base_url .. '/models?endpoints=' .. CHAT_ENDPOINT,
      headers = headers,
    })
    if res.status ~= 200 then error(('openrouter models failed (%d)'):format(res.status), 0) end
    local body = util.json_decode(res.body)
    if not body or type(body.data) ~= 'table' then return {} end
    local models = {}
    for _, item in ipairs(body.data) do
      if type(item) == 'table' and type(item.id) == 'string' and supports_chat(item) then
        models[#models + 1] = map_model(item)
      end
    end
    return models
  end,
})
