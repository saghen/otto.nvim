--- Built-in process-group `bash` tool with wait-then-background execution

local async, uv = vim.async, vim.uv
local tools = require('otto.tools')
local util = require('otto.util')

local DEFAULT_TIMEOUT_SEC = 60
local PREVIEW_MS = 60
local KILL_GRACE_MS = 2000
local SHELL = vim.fn.executable('bash') == 1 and 'bash' or 'sh'

--- @async
local function open_log()
  util.exit_fast_event()
  local path = vim.fn.tempname() .. '.log'
  local fd, err = uv.fs_open(path, 'ax', 384) -- 0600
  return fd, fd and path or err
end

-- Only read the bounded tail, or the part appended since the last preview.
local function read_tail(path, offset)
  local stat, err = uv.fs_stat(path)
  if not stat then return nil, err end
  local start = math.max(offset or 0, stat.size - tools.DEFAULT_MAX_BYTES)
  if start >= stat.size then return '', stat.size end

  local fd, open_err = uv.fs_open(path, 'r', 0)
  if not fd then return nil, open_err end
  local text, read_err = uv.fs_read(fd, stat.size - start, start)
  uv.fs_close(fd)
  return text, text and stat.size or read_err
end

local function start_preview(path, on_output)
  if not on_output then
    return function() end
  end
  local offset = 0
  local function update()
    local text, size = read_tail(path, offset)
    if not text or text == '' then return end
    offset = size
    on_output(text)
  end

  local timer = assert(uv.new_timer())
  timer:start(PREVIEW_MS, PREVIEW_MS, update)
  return function()
    timer:close()
    update()
  end
end

local function terminate_group(pid, handle)
  uv.kill(-pid, 'sigterm')
  return vim.defer_fn(function()
    if not handle:is_closing() then uv.kill(-pid, 'sigkill') end
  end, KILL_GRACE_MS)
end

-- A timeout releases the waiter. Cancellation kills the process group and waits for exit.
local function spawn(command, cwd, fd)
  local handle, pid, exit, waiter, timer
  handle, pid = uv.spawn(SHELL, {
    args = { '-c', command },
    cwd = cwd,
    detached = true,
    stdio = { nil, fd, fd },
  }, function(code, signal)
    exit = { code = code, signal = signal }
    handle:close()
    if timer and not timer:is_closing() then timer:close() end
    if waiter then vim.schedule(waiter) end
  end)
  if not handle then return nil, ('failed to spawn %s: %s'):format(SHELL, pid) end

  local proc = { pid = pid }

  --- @async
  function proc:wait(timeout_ms)
    if exit then return exit end
    async.await(function(done)
      waiter = done
      if timeout_ms then
        timer = vim.defer_fn(function()
          if waiter ~= done or exit then return end
          timer, waiter = nil, nil
          done()
        end, timeout_ms)
      end
      return {
        is_closing = function() return exit ~= nil or waiter ~= done end,
        close = function(_, cb)
          waiter = cb
          if timer then timer:close() end
          timer = terminate_group(pid, handle)
        end,
      }
    end)
    return exit
  end

  return proc
end

local function final_result(pid, path, exit)
  local output, size = read_tail(path)
  local ok = exit.code == 0 and exit.signal == 0 and output ~= nil
  if not output then
    output = 'Failed to read bash log: ' .. size
  elseif size > tools.DEFAULT_MAX_BYTES then
    output = output .. '\n[Output truncated. Full output saved to ' .. path .. ']'
  elseif output == '' and not ok then
    output = exit.signal ~= 0 and ('Process killed by signal %d'):format(exit.signal)
      or ('Process exited with code %d'):format(exit.code)
  end
  return {
    status = ok and 'ok' or 'error',
    output = output,
    details = { pid = pid, exit_code = exit.code, signal = exit.signal ~= 0 and exit.signal or nil, output_file = path },
    truncate = false,
  }
end

local function format_status(pid, path) return ('pid=%d, output_file=%s'):format(pid, path) end

--- @type otto.Tool
return {
  name = 'bash',
  description = 'Run in the session cwd. On timeout or background=true, return the task ID, PID and live log path.',
  parallel = false,
  parameters = {
    type = 'object',
    properties = {
      command = { type = 'string', description = 'Shell command to execute.' },
      description = { type = 'string', description = 'Short human-readable description of the command.' },
      timeout = { type = 'number', description = 'Foreground wait timeout in seconds (default 60).' },
      background = { type = 'boolean', description = 'Immediately detach into background without waiting.' },
    },
    required = { 'command' },
  },
  status = function(_, ctx)
    local details = ctx.result.details
    if details and details.pid and details.output_file then return format_status(details.pid, details.output_file) end
  end,
  execute = function(_, args, ctx)
    if type(args.command) ~= 'string' or args.command == '' then
      return { status = 'error', output = 'command is required' }
    end

    local fd, path = open_log()
    if not fd then return { status = 'error', output = 'Failed to open bash log: ' .. path } end

    -- The child inherits the log for both streams. No parent descriptor survives spawn.
    local proc, err = util.finally(
      function() return spawn(args.command, ctx.cwd, fd) end,
      function() uv.fs_close(fd) end
    )
    if not proc then
      uv.fs_unlink(path)
      return { status = 'error', output = err }
    end

    local timeout
    if args.background ~= true then
      timeout = math.max(0, tonumber(args.timeout) or DEFAULT_TIMEOUT_SEC)
      local stop_preview = start_preview(path, ctx.on_output)
      local exit = util.finally(function() return proc:wait(math.floor(timeout * 1000)) end, stop_preview)
      if exit then return final_result(proc.pid, path, exit) end
    end

    local info = ('id=%s, %s'):format(ctx.call_id, format_status(proc.pid, path))
    local output = 'Started background command (' .. info .. ')'
    if timeout then
      output = ('Command timed out after %gs and moved to background (%s).'):format(timeout, info)
      local partial = read_tail(path)
      if partial and partial ~= '' then output = output .. '\nPartial output:\n' .. partial end
    end

    return {
      status = 'background',
      output = output,
      details = { id = ctx.call_id, pid = proc.pid, output_file = path },
      truncate = false,
      finish = function() return final_result(proc.pid, path, proc:wait()) end,
    }
  end,
}
