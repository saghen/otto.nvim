--- Anthropic Messages API protocol factory (`POST /v1/messages`, SSE streaming).

local providers = require('otto.providers')

local OAUTH_BETA = 'oauth-2025-04-20'

local function encode_messages(events)
  local messages = {} --- @type table[]
  local function append_block(role, block)
    local last = messages[#messages]
    if last and last.role == role then
      last.content[#last.content + 1] = block
    else
      messages[#messages + 1] = { role = role, content = { block } }
    end
  end

  for _, ev in ipairs(events) do
    if ev.type == 'user' then
      append_block('user', { type = 'text', text = ev.text })
    elseif ev.type == 'thinking' then
      local raw = ev.raw
      if raw and type(raw.redacted) == 'string' then
        append_block('assistant', { type = 'redacted_thinking', data = raw.redacted })
      elseif raw and type(raw.signature) == 'string' then
        append_block('assistant', { type = 'thinking', thinking = ev.text or '', signature = raw.signature })
      elseif ev.text and ev.text ~= '' then
        append_block('assistant', { type = 'text', text = '<thinking>\n' .. ev.text .. '\n</thinking>' })
      end
    elseif ev.type == 'assistant' then
      append_block('assistant', { type = 'text', text = ev.text })
    elseif ev.type == 'tool_call' then
      append_block(
        'assistant',
        { type = 'tool_use', id = ev.id, name = ev.name, input = providers.json_object(ev.args) }
      )
    elseif ev.type == 'tool_result' then
      append_block('user', {
        type = 'tool_result',
        tool_use_id = ev.id,
        content = ev.output or '',
        is_error = ev.status == 'error' or nil,
      })
    end
  end
  return messages
end

local function build_body(req, model)
  local body = {
    model = model.id,
    max_tokens = req.max_tokens or model.max_output or 8192,
    messages = encode_messages(req.events or {}),
    stream = true,
  }
  -- breakpoint on the newest block so each step reads the prior conversation from cache
  local last_message = body.messages[#body.messages]
  if last_message then last_message.content[#last_message.content].cache_control = { type = 'ephemeral' } end
  local segments = providers.system_segments(req)
  if segments then
    local system_blocks = {}
    for _, seg in ipairs(segments) do
      system_blocks[#system_blocks + 1] = { type = 'text', text = seg }
    end
    system_blocks[#system_blocks].cache_control = { type = 'ephemeral' }
    body.system = system_blocks
  end
  if req.tools and #req.tools > 0 then
    local tools = {}
    for _, tool in ipairs(req.tools) do
      tools[#tools + 1] =
        { name = tool.name, description = tool.description, input_schema = providers.json_object(tool.parameters) }
    end
    tools[#tools].cache_control = { type = 'ephemeral' }
    body.tools = tools
  end
  if req.effort then
    body.thinking = { type = 'adaptive', display = 'summarized' }
    body.output_config = { effort = req.effort }
  elseif req.temperature ~= nil then
    body.temperature = req.temperature
  end
  return body
end

local function apply_auth(headers, cred)
  if cred.type == 'api_key' and cred.token then
    headers['x-api-key'] = cred.token
  elseif cred.type == 'oauth' and cred.token then
    headers['Authorization'] = 'Bearer ' .. cred.token
    local existing = headers['anthropic-beta']
    headers['anthropic-beta'] = existing and (existing .. ',' .. OAUTH_BETA) or OAUTH_BETA
  end
end

local function emit_usage(stream, usage)
  stream:usage({
    input = usage.input_tokens,
    output = usage.output_tokens,
    cache_read = usage.cache_read_input_tokens,
    cache_write = usage.cache_creation_input_tokens,
  })
end

return providers.protocol({
  base_url = 'https://api.anthropic.com',
  path = '/v1/messages',
  headers = { ['anthropic-version'] = '2023-06-01' },
  auth = apply_auth,
  build_body = build_body,
  on_sse = function(stream, sse_event, payload, _, sig_chunks)
    local event_type = sse_event or payload.type
    if
      event_type == 'message_start'
      and type(payload.message) == 'table'
      and type(payload.message.usage) == 'table'
    then
      emit_usage(stream, payload.message.usage)
    elseif event_type == 'content_block_start' and type(payload.content_block) == 'table' then
      local block = payload.content_block
      if block.type == 'tool_use' then
        stream:tool_start(payload.index, block.id, block.name)
      elseif block.type == 'redacted_thinking' and type(block.data) == 'string' then
        stream:thinking_end({ redacted = block.data })
      elseif block.type == 'thinking' then
        sig_chunks[payload.index] = {}
        if type(block.thinking) == 'string' and block.thinking ~= '' then stream:thinking(block.thinking) end
      end
    elseif event_type == 'content_block_delta' and type(payload.delta) == 'table' then
      local delta = payload.delta
      if delta.type == 'thinking_delta' and type(delta.thinking) == 'string' then
        stream:thinking(delta.thinking)
      elseif delta.type == 'signature_delta' and type(delta.signature) == 'string' then
        sig_chunks[payload.index] = sig_chunks[payload.index] or {}
        sig_chunks[payload.index][#sig_chunks[payload.index] + 1] = delta.signature
      elseif delta.type == 'text_delta' and type(delta.text) == 'string' then
        stream:text(delta.text)
      elseif delta.type == 'input_json_delta' and type(delta.partial_json) == 'string' then
        stream:tool_delta(payload.index, delta.partial_json)
      end
    elseif event_type == 'content_block_stop' and sig_chunks[payload.index] then
      local thinking_raw = #sig_chunks[payload.index] > 0 and { signature = table.concat(sig_chunks[payload.index]) }
        or nil
      sig_chunks[payload.index] = nil
      stream:thinking_end(thinking_raw)
    elseif event_type == 'message_delta' then
      if type(payload.usage) == 'table' then emit_usage(stream, payload.usage) end
      local stop_reason = type(payload.delta) == 'table' and payload.delta.stop_reason or nil
      if stop_reason == 'max_tokens' or stop_reason == 'refusal' then return stop_reason end
    end
  end,
})
