--- Pure context fold (`context.build`) and token estimation (`context.estimate_tokens`).

local M = {}

--- Estimate serialized character length for a single event.
--- @param ev otto.store.Event
--- @return integer
function M.estimate_event_chars(ev)
  local ev_type = ev.type
  if ev_type == 'user' or ev_type == 'assistant' or ev_type == 'thinking' then
    return #(ev.text or '')
  elseif ev_type == 'tool_call' then
    local ok, encoded = pcall(vim.json.encode, ev.args or {})
    return #(ev.name or '') + (ok and #encoded or 0)
  elseif ev_type == 'tool_result' then
    return #(ev.output or '')
  elseif ev_type == 'compaction' then
    return #(ev.summary or '')
  elseif ev_type == 'custom' then
    return ev.text and #ev.text or 0
  end
  return 0
end

--- Convert character count to heuristic token estimate (`~chars * 1.1 / 4`).
--- @param chars integer
--- @return integer
function M.chars_to_tokens(chars) return math.floor((chars * 11 + 39) / 40) end

--- Heuristic token estimate (`~chars * 1.1 / 4`) for compaction budgeting.
--- @param events otto.store.Event[]
--- @param system? string[]
--- @return integer
function M.estimate_tokens(events, system)
  local chars = 0
  if system then
    for _, seg in ipairs(system) do
      chars = chars + #seg
    end
  end
  for _, ev in ipairs(events) do
    chars = chars + M.estimate_event_chars(ev)
  end
  return M.chars_to_tokens(chars)
end

--- @param ev otto.store.Event
--- @param tool_name? string
--- @return otto.store.Event
local function format_late_tool_result(ev, tool_name)
  local label = tool_name and ('%s (%s)'):format(tool_name, ev.id) or ev.id
  local header = ev.status == 'error' and ('[Tool result error: %s]'):format(label)
    or ('[Tool result: %s]'):format(label)
  local body = ev.output and ev.output ~= '' and ('\n' .. ev.output) or ''
  return { type = 'user', at = ev.at, text = header .. body }
end

--- Pure fold from full session log to LLM-ready event list (never mutates `events`).
--- @param events otto.store.Event[]
--- @return otto.store.Event[]
function M.build(events)
  local out = {} --- @type otto.store.Event[]
  if #events == 0 then return out end

  local last_compaction_idx --- @type integer?
  for i = #events, 1, -1 do
    if events[i].type == 'compaction' then
      last_compaction_idx = i
      break
    end
  end

  local tool_names_by_id --- @type table<string, string>?
  local function lookup_tool_name(id)
    if not tool_names_by_id then
      tool_names_by_id = {}
      for _, ev in ipairs(events) do
        if ev.type == 'tool_call' then tool_names_by_id[ev.id] = ev.name end
      end
    end
    return tool_names_by_id[id]
  end

  local last_compaction = last_compaction_idx and events[last_compaction_idx] or nil
  local start_idx = last_compaction and (last_compaction.first_kept or (last_compaction_idx + 1)) or 1

  -- Prepend last `state.model` marker strictly before `start_idx` for provider `raw` isolation.
  for i = math.min(start_idx - 1, #events), 1, -1 do
    local ev = events[i]
    if ev.type == 'state' and ev.model ~= nil then
      out[#out + 1] = { type = 'state', at = ev.at, model = ev.model }
      break
    end
  end

  if last_compaction then out[#out + 1] = { type = 'user', at = last_compaction.at, text = last_compaction.summary } end

  local pending_call_ids, is_pending_call, deferred_late_results = {}, {}, {}
  local in_assistant_step = false
  local last_timestamp = last_compaction and last_compaction.at or (events[start_idx] and events[start_idx].at or 0)

  local function flush_pending_calls()
    if #pending_call_ids > 0 then
      for _, id in ipairs(pending_call_ids) do
        if is_pending_call[id] then
          out[#out + 1] = {
            type = 'tool_result',
            at = last_timestamp,
            id = id,
            status = 'error',
            output = 'Interrupted',
          }
        end
      end
      pending_call_ids, is_pending_call = {}, {}
    end
    in_assistant_step = false
    if #deferred_late_results > 0 then
      vim.list_extend(out, deferred_late_results)
      deferred_late_results = {}
    end
  end

  for i = start_idx, #events do
    local ev = events[i]
    if type(ev.at) == 'number' then last_timestamp = ev.at end
    local ev_type = ev.type

    if ev_type == 'state' then
      if ev.model ~= nil then out[#out + 1] = { type = 'state', at = ev.at, model = ev.model } end
    elseif ev_type == 'user' then
      flush_pending_calls()
      out[#out + 1] = ev
    elseif ev_type == 'thinking' or ev_type == 'assistant' then
      -- calls still pending here belong to an earlier step
      if not in_assistant_step or next(is_pending_call) ~= nil then flush_pending_calls() end
      in_assistant_step = true
      -- thinking kept across a compaction is bound to the prefix the summary replaced
      if ev_type == 'assistant' or i > (last_compaction_idx or 0) then out[#out + 1] = ev end
    elseif ev_type == 'custom' and ev.text ~= nil then
      flush_pending_calls()
      out[#out + 1] = { type = 'user', at = ev.at, text = ev.text }
    elseif ev_type == 'tool_call' then
      if not in_assistant_step then flush_pending_calls() end
      in_assistant_step = true
      out[#out + 1] = ev
      if not is_pending_call[ev.id] then
        pending_call_ids[#pending_call_ids + 1] = ev.id
        is_pending_call[ev.id] = true
      end
    elseif ev_type == 'usage' or ev_type == 'turn_end' then
      in_assistant_step = false
      if next(is_pending_call) == nil then flush_pending_calls() end
    elseif ev_type == 'tool_result' then
      if is_pending_call[ev.id] then
        in_assistant_step = false
        is_pending_call[ev.id] = nil
        out[#out + 1] = ev
        if next(is_pending_call) == nil then flush_pending_calls() end
      else
        -- a late result logged mid-step waits for the step to end
        local target = (in_assistant_step or next(is_pending_call) ~= nil) and deferred_late_results or out
        target[#target + 1] = format_late_tool_result(ev, lookup_tool_name(ev.id))
      end
    end
  end

  flush_pending_calls()
  return out
end

return M
