--- Shared test helpers for otto harness specs.

local M = { failures = {}, skipped = {}, checks = 0 }

local scopes = {} --- @type string[]

--- @param got any
--- @param want any
--- @param path? string
--- @return string?
local function first_diff(got, want, path)
  path = path or ''
  if type(got) ~= 'table' or type(want) ~= 'table' then
    if vim.deep_equal(got, want) then return nil end
    local function show(value) return vim.inspect(value, { newline = ' ', indent = '' }) end
    return ('%s got %s, want %s'):format(path == '' and '' or path .. ':', show(got), show(want))
  end
  local keys = {}
  for k in pairs(got) do
    keys[k] = true
  end
  for k in pairs(want) do
    keys[k] = true
  end
  local sorted = vim.tbl_keys(keys)
  table.sort(sorted, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(sorted) do
    local diff = first_diff(got[k], want[k], ('%s[%s]'):format(path, vim.inspect(k)))
    if diff then return diff end
  end
end

--- @param name string
--- @param message string
function M.fail(name, message)
  local where = vim.list_extend({ M.spec or 'spec' }, scopes)
  where[#where + 1] = name
  M.failures[#M.failures + 1] = table.concat(where, ' > ') .. ': ' .. message
end

--- @param name string
--- @param got any
--- @param want any
function M.check(name, got, want)
  M.checks = M.checks + 1
  local diff = first_diff(got, want)
  if diff then M.fail(name, vim.trim(diff)) end
end

--- @param name string
--- @param cond any
--- @param msg? string
function M.ok(name, cond, msg)
  M.checks = M.checks + 1
  if not cond then M.fail(name, msg or 'expected truthy value') end
end

--- @param name string
--- @param text any
--- @param pattern string
function M.match(name, text, pattern)
  M.checks = M.checks + 1
  if type(text) ~= 'string' or not text:match(pattern) then
    M.fail(name, ('expected %s to match %q'):format(vim.inspect(text), pattern))
  end
end

--- Group checks under a named scope, isolating errors inside the scope.
--- @param name string
--- @param fn fun()
function M.scope(name, fn)
  scopes[#scopes + 1] = name
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then M.fail('error', err) end
  scopes[#scopes] = nil
end

--- @param reason string
function M.skip(reason) M.skipped[#M.skipped + 1] = (M.spec or 'spec') .. ': ' .. reason end

--- Run an async function to completion synchronously with a generous timeout.
--- @param fn async fun()
--- @param timeout_ms? integer
function M.run(fn, timeout_ms) vim.async.run(fn):wait(timeout_ms or 5000) end

--- Create a temporary directory and return its normalized path.
--- @return string
function M.tmpdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return vim.fs.normalize(dir)
end

--- Wait until `pred()` returns true or timeout expires (for sync contexts).
--- @param pred fun(): boolean
--- @param timeout_ms? integer
--- @return boolean
function M.wait_until(pred, timeout_ms) return vim.wait(timeout_ms or 2000, pred, 10) end

--- Async-safe wait until `pred()` returns true or timeout expires.
--- @async
--- @param pred fun(): boolean
--- @param timeout_ms? integer
--- @return boolean
function M.await_until(pred, timeout_ms)
  local deadline = vim.uv.now() + (timeout_ms or 2000)
  while not pred() do
    if vim.uv.now() >= deadline then return false end
    vim.async.sleep(10)
  end
  return true
end

--- Drain pending `vim.schedule` callbacks.
function M.flush_scheduled()
  local done = false
  vim.schedule(function() done = true end)
  vim.wait(1000, function() return done end, 5)
end

--- Start a lightweight local Python HTTP/SSE test server, returning `(base_url, stop_fn)`.
--- @param script string Python handler code defining `Handler(BaseHTTPRequestHandler)`
--- @return string base_url
--- @return fun() stop
function M.http_server(script)
  local full = [[
import sys, json, time
from http.server import HTTPServer, BaseHTTPRequestHandler
from socketserver import ThreadingMixIn

class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

]] .. script .. [[

server = ThreadedHTTPServer(('127.0.0.1', 0), Handler)
port = server.server_address[1]
print(port, flush=True)
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
]]
  local port --- @type integer?
  local stderr = {}
  local proc = vim.system({ 'python3', '-u', '-c', full }, {
    stdout = function(_, data)
      if data and not port then
        local p = tonumber(data:match('(%d+)'))
        if p then port = p end
      end
    end,
    stderr = function(_, data)
      if data then stderr[#stderr + 1] = data end
    end,
  })
  local ok = vim.wait(3000, function() return port ~= nil end, 10)
  assert(ok, 'test HTTP server failed to start: ' .. table.concat(stderr))
  return ('http://127.0.0.1:%d'):format(port),
    function()
      pcall(proc.kill, proc, 'sigterm')
      pcall(proc.wait, proc, 500)
    end
end

return M
