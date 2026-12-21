--- OpenAI Responses API protocol factory (`POST /responses`, SSE streaming).

local providers = require('otto.providers')

local function encode_input(events)
  local items = {} --- @type table[]
  for _, ev in ipairs(events) do
    if ev.type == 'user' then
      items[#items + 1] = { type = 'message', role = 'user', content = { { type = 'input_text', text = ev.text } } }
    elseif ev.type == 'thinking' and type(ev.raw) == 'table' and ev.raw.type == 'reasoning' then
      items[#items + 1] = ev.raw
    elseif ev.type == 'assistant' then
      items[#items + 1] =
        { type = 'message', role = 'assistant', content = { { type = 'output_text', text = ev.text } } }
    elseif ev.type == 'tool_call' then
      items[#items + 1] = {
        type = 'function_call',
        call_id = ev.id,
        name = ev.name,
        arguments = vim.json.encode(providers.json_object(ev.args)),
      }
    elseif ev.type == 'tool_result' then
      items[#items + 1] = { type = 'function_call_output', call_id = ev.id, output = ev.output or '' }
    end
  end
  return items
end

local function build_body(req, model)
  local body = {
    model = model.id,
    input = encode_input(req.events or {}),
    store = false,
    stream = true,
  }
  local instructions = providers.join_system(req)
  if instructions then body.instructions = instructions end
  if req.tools and #req.tools > 0 then
    local tools = {}
    for _, tool in ipairs(req.tools) do
      tools[#tools + 1] = {
        type = 'function',
        name = tool.name,
        description = tool.description,
        parameters = providers.json_object(tool.parameters),
      }
    end
    body.tools = tools
  end
  if req.effort then
    body.reasoning = { effort = req.effort, summary = 'auto' }
    body.include = { 'reasoning.encrypted_content' }
  end
  if req.max_tokens ~= nil then body.max_output_tokens = req.max_tokens end
  if req.temperature ~= nil then body.temperature = req.temperature end
  return body
end

return providers.protocol({
  base_url = 'https://api.openai.com/v1',
  path = '/responses',
  build_body = build_body,
  on_sse = function(stream, sse_event, payload, raw)
    local event_type = sse_event or payload.type
    if event_type == 'response.failed' then
      local err_payload = type(payload.response) == 'table' and payload.response or payload
      error(providers.sse_error(err_payload, raw), 0)
    elseif event_type == 'response.reasoning_summary_text.delta' and type(payload.delta) == 'string' then
      stream:thinking(payload.delta)
    elseif event_type == 'response.output_text.delta' and type(payload.delta) == 'string' then
      stream:text(payload.delta)
    elseif event_type == 'response.output_text.refusal.delta' then
      return 'refusal'
    elseif
      event_type == 'response.output_item.added'
      and type(payload.item) == 'table'
      and payload.item.type == 'function_call'
    then
      stream:tool_start(
        payload.item.id or payload.output_index,
        payload.item.call_id or payload.item.id,
        payload.item.name
      )
    elseif event_type == 'response.function_call_arguments.delta' and type(payload.delta) == 'string' then
      stream:tool_delta(payload.item_id or payload.output_index, payload.delta)
    elseif
      event_type == 'response.output_item.done'
      and type(payload.item) == 'table'
      and payload.item.type == 'reasoning'
    then
      stream:thinking_end(payload.item)
    elseif
      (event_type == 'response.completed' or event_type == 'response.incomplete')
      and type(payload.response) == 'table'
    then
      local response = payload.response
      if type(response.usage) == 'table' then
        local cached = type(response.usage.input_tokens_details) == 'table'
            and response.usage.input_tokens_details.cached_tokens
          or nil
        providers.emit_usage_from_total(stream, response.usage.input_tokens, response.usage.output_tokens, cached)
      end
      local incomplete_reason = event_type == 'response.incomplete'
          and type(response.incomplete_details) == 'table'
          and response.incomplete_details.reason
        or nil
      if incomplete_reason == 'max_output_tokens' then return 'max_tokens' end
      if incomplete_reason == 'content_filter' then return 'refusal' end
    end
  end,
})
