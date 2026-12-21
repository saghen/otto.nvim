--- Built-in process-group `bash` tool with wait-then-background execution (`parallel = false`).

local async = vim.async
local tools = require('otto.tools')

local DEFAULT_TIMEOUT_SEC = 60
local KILL_GRACE_MS = 2000
local SHELL = vim.fn.executable('bash') == 1 and 'bash' or 'sh'

local function close_handle(handle)
  if handle and not handle:is_closing() then handle:close() end
end

local function terminate_process_group(pid, is_completed)
  pcall(vim.uv.kill, -pid, 'sigterm')
  local timer = vim.uv.new_timer()
  if timer then
    timer:start(KILL_GRACE_MS, 0, function()
      if not is_completed() then pcall(vim.uv.kill, -pid, 'sigkill') end
      close_handle(timer)
    end)
  end
  return timer
end

--- @type otto.Tool
return {
  name = 'bash',
  description = 'Run a shell command in the session cwd. Moves to background after timeout or when background=true.',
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
  execute = function(_, args, ctx)
    if type(args.command) ~= 'string' or args.command == '' then
      return { status = 'error', output = 'command is required' }
    end

    local stdout_pipe, stderr_pipe = assert(vim.uv.new_pipe(false)), assert(vim.uv.new_pipe(false))
    local chunks, open_pipes = {}, 2
    local process_exited, exit_completed, in_background = false, false, false
    local exit_code, exit_signal, kill_timer, drain_timer, on_exit, process_handle, pid

    local function complete_exit()
      if exit_completed then return end
      exit_completed = true
      close_handle(drain_timer)
      close_handle(kill_timer)
      close_handle(stdout_pipe)
      close_handle(stderr_pipe)
      close_handle(process_handle)
      drain_timer, kill_timer = nil, nil
      vim.schedule(function()
        local cb = on_exit
        on_exit = nil
        if cb then cb() end
      end)
    end

    process_handle, pid = vim.uv.spawn(SHELL, {
      args = { '-c', args.command },
      cwd = ctx.cwd,
      detached = true,
      stdio = { nil, stdout_pipe, stderr_pipe },
    }, function(code, signal)
      process_exited, exit_code, exit_signal = true, code, signal
      close_handle(process_handle)
      if open_pipes == 0 then
        complete_exit()
      else
        drain_timer = vim.uv.new_timer()
        if drain_timer then
          drain_timer:start(50, 0, complete_exit)
        else
          complete_exit()
        end
      end
    end)

    if not process_handle then
      close_handle(stdout_pipe)
      close_handle(stderr_pipe)
      return { status = 'error', output = ('failed to spawn %s: %s'):format(SHELL, tostring(pid)) }
    end

    for _, pipe in ipairs({ stdout_pipe, stderr_pipe }) do
      pipe:read_start(function(err, data)
        if err or not data then
          pipe:read_stop()
          close_handle(pipe)
          open_pipes = open_pipes - 1
          if process_exited and open_pipes == 0 then complete_exit() end
          return
        end
        chunks[#chunks + 1] = data
        if not in_background and ctx.on_output then ctx.on_output(data) end
      end)
    end

    local function await_exit(timeout_ms)
      if exit_completed then return 'exited' end
      return async.await(function(done)
        if exit_completed then return done('exited') end
        local settled = false
        local wait_timer = timeout_ms and vim.uv.new_timer() or nil

        local function settle(reason)
          if settled then return end
          settled = true
          on_exit = nil
          close_handle(wait_timer)
          wait_timer = nil
          done(reason)
        end

        on_exit = function() settle('exited') end
        if wait_timer then
          wait_timer:start(timeout_ms, 0, function()
            vim.schedule(function() settle('timeout') end)
          end)
        end

        return {
          is_closing = function() return settled or exit_completed end,
          close = function(_, cb)
            close_handle(wait_timer)
            wait_timer = nil
            if exit_completed or settled then
              if cb then cb() end
              return
            end
            settled = true
            on_exit = cb
            kill_timer = terminate_process_group(pid, function() return exit_completed end)
          end,
        }
      end)
    end

    local function truncate_output(overflow_file)
      return tools.truncate(table.concat(chunks), {
        max_bytes = tools.DEFAULT_MAX_BYTES,
        mode = 'tail',
        overflow_file = overflow_file,
      })
    end

    local function build_final_result()
      local truncated = truncate_output(true)
      local succeeded = exit_code == 0 and (exit_signal == nil or exit_signal == 0)
      local output = truncated.text
      if not succeeded and output == '' then
        output = (exit_signal and exit_signal ~= 0) and ('Process killed by signal %d'):format(exit_signal)
          or ('Process exited with code %d'):format(exit_code or -1)
      end
      return {
        status = succeeded and 'ok' or 'error',
        output = output,
        details = {
          exit_code = exit_code,
          signal = exit_signal ~= 0 and exit_signal or nil,
          pid = pid,
          overflow_file = truncated.overflow_file,
        },
        truncate = false,
      }
    end

    local background_output
    if args.background == true then
      background_output = ('Started background command (pid %d)'):format(pid)
    else
      local timeout_ms = math.max(0, math.floor((tonumber(args.timeout) or DEFAULT_TIMEOUT_SEC) * 1000))
      if await_exit(timeout_ms) == 'exited' or exit_completed then return build_final_result() end

      local partial_output = truncate_output(false).text
      background_output = ('Command timed out after %gs and moved to background (pid %d).'):format(
        timeout_ms / 1000,
        pid
      )
      if partial_output ~= '' then background_output = background_output .. '\nPartial output:\n' .. partial_output end
    end

    in_background = true
    return {
      status = 'background',
      output = background_output,
      details = { pid = pid },
      truncate = false,
      finish = function()
        await_exit(nil)
        return build_final_result()
      end,
    }
  end,
}
