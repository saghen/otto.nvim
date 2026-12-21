--- Queue handler registry (`register`, `unregister`, `get`, `list`), built-ins, and dispatch helpers.

local compact = require('otto.core.compact')
local hooks = require('otto.core.hooks')
local util = require('otto.util')

--- @alias otto.session.QueueMode 'steer' | 'follow_up'

--- @class otto.session.QueueItem
--- @field type string
--- @field data? table

--- @class otto.session.Queue
--- @field steer otto.session.QueueItem[]
--- @field follow_up otto.session.QueueItem[]

--- @class otto.session.QueueCtx
--- @field session otto.Session
--- @field mode otto.session.QueueMode

--- @class otto.session.QueueHandler
--- @field type string
--- @field interrupt? boolean
--- @field execute async fun(self: otto.session.QueueHandler, data: table?, ctx: otto.session.QueueCtx): boolean?

local M = {}

local handlers = {} --- @type table<string, otto.session.QueueHandler>

--- Register a queue handler by `handler.type` (overwrites if present).
--- @param handler otto.session.QueueHandler
function M.register(handler)
  assert(type(handler) == 'table' and type(handler.type) == 'string', 'queue handler.type is required')
  assert(type(handler.execute) == 'function', 'queue handler.execute must be a function')
  handlers[handler.type] = handler
end

--- Remove a queue handler by type.
--- @param item_type string
function M.unregister(item_type) handlers[item_type] = nil end

--- Look up a queue handler by type.
--- @param item_type string
--- @return otto.session.QueueHandler?
function M.get(item_type) return handlers[item_type] end

--- List registered queue handlers sorted by `type`.
--- @return otto.session.QueueHandler[]
function M.list()
  local out = {} --- @type otto.session.QueueHandler[]
  for _, handler in pairs(handlers) do
    out[#out + 1] = handler
  end
  table.sort(out, function(a, b) return a.type < b.type end)
  return out
end

--- Check if any queued steer item should interrupt remaining tool calls (default `true`).
--- @param items otto.session.QueueItem[]
--- @return boolean
function M.should_interrupt(items)
  for _, item in ipairs(items) do
    local handler = handlers[item.type]
    if not handler or handler.interrupt ~= false then return true end
  end
  return false
end

--- Dispatch a single queue item through `on_queue` hooks and the queue handler registry.
--- @async
--- @param sess otto.Session
--- @param item otto.session.QueueItem
--- @param mode otto.session.QueueMode
--- @return boolean run_llm
function M.dispatch(sess, item, mode)
  local hook_run_llm = hooks.run('queue', sess, item, mode)
  if hook_run_llm ~= nil then return hook_run_llm end

  local handler = handlers[item.type]
  if not handler then
    sess:emit({ type = 'error', message = 'Unknown queue item: ' .. tostring(item.type) })
    return false
  end

  local ok, res = util.pcall(handler.execute, handler, item.data, { session = sess, mode = mode })
  if not ok then
    sess:emit({ type = 'error', message = tostring(res) })
    return false
  end
  return res == true
end

--- Drain `sess.queue.steer` in batch, returning whether any item requested an LLM step.
--- @async
--- @param sess otto.Session
--- @return boolean run_llm
function M.drain_steer(sess)
  local items = sess.queue.steer
  if #items == 0 then return false end
  sess.queue.steer = {}
  sess:emit({ type = 'queue', steer = sess.queue.steer, follow_up = sess.queue.follow_up })
  local run_llm = false
  for _, item in ipairs(items) do
    if M.dispatch(sess, item, 'steer') then run_llm = true end
  end
  return run_llm
end

--- Register built-in `prompt`, `compact`, and `wake` handlers.
function M.register_builtins()
  M.register({
    type = 'prompt',
    execute = function(_, data, ctx)
      local text = type(data) == 'table' and data.text or ''
      ctx.session:emit({ type = 'user', text = tostring(text) })
      return true
    end,
  })

  M.register({
    type = 'compact',
    interrupt = false,
    execute = function(_, data, ctx)
      local opts = type(data) == 'table' and vim.deepcopy(data) or {}
      if opts.reason == nil then opts.reason = 'manual' end
      compact.run(ctx.session, opts)
      return false
    end,
  })

  M.register({
    type = 'wake',
    execute = function(_, data, ctx)
      local event_idx = type(data) == 'table' and tonumber(data.event_idx) or 0
      return event_idx > (ctx.session._last_llm_event_idx or 0)
    end,
  })
end

M.register_builtins()

return M
