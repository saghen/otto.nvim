--- Pure incremental event-log fold powering `otto.Session` derived getters (`O(1)` per append).

--- @class otto.session.Derived
--- @field event_count integer
--- @field cwd string
--- @field name? string
--- @field model? string
--- @field effort? string
--- @field system? string[]
--- @field tools? string[]
--- @field cost number
--- @field context_tokens? integer
--- @field open_call_ids table<string, boolean>
--- @field running_calls otto.store.Event[]

local M = {}

local function reset(state)
  state.event_count = 0
  state.cwd = ''
  state.name = nil
  state.model = nil
  state.effort = nil
  state.system = nil
  state.tools = nil
  state.cost = 0
  state.context_tokens = nil
  state.open_call_ids = {}
  state.running_calls = {}
  return state
end

--- @return otto.session.Derived
function M.new() return reset({}) end

--- Incrementally sync `state` against `events`, resetting automatically if `events` shrank.
--- @param state otto.session.Derived
--- @param events otto.store.Event[]
--- @return otto.session.Derived
function M.sync(state, events)
  local event_count = #events
  if state.event_count == event_count then return state end

  local start_idx = state.event_count + 1
  if event_count < state.event_count then
    reset(state)
    start_idx = 1
  end

  local new_calls, calls_changed = {}, false
  for i = start_idx, event_count do
    local ev = events[i]
    local ev_type = ev.type
    if ev_type == 'state' then
      state.cwd = ev.cwd or ''
      state.name = ev.name
      state.model, state.effort = ev.model, ev.effort
      state.system = ev.system
      state.tools = ev.tools
    elseif ev_type == 'usage' then
      if type(ev.cost) == 'number' then state.cost = state.cost + ev.cost end
      state.context_tokens = (ev.input or 0) + (ev.cache_read or 0) + (ev.cache_write or 0) + (ev.output or 0)
    elseif ev_type == 'compaction' then
      state.context_tokens = ev.after
    elseif ev_type == 'tool_call' and not state.open_call_ids[ev.id] then
      state.open_call_ids[ev.id] = true
      new_calls[#new_calls + 1] = ev
      calls_changed = true
    elseif ev_type == 'tool_result' and state.open_call_ids[ev.id] then
      state.open_call_ids[ev.id] = nil
      calls_changed = true
    end
  end

  if calls_changed then
    local running = {} --- @type otto.store.Event[]
    for _, ev in ipairs(state.running_calls) do
      if state.open_call_ids[ev.id] then running[#running + 1] = ev end
    end
    for _, ev in ipairs(new_calls) do
      if state.open_call_ids[ev.id] then running[#running + 1] = ev end
    end
    state.running_calls = running
  end

  state.event_count = event_count
  return state
end

return M
