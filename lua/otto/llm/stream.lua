--- Shared LLM stream accumulator producing finalized `otto.store.Event`s and ephemeral `delta`s.

local util = require('otto.util')

local USAGE_FIELDS = { 'input', 'output', 'cache_read', 'cache_write', 'cost' }

--- @class otto.llm.Stream
--- @field private _on_event? fun(ev: otto.llm.Event)
--- @field private _on_tool_start? fun()
--- @field private _events otto.store.Event[]
--- @field private _has_emitted boolean
--- @field private _pending_event? { type: 'thinking' | 'assistant', chunks: string[], started_ms?: integer, raw?: table }
--- @field private _tool_calls { id: string, name: string, chunks?: string[], args?: table, raw?: table }[]
--- @field private _tool_calls_by_key table<any, { id: string, name: string, chunks?: string[], args?: table, raw?: table }>
--- @field private _usage? { input?: integer, output?: integer, cache_read?: integer, cache_write?: integer, cost?: number }
local Stream = {}
Stream.__index = Stream

--- @param on_event? fun(ev: otto.llm.Event)
--- @param opts? { on_tool_start?: fun() }
--- @return otto.llm.Stream
function Stream.new(on_event, opts)
  return setmetatable({
    _on_event = on_event,
    _on_tool_start = opts and opts.on_tool_start or nil,
    _events = {},
    _has_emitted = false,
    _pending_event = nil,
    _tool_calls = {},
    _tool_calls_by_key = {},
    _usage = nil,
  }, Stream)
end

--- @return boolean
function Stream:has_emitted() return self._has_emitted end

--- @param ev otto.llm.Event
function Stream:_emit(ev)
  self._has_emitted = true
  if ev.type ~= 'delta' then
    ev.at = util.epoch_ms()
    self._events[#self._events + 1] = ev --[[@as otto.store.Event]]
  end
  if self._on_event then self._on_event(ev) end
end

function Stream:_flush_event()
  local pending = self._pending_event
  if not pending then return end
  self._pending_event = nil
  local text = #pending.chunks > 0 and table.concat(pending.chunks) or nil
  if text == nil and pending.raw == nil then return end
  self:_emit({
    type = pending.type,
    text = text,
    duration_ms = pending.started_ms and (vim.uv.now() - pending.started_ms) or nil,
    raw = pending.raw,
  })
end

function Stream:_append_delta(kind, delta)
  if not delta or delta == '' then return end
  if self._pending_event and self._pending_event.type ~= kind then self:_flush_event() end
  if not self._pending_event then
    self._pending_event = { type = kind, chunks = {}, started_ms = kind == 'thinking' and vim.uv.now() or nil }
  end
  self._pending_event.chunks[#self._pending_event.chunks + 1] = delta
  self:_emit({ type = 'delta', kind = kind, text = delta })
end

--- Append thinking text delta.
--- @param delta string
function Stream:thinking(delta) self:_append_delta('thinking', delta) end

--- Attach optional provider `raw` metadata and flush the thinking event (or emit a standalone `raw`-only event).
--- @param raw? table
function Stream:thinking_end(raw)
  if self._pending_event and self._pending_event.type ~= 'thinking' then self:_flush_event() end
  if self._pending_event then
    if raw ~= nil then self._pending_event.raw = raw end
    self:_flush_event()
  elseif raw ~= nil then
    self:_emit({ type = 'thinking', raw = raw })
  end
end

--- Append assistant text delta.
--- @param delta string
function Stream:text(delta) self:_append_delta('assistant', delta) end

--- Open a streamed tool call keyed by provider index/id.
--- @param key any
--- @param id string
--- @param name string
--- @param raw? table
function Stream:tool_start(key, id, name, raw)
  self:_flush_event()
  local call = self._tool_calls_by_key[key]
  if not call then
    call = { id = id, name = name, chunks = {}, raw = raw }
    self._tool_calls_by_key[key] = call
    self._tool_calls[#self._tool_calls + 1] = call
    if self._on_tool_start then self._on_tool_start() end
  else
    if id and id ~= '' then call.id = id end
    if name and name ~= '' then call.name = name end
    if raw ~= nil then call.raw = raw end
  end
end

--- Append raw JSON argument fragment to a keyed tool call.
--- @param key any
--- @param json_chunk string
function Stream:tool_delta(key, json_chunk)
  local call = self._tool_calls_by_key[key]
  if not call or not call.chunks or not json_chunk or json_chunk == '' then return end
  call.chunks[#call.chunks + 1] = json_chunk
end

--- Queue a complete tool call for emission at `finish()` (dropped on `max_tokens`/`refusal`/`abort`).
--- @param id string
--- @param name string
--- @param args table
--- @param raw? table
function Stream:tool_call(id, name, args, raw)
  self:_flush_event()
  self._tool_calls[#self._tool_calls + 1] = {
    id = id,
    name = name,
    args = type(args) == 'table' and args or {},
    raw = raw,
  }
  if self._on_tool_start then self._on_tool_start() end
end

--- Merge partial usage counters.
--- @param u { input?: integer, output?: integer, cache_read?: integer, cache_write?: integer, cost?: number }
function Stream:usage(u)
  if type(u) ~= 'table' then return end
  for _, k in ipairs(USAGE_FIELDS) do
    local v = tonumber(u[k])
    if v ~= nil then
      self._usage = self._usage or {}
      self._usage[k] = v
    end
  end
end

--- @param model? otto.Model
function Stream:_emit_usage(model)
  local usage = self._usage
  if not usage then return end
  self._usage = nil
  usage.type = 'usage'
  usage.input = usage.input or 0
  usage.output = usage.output or 0
  if usage.cost == nil and model and model.pricing then
    local pricing = model.pricing
    usage.cost = (
      usage.input * (pricing.input or 0)
      + usage.output * (pricing.output or 0)
      + (usage.cache_read or 0) * (pricing.cache_read or 0)
      + (usage.cache_write or 0) * (pricing.cache_write or 0)
    ) / 1e6
  end
  self:_emit(usage)
end

local function decode_tool_args(call)
  if call.args then return call.args end
  local raw_json = table.concat(call.chunks or {})
  if vim.trim(raw_json) == '' then return {} end
  local decoded = util.json_decode(raw_json)
  if decoded then return decoded end
  return nil, ('malformed JSON arguments for tool %q'):format(call.name)
end

--- Return a non-mutating preview of finalized response events (or `nil` if any tool call has malformed JSON).
--- @return otto.store.Event[]?
function Stream:snapshot()
  local out = vim.list_slice(self._events)
  local pending = self._pending_event
  if pending then
    local text = #pending.chunks > 0 and table.concat(pending.chunks) or nil
    if text ~= nil or pending.raw ~= nil then
      out[#out + 1] = { type = pending.type, text = text, raw = pending.raw }
    end
  end
  for _, call in ipairs(self._tool_calls) do
    local args = decode_tool_args(call)
    if not args then return nil end
    out[#out + 1] = { type = 'tool_call', id = call.id, name = call.name, args = args, raw = call.raw }
  end
  return out
end

--- Finalize stream on normal completion (or `max_tokens` / `refusal`).
--- @param err_kind? 'max_tokens' | 'refusal'
--- @param model? otto.Model
--- @return otto.store.Event[]
function Stream:finish(err_kind, model)
  local args_err --- @type string?
  if not err_kind then
    self:_flush_event()
    for _, call in ipairs(self._tool_calls) do
      local args, err = decode_tool_args(call)
      if args then
        self:_emit({ type = 'tool_call', id = call.id, name = call.name, args = args, raw = call.raw })
      else
        args_err = err
      end
    end
  end

  self:abort(model)

  if err_kind or args_err then
    self:_emit({
      type = 'error',
      kind = err_kind or 'invalid_request',
      message = err_kind == 'max_tokens' and 'Response truncated: max output tokens reached'
        or err_kind == 'refusal' and 'Response refused by model'
        or args_err,
    })
  end

  return self._events
end

--- Flush pending thinking/assistant/usage events on cancellation or mid-stream error, dropping buffered tool calls.
--- @param model? otto.Model
--- @return otto.store.Event[]
function Stream:abort(model)
  self:_flush_event()
  self._tool_calls, self._tool_calls_by_key = {}, {}
  self:_emit_usage(model)
  return self._events
end

return Stream
