--- Built-in provider registration and shared protocol helpers.

local http = require('otto.http')
local llm = require('otto.llm')
local util = require('otto.util')

local M = {}

local OVERFLOW_PATTERNS = {
  'context length',
  'context_length_exceeded',
  'maximum context',
  'prompt is too long',
  'too many tokens',
  'exceeds the maximum',
  'input token count',
  'context window',
  'request too large',
}

local ERROR_CODE_KINDS = {
  overloaded_error = 'overloaded',
  rate_limit_error = 'rate_limit',
  authentication_error = 'auth',
  permission_error = 'auth',
}

--- Ensure an empty Lua table encodes as JSON `{}` instead of `[]`.
--- @param tbl? table
--- @return table
function M.json_object(tbl)
  if type(tbl) ~= 'table' or next(tbl) == nil then return vim.empty_dict() end
  return tbl
end

--- Return non-empty system prompt segments (or `nil` if none).
--- @param req otto.llm.Request
--- @return string[]?
function M.system_segments(req)
  if not req.system or #req.system == 0 then return nil end
  local out = {}
  for _, seg in ipairs(req.system) do
    if seg ~= '' then out[#out + 1] = seg end
  end
  return #out > 0 and out or nil
end

--- Join non-empty system prompt segments with `\n\n` (or `nil` if none).
--- @param req otto.llm.Request
--- @return string?
function M.join_system(req)
  local segs = M.system_segments(req)
  return segs and table.concat(segs, '\n\n') or nil
end

--- Resolve `provider.base_url` dynamically per call.
--- @param provider otto.Provider
--- @param cred? otto.auth.Credential
--- @param model? otto.Model
--- @param fallback string
--- @return string
function M.resolve_base_url(provider, cred, model, fallback)
  local url = provider.base_url
  if type(url) == 'function' then url = url(cred, model) end
  return (type(url) == 'string' and url ~= '' and url or fallback):gsub('/+$', '')
end

--- Apply `cred` onto a copy of `base_headers` (`auth`: `nil` = Bearer, `string` = API-key header, `function` = custom).
--- @param cred? otto.auth.Credential
--- @param base_headers? table<string, string>
--- @param auth? string | fun(headers: table<string, string>, cred: otto.auth.Credential)
--- @return table<string, string>
function M.auth_headers(cred, base_headers, auth)
  local headers = base_headers and vim.tbl_extend('force', {}, base_headers) or {}
  if not cred then return headers end
  if cred.type == 'headers' and cred.headers then
    for k, v in pairs(cred.headers) do
      headers[k] = v
    end
  elseif type(auth) == 'function' then
    auth(headers, cred)
  elseif type(auth) == 'string' and cred.type == 'api_key' and cred.token then
    headers[auth] = cred.token
  elseif cred.token then
    headers['Authorization'] = 'Bearer ' .. cred.token
  end
  return headers
end

--- Emit normalized usage when a provider reports total input tokens including cached tokens.
--- @param stream otto.llm.Stream
--- @param total_input any
--- @param output any
--- @param cached any
--- @param cost? any
function M.emit_usage_from_total(stream, total_input, output, cached, cost)
  local cache_read = tonumber(cached)
  local raw_input = tonumber(total_input) or 0
  stream:usage({
    input = cache_read and math.max(0, raw_input - cache_read) or raw_input,
    output = tonumber(output) or 0,
    cache_read = cache_read,
    cost = cost,
  })
end

local function parse_retry_after(headers)
  if not headers then return nil end
  local ms = tonumber(headers['retry-after-ms'])
  if ms then return math.max(0, math.floor(ms)) end
  local sec = tonumber(headers['retry-after'])
  return sec and math.max(0, math.floor(sec * 1000)) or nil
end

local function extract_error_fields(payload, fallback)
  if type(payload) == 'table' and type(payload[1]) == 'table' then payload = payload[1] end
  local err = type(payload.error) == 'table' and payload.error or payload
  local msg = type(err.message) == 'string' and err.message
    or type(payload.message) == 'string' and payload.message
    or fallback
  local code = (type(err.type) == 'string' and err.type ~= 'error') and err.type
    or type(err.code) == 'string' and err.code
    or type(err.status) == 'string' and err.status
  local status = tonumber(err.status) or tonumber(err.code) or tonumber(payload.status)
  return msg, code, status
end

local function is_context_overflow(msg, code)
  local text = ((code or '') .. ' ' .. msg):lower()
  for _, pat in ipairs(OVERFLOW_PATTERNS) do
    if text:find(pat, 1, true) then return true end
  end
  return false
end

local function classify_error(status, msg, code)
  if status == 401 or status == 403 then
    return 'auth'
  elseif status == 402 then
    return 'quota'
  elseif status == 413 or is_context_overflow(msg, code) then
    return 'context_overflow'
  elseif status == 429 then
    local text = ((code or '') .. ' ' .. msg):lower()
    return (text:find('insufficient_quota', 1, true) or text:find('billing', 1, true) or text:find('credit', 1, true))
        and 'quota'
      or 'rate_limit'
  elseif status == 529 or status == 503 or status == 502 or status == 504 or status == 500 then
    return 'overloaded'
  end
  return ERROR_CODE_KINDS[code] or 'invalid_request'
end

--- Convert an error HTTP response into a structured `otto.llm.Error`.
--- @param res otto.http.Response
--- @return otto.llm.Error
function M.http_error(res)
  local status = res.status or 0
  local msg, code = '', nil
  if type(res.body) == 'string' and vim.trim(res.body) ~= '' then
    local decoded = util.json_decode(res.body)
    if decoded then
      msg, code = extract_error_fields(decoded, res.body)
    else
      msg = vim.trim(res.body)
    end
  end
  if msg == '' then msg = ('HTTP %d'):format(status) end
  return util.error(classify_error(status, msg, code), msg, {
    status = status,
    retry_after_ms = parse_retry_after(res.headers),
  })
end

--- Convert a decoded in-band SSE error payload into a structured `otto.llm.Error`.
--- @param payload table
--- @param raw? string
--- @return otto.llm.Error
function M.sse_error(payload, raw)
  local msg, code, status = extract_error_fields(payload, raw or '')
  return util.error(classify_error(status or 400, msg, code), tostring(msg))
end

--- Stream a JSON SSE request, auto-raising on in-band SSE error frames.
--- @async
--- @param url string
--- @param headers table<string, string>
--- @param body table
--- @param on_sse fun(sse_event?: string, payload: table, raw: string)
function M.stream_sse(url, headers, body, on_sse)
  local res = http.stream({
    method = 'POST',
    url = url,
    headers = headers,
    body = util.json_encode_canonical(body),
  }, function(sse_event, data)
    if data == '' or data == '[DONE]' then return end
    local payload = util.json_decode(data)
    if not payload then return end
    if sse_event == 'error' or payload.type == 'error' or type(payload.error) == 'table' then
      error(M.sse_error(payload, data), 0)
    end
    on_sse(sse_event, payload, data)
  end)
  if res.status >= 400 then error(M.http_error(res), 0) end
end

local function merge_headers(dst, src, cred, model)
  if type(src) == 'function' then src = src(cred, model) end
  if type(src) == 'table' then
    for k, v in pairs(src) do
      dst[k] = v
    end
  end
end

--- Build a reusable protocol factory `{ new = fun(opts): otto.Provider }`.
--- @param spec { base_url: string, path: string | fun(model: otto.Model): string, headers?: table | fun(cred?: otto.auth.Credential, model: otto.Model): table?, auth?: string | fun(headers: table<string, string>, cred: otto.auth.Credential), build_body: fun(req: otto.llm.Request, model: otto.Model): table, on_sse: fun(stream: otto.llm.Stream, sse_event?: string, payload: table, raw: string, state: table): ('max_tokens' | 'refusal')? }
--- @return { new: fun(opts: table): otto.Provider }
function M.protocol(spec)
  return {
    new = function(opts)
      local opt_headers, opt_path = opts.headers, opts.path
      local provider = {}
      for k, v in pairs(opts) do
        if k ~= 'headers' and k ~= 'path' then provider[k] = v end
      end
      function provider:call(req, model, cred, stream)
        local path = self.path or opt_path or spec.path
        if type(path) == 'function' then path = path(model) end
        local url = M.resolve_base_url(self, cred, model, spec.base_url) .. path
        local base_headers = { ['Content-Type'] = 'application/json', ['Accept'] = 'text/event-stream' }
        merge_headers(base_headers, spec.headers, cred, model)
        merge_headers(base_headers, opt_headers, cred, model)
        merge_headers(base_headers, self.headers, cred, model)
        local headers = M.auth_headers(cred, base_headers, spec.auth)
        if req.effort ~= nil and (not model.efforts or #model.efforts == 0) then
          req = vim.tbl_extend('force', {}, req)
          req.effort = nil
        end
        local state, err_kind = {}, nil
        M.stream_sse(url, headers, spec.build_body(req, model), function(sse_event, payload, raw)
          local stop_err = spec.on_sse(stream, sse_event, payload, raw, state)
          if stop_err then err_kind = stop_err end
        end)
        return err_kind
      end
      return provider
    end,
  }
end

function M.register_builtins()
  for _, name in ipairs({ 'claude', 'codex', 'openrouter', 'antigravity' }) do
    llm.register(require('otto.providers.' .. name))
  end
end

return M
