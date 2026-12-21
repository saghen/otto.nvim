--- OpenAI Chat Completions API protocol factory (`POST /chat/completions`, SSE streaming).

local providers = require('otto.providers')

local function build_messages(req)
  local messages = {} --- @type table[]
  local system_prompt = providers.join_system(req)
  if system_prompt then messages[#messages + 1] = { role = 'system', content = system_prompt } end

  local function ensure_assistant_message()
    local last = messages[#messages]
    if last and last.role == 'assistant' then return last end
    last = { role = 'assistant' }
    messages[#messages + 1] = last
    return last
  end

  for _, ev in ipairs(req.events or {}) do
    if ev.type == 'user' then
      messages[#messages + 1] = { role = 'user', content = ev.text }
    elseif ev.type == 'assistant' then
      local assistant_msg = ensure_assistant_message()
      assistant_msg.content = (assistant_msg.content or '') .. ev.text
    elseif ev.type == 'tool_call' then
      local assistant_msg = ensure_assistant_message()
      assistant_msg.tool_calls = assistant_msg.tool_calls or {}
      assistant_msg.tool_calls[#assistant_msg.tool_calls + 1] = {
        id = ev.id,
        type = 'function',
        ['function'] = { name = ev.name, arguments = vim.json.encode(providers.json_object(ev.args)) },
      }
    elseif ev.type == 'tool_result' then
      messages[#messages + 1] = { role = 'tool', tool_call_id = ev.id, content = ev.output or '' }
    end
  end
  return messages
end

local function build_body(req, model)
  local body = {
    model = model.id,
    messages = build_messages(req),
    stream = true,
    stream_options = { include_usage = true },
  }
  if req.tools and #req.tools > 0 then
    local tools = {}
    for _, tool in ipairs(req.tools) do
      tools[#tools + 1] = {
        type = 'function',
        ['function'] = {
          name = tool.name,
          description = tool.description,
          parameters = providers.json_object(tool.parameters),
        },
      }
    end
    body.tools = tools
  end
  if req.effort then body.reasoning_effort = req.effort end
  if req.max_tokens ~= nil then body.max_tokens = req.max_tokens end
  if req.temperature ~= nil then body.temperature = req.temperature end
  return body
end

return providers.protocol({
  base_url = 'https://api.openai.com/v1',
  path = '/chat/completions',
  build_body = build_body,
  on_sse = function(stream, _, payload)
    if type(payload.usage) == 'table' then
      local usage = payload.usage
      local cached = type(usage.prompt_tokens_details) == 'table' and usage.prompt_tokens_details.cached_tokens or nil
      providers.emit_usage_from_total(stream, usage.prompt_tokens, usage.completion_tokens, cached, usage.cost)
    end

    local choice = type(payload.choices) == 'table' and payload.choices[1] or nil
    if type(choice) ~= 'table' then return end

    local err_kind
    local delta = type(choice.delta) == 'table' and choice.delta or nil
    if delta then
      local reasoning = type(delta.reasoning_content) == 'string' and delta.reasoning_content
        or type(delta.reasoning) == 'string' and delta.reasoning
        or nil
      if reasoning and reasoning ~= '' then stream:thinking(reasoning) end
      if type(delta.content) == 'string' and delta.content ~= '' then stream:text(delta.content) end
      if type(delta.refusal) == 'string' and delta.refusal ~= '' then err_kind = 'refusal' end
      if type(delta.tool_calls) == 'table' then
        for _, tc in ipairs(delta.tool_calls) do
          local idx = tc.index or 0
          local fn = type(tc['function']) == 'table' and tc['function'] or {}
          if tc.id or fn.name then stream:tool_start(idx, tc.id or '', fn.name or '') end
          if type(fn.arguments) == 'string' and fn.arguments ~= '' then stream:tool_delta(idx, fn.arguments) end
        end
      end
    end

    if choice.finish_reason == 'length' then return 'max_tokens' end
    if choice.finish_reason == 'content_filter' then return 'refusal' end
    return err_kind
  end,
})
