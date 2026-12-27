local async = vim.async

local M = {}

local JSON_DECODE_OPTS = { luanil = { object = true } }
local EMPTY_DICT_MT = getmetatable(vim.empty_dict())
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

local function encode_canonical_into(val, out)
  if val == vim.NIL or val == nil then
    out[#out + 1] = 'null'
  elseif type(val) ~= 'table' then
    out[#out + 1] = vim.json.encode(val)
  elseif getmetatable(val) == EMPTY_DICT_MT then
    out[#out + 1] = '{}'
  elseif vim.islist(val) then
    out[#out + 1] = '['
    for i = 1, #val do
      if i > 1 then out[#out + 1] = ',' end
      encode_canonical_into(val[i], out)
    end
    out[#out + 1] = ']'
  else
    local keys = vim.tbl_keys(val)
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    out[#out + 1] = '{'
    for i, k in ipairs(keys) do
      if i > 1 then out[#out + 1] = ',' end
      out[#out + 1] = vim.json.encode(tostring(k))
      out[#out + 1] = ':'
      encode_canonical_into(val[k], out)
    end
    out[#out + 1] = '}'
  end
end

--- Encode `value` as deterministic JSON with sorted object keys (preserves prompt-cache prefixes across reloads).
--- @param value any
--- @return string
function M.json_encode_canonical(value)
  local out = {}
  encode_canonical_into(value, out)
  return table.concat(out)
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

--- Notify the user with an `otto:` prefix (ignoring `'closed'` cancellations).
--- @param message string
--- @param level? integer
function M.notify(message, level)
  if message == 'closed' then return end
  vim.notify('otto: ' .. message, level or vim.log.levels.ERROR)
end

--- Run `fn` in a detached async task, notifying on non-cancellation errors.
--- @param fn async fun()
--- @return vim.async.Task<any>
function M.run_task(fn)
  local task = async.run(fn):detach()
  task:on_complete(function(err)
    if err ~= nil and not M.is_closing(err) then M.notify(tostring(err)) end
  end)
  return task
end

--- Join `otto.Chunks` text segments into a plain string.
--- @param chunks { [1]: string }[]
--- @return string
function M.join(chunks)
  local out = {}
  for i, chunk in ipairs(chunks) do
    out[i] = chunk[1]
  end
  return table.concat(out)
end

--- Strip trailing whitespace without touching leading indentation.
--- @param text string
--- @return string
function M.trim_end(text) return text:match('^(.*%S)') or '' end

--- Truncate `text` to at most `max_width` display cells, appending `'…'` when shortened.
--- @param text string
--- @param max_width integer
--- @return string
function M.truncate_width(text, max_width)
  if max_width <= 0 then return '' end
  if vim.fn.strdisplaywidth(text) <= max_width then return text end
  if max_width == 1 then return '…' end
  local target = max_width - 1
  local lo, hi = 0, vim.fn.strchars(text)
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, mid)) <= target then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return M.trim_end(vim.fn.strcharpart(text, 0, lo)) .. '…'
end

--- Format `path` relative to cwd or home.
--- @param path string
--- @return string
function M.short_path(path) return vim.fn.fnamemodify(path, ':~:.') end

--- Format integer seconds as `"42s"`, `"2m 10s"`, or `"1h 5m"`.
--- @param seconds integer
--- @return string
function M.format_duration(seconds)
  seconds = math.max(math.floor(seconds), 0)
  if seconds < 60 then return seconds .. 's' end
  if seconds < 3600 then return ('%dm %ds'):format(math.floor(seconds / 60), seconds % 60) end
  return ('%dh %dm'):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

--- Format duration in milliseconds, rounding up to at least 1s (`"1s"`, `"42s"`, `"2m 10s"`, or `"1h 5m"`).
--- @param ms number
--- @return string
function M.format_duration_ms(ms) return M.format_duration(math.max(math.ceil(ms / 1000), 1)) end

local AGE_UNITS = { { 'mo', 30 * 86400 }, { 'w', 7 * 86400 }, { 'd', 86400 }, { 'h', 3600 }, { 'm', 60 } }

--- Format age in seconds as `"now"`, `"5m"`, `"4d"`, etc.
--- @param seconds integer
--- @return string
function M.format_age(seconds)
  for _, unit in ipairs(AGE_UNITS) do
    if seconds >= unit[2] then return math.floor(seconds / unit[2]) .. unit[1] end
  end
  return 'now'
end

--- Printable text width (excluding sign/fold/number columns) of the window displaying `bufnr`, or `nil` if hidden.
--- @param bufnr integer
--- @return integer?
function M.win_text_width(bufnr)
  local win = vim.fn.bufwinid(bufnr)
  local info = win ~= -1 and vim.fn.getwininfo(win)[1] or nil
  return info and (info.width - info.textoff) or nil
end

return M
