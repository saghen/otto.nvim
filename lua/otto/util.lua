local async = vim.async

local M = {}

local JSON_DECODE_OPTS = { luanil = { object = true } }
local ERROR_MT = { __tostring = function(self) return self.message end }

--- Build a structured error table (`{ kind, message, ... }`) with `__tostring`.
--- @param kind string
--- @param message string
--- @param extra? { status?: integer, retry_after_ms?: integer }
--- @return otto.llm.Error
function M.error(kind, message, extra)
  local err = { kind = kind, message = message }
  if extra then
    err.status, err.retry_after_ms = extra.status, extra.retry_after_ms
  end
  return setmetatable(err, ERROR_MT)
end

--- Wall-clock timestamp in epoch milliseconds (fast-event safe).
--- @return integer
function M.epoch_ms()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + math.floor(usec / 1000)
end

--- Decode a JSON object/array string into a Lua table (`null` mapped to `nil`), or `nil` on error.
--- @param str string
--- @return table?
function M.json_decode(str)
  local ok, decoded = pcall(vim.json.decode, str, JSON_DECODE_OPTS)
  return (ok and type(decoded) == 'table') and decoded or nil
end

--- Wrap `fn` so it executes at most once, releasing its reference after the first call.
--- @generic T: function
--- @param fn T
--- @return T
function M.once(fn)
  return function(...)
    if not fn then return end
    local target = fn
    fn = nil
    return target(...)
  end
end

--- Check whether the current `vim.async` task is closing or `err` is the `'closed'` sentinel.
--- @param err? any
--- @return boolean
function M.is_closing(err) return async.is_closing() or err == 'closed' end

--- Protected call that never swallows `vim.async` task cancellation (`'closed'`).
--- @param fn function
--- @param ... any
--- @return boolean ok
--- @return any ...
function M.pcall(fn, ...)
  local res = vim.F.pack_len(pcall(fn, ...))
  if M.is_closing(not res[1] and res[2] or nil) then error('closed', 0) end
  return vim.F.unpack_len(res)
end

--- Run `fn` (sync or async) and always invoke `cleanup()` before returning or rethrowing.
--- @param fn function
--- @param cleanup function
--- @return any ...
function M.finally(fn, cleanup)
  local res = vim.F.pack_len(pcall(fn))
  cleanup()
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, res.n)
end

--- Create a weak-value per-key async mutex returning `with_mutex(key, fn)`.
--- @return async fun(key: any, fn: async fun(): ...): ...
function M.keyed_mutex()
  local locks = setmetatable({}, { __mode = 'v' }) --- @type table<any, vim.async.Semaphore>
  return function(key, fn)
    local lock = locks[key] or async.semaphore(1)
    locks[key] = lock
    return lock:with(fn)
  end
end

--- Yield onto the main loop if currently executing inside a libuv fast-event callback.
--- @async
function M.exit_fast_event()
  if vim.in_fast_event() then async.await(vim.schedule) end
end

--- Await a `vim.uv` callback API and exit fast-event context before returning.
--- @async
function M.uv(argc, fn, ...)
  local res = vim.F.pack_len(async.await(argc, fn, ...))
  M.exit_fast_event()
  return vim.F.unpack_len(res)
end

--- Recursively create directory `path` with `mode` (default `0755`, fast-event safe).
--- @param path string
--- @param mode? integer
function M.mkdirp(path, mode)
  if vim.uv.fs_stat(path) then return end
  local parent = vim.fs.dirname(path)
  if parent and parent ~= path then M.mkdirp(parent, mode) end
  vim.uv.fs_mkdir(path, mode or 493) -- 0755
end

--- Read a file synchronously via `vim.uv` (fast-event safe).
--- @param path string
--- @return string? content
--- @return string? err
function M.read_file(path)
  local fd, open_err = vim.uv.fs_open(path, 'r', 420)
  if not fd then return nil, open_err or ('cannot open ' .. path) end
  local content, err
  local stat, stat_err = vim.uv.fs_fstat(fd)
  if not stat then
    err = stat_err or ('cannot stat ' .. path)
  elseif stat.type == 'directory' then
    err = 'is a directory: ' .. path
  elseif stat.size == 0 then
    content = ''
  else
    content, err = vim.uv.fs_read(fd, stat.size, 0)
    if not content then err = err or ('cannot read ' .. path) end
  end
  vim.uv.fs_close(fd)
  return content, err
end

--- Write `content` to a unique `0600` temp file (`template` defaults into `os_tmpdir()` if relative).
--- @param template string
--- @param content string
--- @param mode? integer
--- @return string path
function M.write_temp(template, content, mode)
  if not template:find('/', 1, true) then template = (vim.uv.os_tmpdir() or '/tmp') .. '/' .. template end
  local fd, path = assert(vim.uv.fs_mkstemp(template))
  local err
  if mode then
    local ok, chmod_err = vim.uv.fs_chmod(path, mode)
    if not ok then err = chmod_err end
  end
  if not err and #content > 0 then
    local ok, write_err = vim.uv.fs_write(fd, content, 0)
    if not ok then err = write_err end
  end
  vim.uv.fs_close(fd)
  if err then
    pcall(vim.uv.fs_unlink, path)
    error(err, 0)
  end
  return path
end

--- Atomically write `content` to `path` via `mkstemp` + `fs_rename`
--- @param path string
--- @param content string
--- @param opts? { mode?: integer, dir_mode?: integer }
function M.write_atomic(path, content, opts)
  opts = opts or {}
  local dir = vim.fs.dirname(path)
  M.mkdirp(dir, opts.dir_mode)
  local tmp_path = M.write_temp(dir .. '/.tmp-XXXXXX', content, opts.mode)
  local ok, rename_err = vim.uv.fs_rename(tmp_path, path)
  if not ok then
    pcall(vim.uv.fs_unlink, tmp_path)
    error(rename_err, 0)
  end
end

return M
