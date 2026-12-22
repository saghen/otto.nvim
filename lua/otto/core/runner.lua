--- Tool execution runner: hooks, central truncation, parallel batching, background tasks, and mid-turn steers.

local async = vim.async
local hooks = require('otto.core.hooks')
local queue = require('otto.core.queue')
local tools = require('otto.tools')
local util = require('otto.util')

local M = {}

-- invalid UTF-8 bytes become U+FFFD
local lpeg = vim.lpeg
local codepoint = lpeg.utfR(0, 0xD7FF) + lpeg.utfR(0xE000, 0x10FFFF)
local scrub_utf8 = lpeg.Cs((lpeg.R('\0\127') ^ 1 + codepoint ^ 1 + lpeg.P(1) / '\239\191\189') ^ 0)

--- Shared tool result pipeline: validate -> `on_tool_result` -> central truncation -> `sess:emit(tool_result)`.
--- @async
local function finalize_tool_result(sess, call, args, res)
  if type(res) ~= 'table' or type(res.status) ~= 'string' then
    res = { status = 'error', output = 'Tool returned invalid result' }
  end

  hooks.run('tool_result', sess, {
    call_id = call.id,
    name = call.name,
    args = args,
    result = res,
  })

  if res.output ~= nil and res.truncate ~= false then
    local truncated = tools.truncate(res.output, {
      max_bytes = tools.DEFAULT_MAX_BYTES,
      mode = 'head',
      overflow_file = true,
    })
    res.output = truncated.text
    if truncated.overflow_file then
      res.details = res.details or {}
      res.details.overflow_file = truncated.overflow_file
    end
  end

  sess:emit({
    type = 'tool_result',
    id = call.id,
    status = res.status,
    -- the log is replayed in every request, so invalid UTF-8 must not enter it
    output = res.output and scrub_utf8:match(res.output),
    details = res.details,
  })
end

--- Detach a background tool's `finish()` coroutine onto `sess.background_tasks[call.id]`.
local function spawn_background_task(sess, call, args, finish)
  local task
  local function clear_task()
    if sess.background_tasks[call.id] == task then sess.background_tasks[call.id] = nil end
  end
  local function enqueue_wake()
    if not sess._closed then sess.queue:push({ type = 'wake', data = { event_idx = #sess.events } }) end
  end

  task = async
    .run('otto.bg.' .. call.name, function()
      local ok, err = pcall(function()
        local finish_ok, res = util.pcall(finish)
        if not finish_ok then res = { status = 'error', output = tostring(res) } end
        if sess._closed then return end
        finalize_tool_result(sess, call, args, res)
        clear_task()
        enqueue_wake()
      end)
      clear_task()
      if ok or sess._closed then return end
      if util.is_closing(err) then
        sess:emit({ type = 'tool_result', id = call.id, status = 'error', output = 'Aborted' })
        if sess.task == nil and next(sess.background_tasks) == nil then
          sess:emit({ type = 'status', status = 'idle' })
        end
      else
        sess:emit({ type = 'tool_result', id = call.id, status = 'error', output = tostring(err) })
        enqueue_wake()
      end
    end)
    :detach()

  sess.background_tasks[call.id] = task
  task:on_complete(clear_task)
end

--- Execute one `tool_call` (lookup -> `on_tool_call` -> `tool:execute` -> result pipeline -> optional detach).
--- @async
local function run_tool_call(sess, call)
  local tool = tools.get(call.name)
  if not tool then
    sess:emit({ type = 'tool_result', id = call.id, status = 'error', output = 'Unknown tool: ' .. tostring(call.name) })
    return
  end

  local cwd = sess:cwd()
  local args = vim.deepcopy(call.args or {})
  local res = hooks.run('tool_call', sess, {
    call_id = call.id,
    name = call.name,
    tool = tool,
    args = args,
    cwd = cwd,
  })

  if res == nil then
    local function on_output(chunk)
      if type(chunk) ~= 'string' or chunk == '' or sess._closed then return end
      sess:emit({ type = 'delta', kind = 'tool_result', id = call.id, text = scrub_utf8:match(chunk) })
    end
    local ok, exec_result =
      util.pcall(tool.execute, tool, args, { session = sess, call_id = call.id, cwd = cwd, on_output = on_output })
    res = ok and exec_result or { status = 'error', output = tostring(exec_result) }
  end

  local finish = type(res) == 'table' and res.status == 'background' and type(res.finish) == 'function' and res.finish
    or nil
  if type(res) == 'table' then res.finish = nil end

  finalize_tool_result(sess, call, args, res)
  if finish and not sess._closed then spawn_background_task(sess, call, args, finish) end
end

--- Execute `tool_call`s, batching consecutive `parallel = true` calls and checking steers between batches.
--- @async
--- @param sess otto.Session
--- @param calls otto.store.Event[]
function M.run(sess, calls)
  sess:emit({ type = 'status', status = 'running' })

  local batch_start = 1
  while batch_start <= #calls do
    local first_tool = tools.get(calls[batch_start].name)
    local batch_end = batch_start
    if first_tool and first_tool.parallel == true then
      while batch_end < #calls do
        local next_tool = tools.get(calls[batch_end + 1].name)
        if not next_tool or next_tool.parallel ~= true then break end
        batch_end = batch_end + 1
      end
    end

    if batch_start == batch_end then
      run_tool_call(sess, calls[batch_start])
    else
      local tasks = {} --- @type vim.async.Task<any>[]
      for k = batch_start, batch_end do
        local call = calls[k]
        tasks[#tasks + 1] = async.run('otto.tool.' .. call.name, function()
          local ok, err = util.pcall(run_tool_call, sess, call)
          if not ok then sess:emit({ type = 'tool_result', id = call.id, status = 'error', output = tostring(err) }) end
        end)
      end

      for _, task in ipairs(tasks) do
        async.await(task)
      end
    end

    batch_start = batch_end + 1
    if not sess.queue:is_empty('steer') then
      local should_interrupt = queue.should_interrupt(sess.queue.steer)
      if should_interrupt then
        for skip_idx = batch_start, #calls do
          sess:emit({
            type = 'tool_result',
            id = calls[skip_idx].id,
            status = 'error',
            output = 'Skipped due to user steer',
          })
        end
      end
      queue.drain_steer(sess)
      if should_interrupt then return end
    end
  end
end

return M
