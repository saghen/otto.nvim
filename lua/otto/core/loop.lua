--- Core async turn loop: queue draining, LLM step loop, compaction triggers, steer & abort cleanup.

local async = vim.async
local config = require('otto.config')
local context = require('otto.core.context')
local hooks = require('otto.core.hooks')
local llm = require('otto.llm')
local queue = require('otto.core.queue')
local runner = require('otto.core.runner')
local tools = require('otto.tools')
local util = require('otto.util')

local M = {}

local function build_tool_schemas(names)
  local list = tools.list(names)
  if #list == 0 then return nil end
  local out = {}
  for _, t in ipairs(list) do
    out[#out + 1] = { name = t.name, description = t.description, parameters = t.parameters }
  end
  return out
end

local function emit_error(sess, err)
  sess:emit({
    type = 'error',
    message = tostring(err),
    kind = llm.is_error(err) and err.kind or nil,
  })
end

--- Dispatch compaction via the queue pipeline and report whether a `compaction` event was emitted.
--- @async
local function try_compact(sess, reason)
  local start_idx = #sess.events + 1
  queue.dispatch(
    sess,
    { type = 'compact', data = { keep_tokens = config.compact.keep_tokens, reason = reason } },
    'steer'
  )
  for i = start_idx, #sess.events do
    if sess.events[i].type == 'compaction' then return true end
  end
  return false
end

--- Build context, run `on_context` hooks, and execute one streaming `llm.call`.
--- @async
--- @return boolean? ok
--- @return any res_or_err
local function call_llm(sess)
  local model_ref, effort = sess:model()
  if not model_ref then
    sess:emit({ type = 'error', message = 'No model selected' })
    return nil
  end

  local system = sess:system()
  sess._last_llm_event_idx = #sess.events
  local req = {
    model = model_ref,
    effort = effort,
    system = system and vim.deepcopy(system) or {},
    tools = build_tool_schemas(sess:tools()),
    events = context.build(sess.events),
  }
  if not hooks.run('context', sess, req) then return nil end

  sess:emit({ type = 'status', status = 'running' })
  return util.pcall(llm.call, req, function(ev)
    if ev.type == 'delta' then
      sess:emit({ type = 'status', status = ev.kind == 'thinking' and 'thinking' or 'running' })
    end
    sess:emit(ev)
  end, {
    on_tool_start = function() sess:emit({ type = 'status', status = 'running' }) end,
  })
end

--- Run the LLM + tool step loop until the model stops calling tools (and no steer requests another step).
--- @async
local function run_steps(sess)
  while true do
    local model_ref = sess:model()
    local ctx_tokens = sess:context_tokens()
    if ctx_tokens and model_ref then
      local model_ok, provider_or_err, model = util.pcall(llm.resolve_model, model_ref)
      if not model_ok then return emit_error(sess, provider_or_err) end
      local reserve = config.compact.reserve_tokens or math.max(model.max_output or 0, 16384)
      if model.context_window and ctx_tokens >= model.context_window - reserve then try_compact(sess, 'auto') end
    end

    local ok, res = call_llm(sess)
    if ok == nil then return end
    if not ok and llm.is_error(res) and res.kind == 'context_overflow' and try_compact(sess, 'overflow') then
      ok, res = call_llm(sess)
      if ok == nil then return end
    end
    if not ok then return emit_error(sess, res) end

    local tool_calls, stream_err = {}, nil
    for _, ev in ipairs(res or {}) do
      if ev.type == 'tool_call' then
        tool_calls[#tool_calls + 1] = ev
      elseif ev.type == 'error' then
        stream_err = ev
      end
    end

    if stream_err then
      for _, call in ipairs(tool_calls) do
        sess:emit({
          type = 'tool_result',
          id = call.id,
          status = 'error',
          output = 'Skipped: ' .. tostring(stream_err.kind or 'error'),
        })
      end
      return
    end

    if #tool_calls == 0 then
      if not queue.drain_steer(sess) then return end
    else
      runner.run(sess, tool_calls)
    end
  end
end

--- Async queue-draining turn driver executed inside `sess.task`.
--- @async
--- @param sess otto.Session
function M.run(sess)
  local active_turn_start_ms --- @type integer?

  local ok, err = pcall(function()
    async.await(vim.schedule)
    while #sess.queue.steer + #sess.queue.follow_up > 0 do
      -- a steer the previous turn never drained starts the next one
      local item = table.remove(sess.queue.steer, 1) or table.remove(sess.queue.follow_up, 1)
      sess:emit({ type = 'queue', steer = sess.queue.steer, follow_up = sess.queue.follow_up })

      local turn_start_ms = vim.uv.now()
      if queue.dispatch(sess, item, 'follow_up') then
        active_turn_start_ms = turn_start_ms
        sess.turn_started_at = turn_start_ms
        run_steps(sess)
        active_turn_start_ms = nil
        sess.turn_started_at = nil
        sess:emit({ type = 'turn_end', status = 'done', duration_ms = vim.uv.now() - turn_start_ms })
      end
    end
  end)

  sess.turn_started_at = nil
  if sess._closed then return end

  if not ok then
    for _, call in ipairs(sess:running_calls()) do
      sess:emit({ type = 'tool_result', id = call.id, status = 'error', output = 'Aborted' })
    end
    if not util.is_closing(err) then sess:emit({ type = 'error', message = tostring(err) }) end
    if active_turn_start_ms then
      sess:emit({ type = 'turn_end', status = 'aborted', duration_ms = vim.uv.now() - active_turn_start_ms })
    end
  end

  sess.task = nil
  -- items enqueued while the task unwound need a new loop
  if #sess.queue.steer + #sess.queue.follow_up > 0 then return sess:_start_loop() end
  sess:emit({ type = 'status', status = next(sess.background_tasks) ~= nil and 'waiting' or 'idle' })
end

return M
