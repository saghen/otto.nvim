--- Session event bus (FIFO fast-event listener delivery) and `Otto*` User autocmd dispatch.

local util = require('otto.util')

--- @class otto.session.Bus
--- @field private _listeners fun(ev: otto.session.Event, event_idx?: integer)[]
--- @field private _pending { ev: otto.session.Event, idx?: integer }[]
--- @field private _scheduled boolean
--- @field private _closed boolean
local Bus = {}
Bus.__index = Bus

local M = {}

M.EPHEMERAL_TYPES = { delta = true, retry = true, status = true, queue = true }

M.EVENT_AUTOCMDS = {
  state = 'OttoState',
  user = 'OttoPrompt',
  thinking = 'OttoThinking',
  assistant = 'OttoAssistant',
  tool_call = 'OttoToolCall',
  tool_result = 'OttoToolResult',
  usage = 'OttoUsage',
  compaction = 'OttoCompaction',
  error = 'OttoError',
  turn_end = 'OttoTurnEnd',
  custom = 'OttoCustom',
}

--- Fire a scheduled `User` autocmd for root sessions that have finished startup.
--- @param sess otto.Session
--- @param pattern string
--- @param extra? table
function M.fire_autocmd(sess, pattern, extra)
  if sess.parent ~= nil or not sess._started then return end
  local data = vim.tbl_extend('force', { session_id = sess.id, cwd = sess:cwd() }, extra or {})
  vim.schedule(
    function() pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = pattern, modeline = false, data = data }) end
  )
end

--- @return otto.session.Bus
function M.new_bus()
  return setmetatable({
    _listeners = {},
    _pending = {},
    _scheduled = false,
    _closed = false,
  }, Bus)
end

function Bus:_deliver(ev, event_idx)
  if self._closed or #self._listeners == 0 then return end
  for _, fn in ipairs(vim.list_slice(self._listeners)) do
    pcall(fn, ev, event_idx)
  end
end

--- Deliver `ev` (with optional 1-based `event_idx`) to listeners, deferring off libuv fast-event callbacks in FIFO order.
--- @param ev otto.session.Event
--- @param event_idx? integer
function Bus:notify(ev, event_idx)
  if self._closed or #self._listeners == 0 then return end
  if not vim.in_fast_event() and #self._pending == 0 then return self:_deliver(ev, event_idx) end

  self._pending[#self._pending + 1] = { ev = ev, idx = event_idx }
  if not self._scheduled then
    self._scheduled = true
    vim.schedule(function()
      while #self._pending > 0 and not self._closed do
        local batch = self._pending
        self._pending = {}
        for i = 1, #batch do
          if self._closed then break end
          self:_deliver(batch[i].ev, batch[i].idx)
        end
      end
      self._scheduled = false
    end)
  end
end

--- @param on_event fun(ev: otto.session.Event, event_idx?: integer)
--- @return fun() unsubscribe
function Bus:subscribe(on_event)
  if self._closed then
    return function() end
  end
  self._listeners[#self._listeners + 1] = on_event
  return util.once(function()
    for i, fn in ipairs(self._listeners) do
      if fn == on_event then return table.remove(self._listeners, i) end
    end
  end)
end

function Bus:close()
  self._closed = true
  self._listeners, self._pending = {}, {}
end

return M
