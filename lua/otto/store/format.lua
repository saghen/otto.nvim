--- Pure JSONL parsing, metadata folding, and crash-recovery synthesis (`version = 1`).

local util = require('otto.util')

--- @class otto.store.Header
--- @field type 'session'
--- @field version 1
--- @field id string
--- @field at integer
--- @field parent? { id: string, tool_call_id: string }
--- @field root_id? string

--- @class otto.store.Meta
--- @field version 1
--- @field id string
--- @field cwd string
--- @field name? string
--- @field model? string
--- @field prompt? string
--- @field message_count integer
--- @field cost number
--- @field at integer
--- @field updated_at integer
--- @field parent? { id: string, tool_call_id: string }

--- @class otto.store.Loaded
--- @field header otto.store.Header
--- @field events otto.store.Event[]
--- @field meta otto.store.Meta
--- @field package _recovered_turn_end? otto.store.Event

local M = {}

local TURN_EVENT_TYPES = { user = true, thinking = true, assistant = true, tool_call = true, tool_result = true }

--- Build a new `version = 1` session header.
--- @param id string
--- @param parent? { id: string, tool_call_id: string }
--- @param root_id? string
--- @return otto.store.Header
function M.new_header(id, parent, root_id)
  return { type = 'session', version = 1, id = id, at = util.epoch_ms(), parent = parent, root_id = root_id }
end

--- Split a JSONL payload into its validated `version = 1` header and remaining event body.
--- @param content string
--- @return otto.store.Header? header
--- @return string? body
function M.split_header(content)
  local newline_idx = content:find('\n', 1, true)
  local header = util.json_decode(newline_idx and content:sub(1, newline_idx - 1) or content)
  if not header or header.type ~= 'session' or header.version ~= 1 then return nil end
  return header, newline_idx and content:sub(newline_idx + 1) or ''
end

--- Iterate valid decoded `(event, raw_line)` pairs in a JSONL body string.
--- @param body string
--- @return fun(): otto.store.Event?, string?
function M.iter_events(body)
  local next_line = body:gmatch('[^\n]+')
  return function()
    for line in next_line do
      local ev = util.json_decode(line)
      if ev and type(ev.type) == 'string' then return ev, line end
    end
  end
end

--- @param header otto.store.Header
--- @return otto.store.Meta
function M.new_meta(header)
  return {
    version = 1,
    id = header.id,
    cwd = '',
    message_count = 0,
    cost = 0,
    at = header.at,
    updated_at = header.at,
    parent = header.parent,
  }
end

--- Fold one event into `meta`; returns `true` when `meta.json` should be rewritten.
--- @param meta otto.store.Meta
--- @param ev otto.store.Event
--- @return boolean
function M.fold_meta(meta, ev)
  if type(ev.at) == 'number' and ev.at > meta.updated_at then meta.updated_at = ev.at end
  local ev_type = ev.type
  if ev_type == 'state' then
    local cwd = type(ev.cwd) == 'string' and ev.cwd or ''
    local name = type(ev.name) == 'string' and ev.name or nil
    local model = type(ev.model) == 'string' and ev.model or nil
    local dirty = cwd ~= meta.cwd or name ~= meta.name or model ~= meta.model
    meta.cwd, meta.name, meta.model = cwd, name, model
    return dirty
  elseif ev_type == 'user' then
    if meta.prompt == nil and type(ev.text) == 'string' then meta.prompt = ev.text end
    meta.message_count = meta.message_count + 1
    return true
  elseif ev_type == 'assistant' then
    meta.message_count = meta.message_count + 1
    return true
  elseif ev_type == 'usage' then
    if type(ev.cost) == 'number' then meta.cost = meta.cost + ev.cost end
    return true
  end
  return ev_type == 'turn_end'
end

--- Decode a session JSONL payload into `otto.store.Loaded`, synthesizing a crash-recovery `turn_end` if needed.
--- @param content string
--- @return otto.store.Loaded?
function M.parse_session(content)
  local header, body = M.split_header(content)
  if not header or not body then return nil end

  local events, meta = {}, M.new_meta(header)
  local last_at, turn_start_at = header.at, nil
  for ev in M.iter_events(body) do
    events[#events + 1] = ev
    M.fold_meta(meta, ev)
    if type(ev.at) == 'number' then last_at = ev.at end
    if TURN_EVENT_TYPES[ev.type] then
      turn_start_at = turn_start_at or last_at
    elseif ev.type == 'turn_end' then
      turn_start_at = nil
    end
  end

  local recovered_turn_end
  if turn_start_at ~= nil then
    recovered_turn_end = {
      type = 'turn_end',
      status = 'aborted',
      duration_ms = math.max(0, last_at - turn_start_at),
      at = last_at,
    }
    events[#events + 1] = recovered_turn_end
    M.fold_meta(meta, recovered_turn_end)
  end

  return { header = header, events = events, meta = meta, _recovered_turn_end = recovered_turn_end }
end

return M
