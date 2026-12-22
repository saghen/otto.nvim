--- Self-contained async HTTP and SSE client over `curl` (>= 7.55).

local async = vim.async
local util = require('otto.util')

--- @class otto.http.Request
--- @field method? 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE'
--- @field url string
--- @field headers? table<string, string>
--- @field body? string

--- @class otto.http.Response
--- @field status integer
--- @field headers table<string, string>
--- @field body string

local M = {}

local function encode_headers(headers)
  if not headers or next(headers) == nil then return nil end
  local lines = {}
  for name, value in pairs(headers) do
    local name_str, value_str = tostring(name), tostring(value)
    if name_str:find('[\r\n]') or value_str:find('[\r\n]') then
      error(util.error('network', ('invalid header %q: contains newline'):format(name_str)), 0)
    end
    lines[#lines + 1] = name_str .. ': ' .. value_str
  end
  return table.concat(lines, '\n') .. '\n'
end

local function parse_header_block(raw)
  local lines = vim.split(raw, '\r?\n')
  local status_str, reason = (lines[1] or ''):match('^HTTP/%S+%s+(%d%d%d)%s*(.*)$')
  if not status_str then return nil, util.error('network', 'malformed HTTP status line: ' .. (lines[1] or '')) end
  local status = tonumber(status_str) --[[@as integer]]
  local headers = {} --- @type table<string, string>
  for i = 2, #lines do
    local name, value = lines[i]:match('^([^:]+):(.*)$')
    if name then
      local k, v = vim.trim(name):lower(), vim.trim(value)
      headers[k] = headers[k] and (headers[k] .. ', ' .. v) or v
    end
  end
  local is_intermediate = (status >= 100 and status < 200)
    or (status == 200 and reason:lower():find('connection established', 1, true) ~= nil)
    or (status >= 300 and status < 400 and headers['location'] ~= nil)
  return status, headers, is_intermediate
end

local function new_sse_framer(on_sse)
  local buf_parts, event_name, data_lines = {}, nil, {}

  local function dispatch_event()
    if #data_lines > 0 then
      local ev, data = event_name, table.concat(data_lines, '\n')
      event_name, data_lines = nil, {}
      on_sse(ev, data)
    else
      event_name = nil
    end
  end

  local function parse_line(line)
    if line:sub(-1) == '\r' then line = line:sub(1, -2) end
    if line == '' then return dispatch_event() end
    if line:sub(1, 1) == ':' then return end
    local colon = line:find(':', 1, true)
    local field = colon and line:sub(1, colon - 1) or line
    local value = colon and line:sub(colon + 1) or ''
    if value:sub(1, 1) == ' ' then value = value:sub(2) end
    if field == 'event' then
      event_name = value ~= '' and value or nil
    elseif field == 'data' then
      data_lines[#data_lines + 1] = value
    end
  end

  return function(chunk)
    local nl = chunk:find('\n', 1, true)
    if not nl then
      if #chunk > 0 then buf_parts[#buf_parts + 1] = chunk end
      return
    end
    local buf = #buf_parts > 0 and (table.concat(buf_parts) .. chunk) or chunk
    buf_parts = {}
    local pos = 1
    while true do
      nl = buf:find('\n', pos, true)
      if not nl then break end
      parse_line(buf:sub(pos, nl - 1))
      pos = nl + 1
    end
    if pos <= #buf then buf_parts[1] = buf:sub(pos) end
  end
end

--- @async
--- @param req otto.http.Request
--- @param on_sse? fun(event?: string, data: string)
--- @return otto.http.Response
local function run_curl(req, on_sse)
  local header_stdin = encode_headers(req.headers)
  local body_path = (req.body ~= nil and #req.body > 0) and util.write_temp('otto-http-XXXXXX', req.body) or nil

  local cmd = {
    'curl',
    '--disable',
    '--silent',
    '--show-error',
    '--globoff',
    '--location',
    '--include',
    '--connect-timeout',
    '15',
    '-X',
    req.method or 'GET',
  }
  vim.list_extend(
    cmd,
    on_sse and { '--no-buffer', '--speed-limit', '1', '--speed-time', '300' } or { '--max-time', '60' }
  )
  if header_stdin then vim.list_extend(cmd, { '--header', '@-' }) end
  if body_path then
    vim.list_extend(cmd, { '--data-binary', '@' .. body_path })
  elseif req.body == '' then
    vim.list_extend(cmd, { '--data-binary', '' })
  end
  cmd[#cmd + 1] = req.url

  local header_buf, headers_done = '', false
  local status, headers --- @type integer?, table<string, string>?
  local body_chunks = {}
  local feed_sse = on_sse and new_sse_framer(on_sse) or nil
  local exited, cancelled, abort_err, proc = false, false, nil, nil

  local function abort_with(err)
    abort_err = err
    if proc then proc:close() end
  end

  local function consume_body(chunk)
    if #chunk == 0 then return end
    if feed_sse and status and status < 400 then
      local ok, err = pcall(feed_sse, chunk)
      if not ok then abort_with(err) end
    else
      body_chunks[#body_chunks + 1] = chunk
    end
  end

  local function consume_stdout(chunk)
    if cancelled or abort_err ~= nil then return end
    if headers_done then return consume_body(chunk) end
    header_buf = header_buf .. chunk
    while not headers_done do
      local s, e = header_buf:find('\r?\n\r?\n')
      if not s then break end
      local block_status, block_headers, is_intermediate = parse_header_block(header_buf:sub(1, s - 1))
      header_buf = header_buf:sub(e + 1)
      if not block_status then return abort_with(block_headers) end
      status, headers = block_status, block_headers
      if not is_intermediate then
        headers_done = true
        consume_body(header_buf)
        header_buf = ''
      end
    end
  end

  local exit_res = util.finally(function()
    return async.await(function(done)
      local spawn_ok, child = pcall(vim.system, cmd, {
        stdin = header_stdin,
        stdout = function(err, data)
          if not err and data then vim.schedule(function() consume_stdout(data) end) end
        end,
      }, function(res)
        vim.schedule(function()
          exited = true
          if not cancelled then done(res) end
        end)
      end)

      if not spawn_ok then error(util.error('network', 'failed to spawn curl: ' .. tostring(child)), 0) end
      proc = child

      return {
        is_closing = function() return exited end,
        close = function(_, cb)
          cancelled = true
          proc:close(cb and vim.schedule_wrap(cb) or nil)
        end,
      }
    end)
  end, function()
    if body_path then pcall(vim.uv.fs_unlink, body_path) end
  end)
  if abort_err ~= nil then error(abort_err, 0) end

  if exit_res.code ~= 0 or (exit_res.signal and exit_res.signal ~= 0) then
    local msg = vim.trim(exit_res.stderr or '')
    if msg == '' then
      msg = (exit_res.signal and exit_res.signal ~= 0) and ('curl terminated by signal %d'):format(exit_res.signal)
        or ('curl exited with code %d'):format(exit_res.code)
    end
    error(util.error('network', msg), 0)
  end

  if not headers_done and #header_buf > 0 then
    local block_status, block_headers = parse_header_block(header_buf)
    if block_status then
      status, headers, headers_done = block_status, block_headers, true
    end
  end
  if not status or not headers then error(util.error('network', 'empty HTTP response from curl'), 0) end
  if feed_sse and status < 400 then feed_sse('\n\n') end

  return {
    status = status,
    headers = headers,
    body = (feed_sse and status < 400) and '' or table.concat(body_chunks),
  }
end

--- @async
--- @param req otto.http.Request
--- @return otto.http.Response
function M.request(req) return run_curl(req) end

--- @async
--- @param url string
--- @param data table
--- @param encoding? 'form' | 'json'
--- @param headers? table<string, string>
--- @return otto.http.Response
--- @return table?
function M.post(url, data, encoding, headers)
  encoding = encoding or 'form'
  local req_headers = headers and vim.deepcopy(headers) or {}
  local has_content_type = false
  for k in pairs(req_headers) do
    if k:lower() == 'content-type' then has_content_type = true end
  end
  local is_json = encoding == 'json'
  if not has_content_type then
    req_headers['Content-Type'] = is_json and 'application/json' or 'application/x-www-form-urlencoded'
  end
  local res = M.request({
    method = 'POST',
    url = url,
    headers = req_headers,
    body = is_json and vim.json.encode(data) or vim.uri.encode_query(data),
  })
  return res, util.json_decode(res.body)
end

--- @async
--- @param req otto.http.Request
--- @param on_sse fun(event?: string, data: string)
--- @return otto.http.Response
function M.stream(req, on_sse) return run_curl(req, on_sse) end

return M
