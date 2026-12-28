--- Inspect, join, or stop detached work in the current session.

local async = vim.async
local tools = require('otto.tools')
local util = require('otto.util')

local DEFAULT_TIMEOUT_SEC = 60

local function summary(lines)
  return { status = 'ok', output = #lines == 0 and 'No active background tasks.' or table.concat(lines, '\n') }
end

local function list(sess)
  local now, lines = util.epoch_ms(), {}
  for i, call in ipairs(sess:background_calls()) do
    local bg = sess.background_tasks[call.id]
    local status = tools.status({ session = sess, call = call, result = bg.result })
    local elapsed = util.format_duration_ms(now - call.at)
    lines[i] = ('id=%s %s %s'):format(call.id, call.name, elapsed) .. (status and ' ' .. status or '')
  end
  return summary(lines)
end

--- @async
local function wait(sess, calls, timeout)
  local tasks = vim.tbl_map(function(call) return sess.background_tasks[call.id].task end, calls)

  -- Only the observer belongs to this turn. Timing it out or aborting the turn
  -- releases the wait without closing any of the detached tasks.
  if #tasks > 0 and timeout > 0 then
    local observer = async.run('otto.task.wait', function()
      for _, task in ipairs(tasks) do
        async.pawait(task)
      end
    end)
    local ok, err = util.pcall(async.timeout, math.floor(timeout * 1000), observer)
    if not ok and err ~= 'timeout' then error(err, 0) end
    util.exit_fast_event()
  end

  -- A later task may have finished while an earlier one was still running.
  -- The runner delivers the actual output separately, including on failure.
  local lines = {}
  for i, task in ipairs(tasks) do
    local status = 'running (wait timed out)'
    if task:completed() then
      local ok, result = async.pawait(task)
      status = ok and result.status or (result == 'closed' and 'aborted' or 'error')
    end
    lines[i] = ('id=%s status=%s'):format(calls[i].id, status)
  end
  return summary(lines)
end

--- @type otto.Tool
return {
  name = 'task',
  description = 'List, wait for, or stop background tasks. Results arrive automatically, even after your turn ends. Wait for one task by ID or omit ID to wait for all currently active tasks.',
  parallel = false,
  parameters = {
    type = 'object',
    properties = {
      action = { type = 'string', enum = { 'list', 'wait', 'stop' } },
      id = { type = 'string', description = 'Background task ID. Required for stop, optional for wait.' },
      timeout = {
        type = 'number',
        minimum = 0,
        description = 'Wait limit in seconds (default 60). Does not stop tasks.',
      },
    },
    required = { 'action' },
  },
  execute = function(_, args, ctx)
    local sess, action, id = ctx.session, args.action, args.id
    if action == 'list' then return list(sess) end
    if action ~= 'wait' and action ~= 'stop' then
      return { status = 'error', output = 'action must be list, wait, or stop' }
    end

    local bg
    if action == 'stop' or id ~= nil then
      if type(id) ~= 'string' or id == '' then return { status = 'error', output = 'A task id is required' } end
      bg = sess.background_tasks[id]
      if not bg then return { status = 'error', output = 'No active task with id=' .. id } end
    end
    if action == 'stop' then
      -- A freshly detached finish() starts on the next tick. Let it install
      -- cancellation cleanup before closing it, even within the same batch.
      async.await(vim.schedule)
      bg.task:close()
      return { status = 'ok', output = 'Stopping task id=' .. id }
    end

    local timeout = args.timeout
    if timeout == nil then timeout = DEFAULT_TIMEOUT_SEC end
    if not (type(timeout) == 'number' and timeout >= 0 and timeout < math.huge) then
      return { status = 'error', output = 'timeout must be a non-negative number of seconds' }
    end
    local calls = bg and { bg.call } or sess:background_calls()
    return wait(sess, calls, timeout)
  end,
}
