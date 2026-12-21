--- Reusable OAuth helpers (PKCE, JWT decode, loopback callback server, polling, token exchange).

local async = vim.async
local http = require('otto.http')
local util = require('otto.util')

local M = {}

local MONTHS = {
  Jan = 1,
  Feb = 2,
  Mar = 3,
  Apr = 4,
  May = 5,
  Jun = 6,
  Jul = 7,
  Aug = 8,
  Sep = 9,
  Oct = 10,
  Nov = 11,
  Dec = 12,
}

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

local function percent_decode(str)
  return (str:gsub('+', ' '):gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end))
end

local function escape_html(str)
  return (tostring(str):gsub('[&<>"]', { ['&'] = '&amp;', ['<'] = '&lt;', ['>'] = '&gt;', ['"'] = '&quot;' }))
end

M.base64url_encode = base64url_encode
M.base64url_decode = base64url_decode

--- Compute base64url-encoded SHA-256 digest of `str`.
--- @param str string
--- @return string
function M.sha256_base64url(str) return base64url_encode(hex_to_bytes(vim.fn.sha256(str))) end

--- Generate a base64url-encoded cryptographically random token.
--- @param byte_len? integer
--- @return string
function M.random_token(byte_len) return base64url_encode(assert(vim.uv.random(byte_len or 32))) end

--- Parse an RFC 7231 HTTP `Date` header (e.g. `"Wed, 25 Nov 2026 12:00:00 GMT"`) to Unix seconds.
--- @param header? string
--- @return integer?
function M.parse_http_date(header)
  if type(header) ~= 'string' then return nil end
  local day, mon_str, year, hour, min, sec =
    header:match('^%a+,%s+(%d%d)%s+(%a%a%a)%s+(%d%d%d%d)%s+(%d%d):(%d%d):(%d%d)%s+GMT$')
  local month = MONTHS[mon_str]
  if not month then return nil end
  local y, m, d = tonumber(year), month, tonumber(day)
  if m <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + tonumber(hour) * 3600 + tonumber(min) * 60 + tonumber(sec)
end

--- Parse query parameters from a URL or query string (`?a=1&b=2`).
--- @param raw string
--- @return table<string, string>
function M.parse_query(raw)
  local params = {}
  local query = raw:match('%?([^#]*)') or raw
  for pair in query:gmatch('[^&]+') do
    local k, v = pair:match('^([^=]+)=?(.*)$')
    if k then params[percent_decode(k)] = percent_decode(v or '') end
  end
  return params
end

local function send_http_response(client, status_line, title, body_text)
  local html = ('<!doctype html><html><body style="font-family:sans-serif;padding:2rem"><h2>%s</h2><p>%s</p></body></html>'):format(
    escape_html(title),
    escape_html(body_text)
  )
  local resp = table.concat({
    'HTTP/1.1 ' .. status_line,
    'Content-Type: text/html; charset=utf-8',
    'Content-Length: ' .. #html,
    'Connection: close',
    '',
    html,
  }, '\r\n')
  client:write(resp, function()
    if not client:is_closing() then client:close() end
  end)
end

--- Start a loopback OAuth callback server (`127.0.0.1:0` by default).
--- @param opts { host?: string, port?: integer, path?: string, state?: string, provider_name?: string, timeout_ms?: integer, complete?: async fun(code: string): any }
--- @return { redirect_uri: string, port: integer, wait: async fun(): any, close: fun() }
function M.callback_server(opts)
  opts = opts or {}
  local host = opts.host or '127.0.0.1'
  local path = opts.path or '/oauth2callback'
  local provider_name = opts.provider_name or 'OAuth'
  local server = assert(vim.uv.new_tcp())
  assert(server:bind(host, opts.port or 0))
  local sockname = assert(server:getsockname())
  local redirect_uri = ('http://%s:%d%s'):format(host, sockname.port, path)

  local settled, completing, resolved_ok, resolved_val = false, false, false, nil
  local waiter --- @type fun(ok: boolean, val: any)?
  local timer --- @type uv.uv_timer_t?

  local function close_handles()
    if timer then
      pcall(timer.stop, timer)
      if not timer:is_closing() then pcall(timer.close, timer) end
      timer = nil
    end
    if not server:is_closing() then pcall(server.close, server) end
  end

  local function settle(ok, val)
    if settled then return end
    settled, resolved_ok, resolved_val = true, ok, val
    close_handles()
    local cb = waiter
    waiter = nil
    if cb then vim.schedule(function() cb(ok, val) end) end
  end

  if opts.timeout_ms and opts.timeout_ms > 0 then
    timer = assert(vim.uv.new_timer())
    timer:start(opts.timeout_ms, 0, function() settle(false, 'OAuth callback timed out') end)
  end

  assert(server:listen(16, function(listen_err)
    if listen_err then return end
    local client = assert(vim.uv.new_tcp())
    server:accept(client)
    local buf = ''
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        if not client:is_closing() then client:close() end
        return
      end
      buf = buf .. chunk
      local line_end = buf:find('\r\n', 1, true)
      if not line_end then return end
      client:read_stop()
      local req_line = buf:sub(1, line_end - 1)
      local method, target = req_line:match('^(%S+)%s+(%S+)')
      if method ~= 'GET' or not target then
        return send_http_response(client, '400 Bad Request', 'Invalid request', 'Expected GET callback.')
      end
      local req_path = target:match('^([^?]*)')
      if req_path ~= path then
        return send_http_response(client, '404 Not Found', 'Not found', 'Unexpected callback path.')
      end
      local params = M.parse_query(target)
      if opts.state and params.state ~= opts.state then
        send_http_response(client, '400 Bad Request', 'Sign-in failed', 'State mismatch.')
        return settle(false, 'OAuth state mismatch')
      end
      if params.error then
        local msg = params.error == 'access_denied' and 'Sign-in was canceled'
          or (provider_name .. ' sign-in failed: ' .. params.error)
        send_http_response(client, '400 Bad Request', 'Sign-in failed', msg)
        return settle(false, msg)
      end
      if not params.code or params.code == '' then
        send_http_response(client, '400 Bad Request', 'Sign-in failed', 'Missing authorization code.')
        return settle(false, 'Missing authorization code')
      end
      if not opts.complete then
        send_http_response(client, '200 OK', 'Signed in', 'You can close this browser tab.')
        return settle(true, params.code)
      end
      if completing or settled then
        return send_http_response(client, '409 Conflict', 'Already signing in', 'Sign-in is already in progress.')
      end
      completing = true
      vim.schedule(function()
        local task = async.run(function() return opts.complete(params.code) end):detach()
        task:on_complete(function(err, val)
          if err ~= nil then
            send_http_response(client, '500 Internal Server Error', 'Sign-in failed', tostring(err))
            settle(false, err)
          else
            send_http_response(client, '200 OK', 'Signed in', 'You can close this browser tab.')
            settle(true, val)
          end
        end)
      end)
    end)
  end))

  return {
    redirect_uri = redirect_uri,
    port = sockname.port,
    wait = function()
      if settled then
        if not resolved_ok then error(resolved_val, 0) end
        return resolved_val
      end
      local ok, val = async.await(function(done)
        if settled then
          done(resolved_ok, resolved_val)
          return
        end
        waiter = done
        return {
          is_closing = function() return settled end,
          close = function(_, cb)
            settled = true
            waiter = nil
            close_handles()
            if cb then cb() end
          end,
        }
      end)
      if not ok then error(val, 0) end
      return val
    end,
    close = function()
      settled = true
      waiter = nil
      close_handles()
    end,
  }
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
