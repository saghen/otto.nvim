--- Session queue container (`otto.session.Queue`), handler registry (`register`, `unregister`, `get`, `list`), built-ins, and dispatch helpers.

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
--- @field private _is_busy fun(): boolean
--- @field private _is_closed fun(): boolean
--- @field private _on_start fun()
--- @field private _on_change fun(ev: table)
local Queue = {}
Queue.__index = Queue

--- @class otto.session.QueueCtx
--- @field session otto.Session
--- @field mode otto.session.QueueMode

--- @class otto.session.QueueHandler
--- @field type string
--- @field interrupt? boolean
--- @field format? fun(data: table?): string | string[] | nil
--- @field execute async fun(self: otto.session.QueueHandler, data: table?, ctx: otto.session.QueueCtx): boolean?

local M = {}

local handlers = {} --- @type table<string, otto.session.QueueHandler>

--- Create a session-bound `otto.session.Queue`.
--- @param opts { is_busy: fun(): boolean, is_closed: fun(): boolean, on_start: fun(), on_change: fun(ev: table) }
--- @return otto.session.Queue
function M.new(opts)
  return setmetatable({
    steer = {},
    follow_up = {},
    _is_busy = opts.is_busy,
    _is_closed = opts.is_closed,
    _on_start = opts.on_start,
    _on_change = opts.on_change,
  }, Queue)
end

--- @param restored? otto.session.QueueItem[]
function Queue:_emit(restored)
  self._on_change({
    type = 'queue',
    steer = vim.list_slice(self.steer),
    follow_up = vim.list_slice(self.follow_up),
    restored = restored,
  })
end

--- Push `item` onto the queue (starts turn loop if idle, else appends to `steer` or `follow_up` and emits `queue`).
--- @param item otto.session.QueueItem
--- @param mode? otto.session.QueueMode
function Queue:push(item, mode)
  if self._is_closed() then return end
  local busy = self._is_busy()
  local target = (busy and mode == 'steer') and self.steer or self.follow_up
  target[#target + 1] = item
  if not busy then
    self._on_start()
  else
    self:_emit()
  end
end

--- Pop the newest matching item (`follow_up` first, then `steer`), emitting `queue` when removed.
--- @param filter? string | fun(item: otto.session.QueueItem): boolean
--- @return otto.session.QueueItem?
function Queue:pop(filter)
  local match = type(filter) == 'function' and filter
    or type(filter) == 'string' and function(item) return item.type == filter end
    or function() return true end

  for _, key in ipairs({ 'follow_up', 'steer' }) do
    local list = self[key]
    for i = #list, 1, -1 do
      if match(list[i]) then
        local item = table.remove(list, i)
        self:_emit()
        return item
      end
    end
  end
  return nil
end

--- Shift the next item (`steer[1]` or `follow_up[1]`), emitting `queue` when removed.
--- @return otto.session.QueueItem?
function Queue:shift()
  local item = table.remove(self.steer, 1) or table.remove(self.follow_up, 1)
  if item ~= nil then self:_emit() end
  return item
end

--- Empty and return queued items for `'steer'`, `'follow_up'`, or both (`mode == nil`), emitting `queue` if non-empty.
--- @param mode? otto.session.QueueMode
--- @param opts? { restore?: boolean }
--- @return otto.session.QueueItem[]
function Queue:drain(mode, opts)
  if mode == 'steer' or mode == 'follow_up' then
    local items = self[mode]
    if #items == 0 then return {} end
    self[mode] = {}
    self:_emit(opts and opts.restore and items or nil)
    return items
  end

  local items = {} --- @type otto.session.QueueItem[]
  vim.list_extend(items, self.steer)
  vim.list_extend(items, self.follow_up)
  self.steer, self.follow_up = {}, {}
  if #items > 0 then self:_emit(opts and opts.restore and items or nil) end
  return items
end

--- Replace `steer` and/or `follow_up` arrays and emit `queue`.
--- @param spec { steer?: otto.session.QueueItem[], follow_up?: otto.session.QueueItem[] }
function Queue:set(spec)
  if spec.steer ~= nil then self.steer = vim.deepcopy(spec.steer) end
  if spec.follow_up ~= nil then self.follow_up = vim.deepcopy(spec.follow_up) end
  self:_emit()
end

--- Whether the queue (or one bucket) has no items.
--- @param mode? otto.session.QueueMode
--- @return boolean
function Queue:is_empty(mode)
  if mode == 'steer' or mode == 'follow_up' then return #self[mode] == 0 end
  return #self.steer + #self.follow_up == 0
end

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

--- Format a queued item into display lines via its handler's `format` (empty list when hidden).
--- @param item otto.session.QueueItem
--- @return string[]
function M.format(item)
  local handler = handlers[item.type]
  if handler and handler.format ~= nil then
    local formatted = handler.format(item.data)
    if formatted == nil then return {} end
    if type(formatted) == 'table' then return formatted end
    return vim.split(tostring(formatted), '\n', { plain = true })
  end
  local label = type(item.data) == 'table' and type(item.data.label) == 'string' and item.data.label
    or ('[%s]'):format(tostring(item.type))
  return vim.split(label, '\n', { plain = true })
end

--- Drain `sess.queue.steer` in batch, returning whether any item requested an LLM step.
--- @async
--- @param sess otto.Session
--- @return boolean run_llm
function M.drain_steer(sess)
  local items = sess.queue:drain('steer')
  if #items == 0 then return false end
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
    format = function(data) return type(data) == 'table' and type(data.text) == 'string' and data.text or '' end,
    execute = function(_, data, ctx)
      local text = type(data) == 'table' and data.text or ''
      ctx.session:emit({ type = 'user', text = tostring(text) })
      return true
    end,
  })

  M.register({
    type = 'compact',
    interrupt = false,
    format = function(data)
      local inst = type(data) == 'table' and type(data.instructions) == 'string' and data.instructions
      return inst and inst ~= '' and ('[compact: %s]'):format(inst) or '[compact]'
    end,
    execute = function(_, data, ctx)
      local opts = type(data) == 'table' and vim.deepcopy(data) or {}
      if opts.reason == nil then opts.reason = 'manual' end
      compact.run(ctx.session, opts)
      return false
    end,
  })

  M.register({
    type = 'wake',
    format = function() return nil end,
    execute = function(_, data, ctx)
      local event_idx = type(data) == 'table' and tonumber(data.event_idx) or 0
      return event_idx > (ctx.session._last_llm_event_idx or 0)
    end,
  })
end

M.register_builtins()

return M
