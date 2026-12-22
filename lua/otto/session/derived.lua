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
--- @field background_call_ids table<string, boolean>
--- @field background_calls otto.store.Event[]
--- @field calls_by_id table<string, otto.store.Event>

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
  state.background_call_ids = {}
  state.background_calls = {}
  state.calls_by_id = {}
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
  local new_bg, bg_changed = {}, false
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
      state.calls_by_id[ev.id] = ev
      new_calls[#new_calls + 1] = ev
      calls_changed = true
    elseif ev_type == 'tool_result' then
      if state.open_call_ids[ev.id] then
        state.open_call_ids[ev.id] = nil
        calls_changed = true
        if ev.status == 'background' and state.calls_by_id[ev.id] and not state.background_call_ids[ev.id] then
          state.background_call_ids[ev.id] = true
          new_bg[#new_bg + 1] = state.calls_by_id[ev.id]
          bg_changed = true
        else
          state.calls_by_id[ev.id] = nil
        end
      elseif state.background_call_ids[ev.id] and ev.status ~= 'background' then
        state.background_call_ids[ev.id] = nil
        state.calls_by_id[ev.id] = nil
        bg_changed = true
      end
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

  if bg_changed then
    local bg = {} --- @type otto.store.Event[]
    for _, ev in ipairs(state.background_calls) do
      if state.background_call_ids[ev.id] then bg[#bg + 1] = ev end
    end
    for _, ev in ipairs(new_bg) do
      if state.background_call_ids[ev.id] then bg[#bg + 1] = ev end
    end
    state.background_calls = bg
  end

  state.event_count = event_count
  return state
end

return M
