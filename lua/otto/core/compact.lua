--- Context compaction engine: pure `compact.prepare` split + LLM summarizer execution.

local config = require('otto.config')
local context = require('otto.core.context')
local llm = require('otto.llm')
local util = require('otto.util')

--- @class otto.compact.Opts
--- @field instructions? string
--- @field keep_tokens? integer
--- @field model? string
--- @field mode? otto.session.QueueMode
--- @field reason? 'manual' | 'auto' | 'overflow'

--- @class otto.compact.Prepared
--- @field events otto.store.Event[]
--- @field prev_summary? string
--- @field first_kept integer
--- @field before integer

local M = {}

local SUMMARY_SYSTEM_PROMPT =
  [[You are compacting an ongoing coding agent conversation into a concise, accurate handoff summary.
Preserve:
- User goals, constraints, and decisions made
- Exact file paths, symbols, commands, and errors encountered
- Current progress, edits applied, and remaining open tasks
Be terse and factual. Output only the summary.]]

--- @param ev otto.store.Event
--- @return boolean
local function is_context_event(ev)
  local ev_type = ev.type
  return ev_type == 'user'
    or ev_type == 'thinking'
    or ev_type == 'assistant'
    or ev_type == 'tool_call'
    or ev_type == 'tool_result'
    or (ev_type == 'custom' and ev.text ~= nil)
end

--- Compute clean step-boundary indices within `events[slice_start .. #events]` where keeping from `idx`
--- never splits a `tool_call`/`tool_result` pair or starts mid-assistant step.
--- @param events otto.store.Event[]
--- @param slice_start integer
--- @return table<integer, true>
local function find_clean_boundaries(events, slice_start)
  local boundaries, pending_call_ids = {}, {}
  local in_assistant_step = false

  for i = slice_start, #events do
    local ev = events[i]
    local ev_type = ev.type
    if ev_type == 'user' or (ev_type == 'custom' and ev.text ~= nil) then
      boundaries[i] = true
      pending_call_ids, in_assistant_step = {}, false
    elseif ev_type == 'thinking' or ev_type == 'assistant' or ev_type == 'tool_call' then
      if next(pending_call_ids) == nil and not in_assistant_step then boundaries[i] = true end
      in_assistant_step = true
      if ev_type == 'tool_call' then pending_call_ids[ev.id] = true end
    elseif ev_type == 'tool_result' then
      in_assistant_step = false
      pending_call_ids[ev.id] = nil
    end
  end

  return boundaries
end

--- Pure compaction planner: computes the summarizable slice and `first_kept` index.
--- @param events otto.store.Event[]
--- @param opts? otto.compact.Opts
--- @return otto.compact.Prepared?
function M.prepare(events, opts)
  if #events == 0 then return nil end

  local last_compaction_idx --- @type integer?
  for i = #events, 1, -1 do
    if events[i].type == 'compaction' then
      last_compaction_idx = i
      break
    end
  end

  local last_compaction = last_compaction_idx and events[last_compaction_idx] or nil
  local slice_start = last_compaction and (last_compaction.first_kept or (last_compaction_idx + 1)) or 1
  if slice_start > #events then return nil end

  local keep_tokens = opts and opts.keep_tokens or 0
  local first_kept = #events + 1

  if keep_tokens > 0 then
    local boundaries = find_clean_boundaries(events, slice_start)
    local chars = 0
    for i = #events, slice_start, -1 do
      local ev = events[i]
      if is_context_event(ev) then chars = chars + context.estimate_event_chars(ev) end
      if boundaries[i] then first_kept = i end
      if context.chars_to_tokens(chars) >= keep_tokens then break end
    end
  end

  local function collect_context_events(before_idx)
    local out = {} --- @type otto.store.Event[]
    for i = slice_start, before_idx - 1 do
      if is_context_event(events[i]) then out[#out + 1] = events[i] end
    end
    return out
  end

  local slice = collect_context_events(first_kept)
  if #slice == 0 and opts and opts.reason == 'overflow' and keep_tokens > 0 then
    first_kept = #events + 1
    slice = collect_context_events(first_kept)
  end
  if #slice == 0 then return nil end

  return {
    events = slice,
    prev_summary = last_compaction and last_compaction.summary or nil,
    first_kept = first_kept,
    before = context.estimate_tokens(context.build(events)),
  }
end

--- Render a slice of events into a plain-text transcript for the summarizer.
--- @param prepared otto.compact.Prepared
--- @param instructions? string
--- @return string
local function build_summary_prompt(prepared, instructions)
  local parts = {}
  if prepared.prev_summary then parts[#parts + 1] = '## Previous Summary\n' .. prepared.prev_summary end

  local lines = {}
  for _, ev in ipairs(prepared.events) do
    if ev.type == 'user' then
      lines[#lines + 1] = 'User: ' .. ev.text
    elseif ev.type == 'assistant' then
      lines[#lines + 1] = 'Assistant: ' .. ev.text
    elseif ev.type == 'tool_call' then
      local ok, encoded_args = pcall(vim.json.encode, ev.args or {})
      lines[#lines + 1] = ('Tool call %s: %s'):format(ev.name, ok and encoded_args or '{}')
    elseif ev.type == 'tool_result' then
      lines[#lines + 1] = ('Tool result (%s, %s): %s'):format(ev.id, ev.status, ev.output or '')
    elseif ev.type == 'custom' and ev.text then
      lines[#lines + 1] = ('Custom (%s): %s'):format(ev.kind, ev.text)
    end
  end
  parts[#parts + 1] = '## Conversation to Summarize\n' .. table.concat(lines, '\n\n')

  if instructions and vim.trim(instructions) ~= '' then
    parts[#parts + 1] = '## Additional Instructions\n' .. instructions
  end
  return table.concat(parts, '\n\n')
end

--- Compute the auto-compaction token threshold for `model` (if any).
--- @param model? otto.Model
--- @return integer?
function M.threshold(model)
  local reserve = config.compact.reserve_tokens or math.max(model and model.max_output or 0, 16384)
  local window_limit = model and model.context_window and (model.context_window - reserve) or nil
  local max_tokens = config.compact.max_tokens
  if max_tokens and window_limit then return math.min(max_tokens, window_limit) end
  return max_tokens or window_limit
end

--- Execute compaction against a live session.
--- @async
--- @param sess otto.Session
--- @param opts? otto.compact.Opts
function M.run(sess, opts)
  opts = opts or {}
  local prepared = M.prepare(sess.events, opts)
  if not prepared then return end

  local model_ref = opts.model or config.compact.model or (sess:model())
  if not model_ref then error('no model configured for compaction', 0) end

  local prev_status = sess.status
  sess:emit({ type = 'status', status = 'compacting' })

  util.finally(function()
    local now = util.epoch_ms()
    local response_events = llm.call({
      model = model_ref,
      system = { SUMMARY_SYSTEM_PROMPT },
      events = { { type = 'user', at = now, text = build_summary_prompt(prepared, opts.instructions) } },
    })

    local summary_chunks = {}
    for _, ev in ipairs(response_events) do
      if ev.type == 'assistant' and ev.text ~= '' then
        summary_chunks[#summary_chunks + 1] = ev.text
      elseif ev.type == 'usage' then
        sess:emit(ev)
      end
    end

    local summary = vim.trim(table.concat(summary_chunks, '\n'))
    if summary == '' then error('compaction produced an empty summary', 0) end

    local kept_chars = #summary
    for i = prepared.first_kept, #sess.events do
      local ev = sess.events[i]
      if is_context_event(ev) then kept_chars = kept_chars + context.estimate_event_chars(ev) end
    end

    sess:emit({
      type = 'compaction',
      summary = summary,
      instructions = opts.instructions,
      before = prepared.before,
      after = context.chars_to_tokens(kept_chars),
      first_kept = prepared.first_kept,
    })
  end, function() sess:emit({ type = 'status', status = prev_status }) end)
end

return M
