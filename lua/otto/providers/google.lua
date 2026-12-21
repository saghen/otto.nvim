--- Google Gemini API protocol factory (`POST /v1beta/models/<id>:streamGenerateContent?alt=sse`).

local providers = require('otto.providers')

local THINKING_BUDGETS = { low = 1024, medium = 8192, high = 24576 }
local REFUSAL_REASONS = { SAFETY = true, RECITATION = true, BLOCKLIST = true, PROHIBITED_CONTENT = true }

local function encode_contents(events)
  local contents, call_names = {}, {}
  local function append_part(role, part)
    local last = contents[#contents]
    if last and last.role == role then
      last.parts[#last.parts + 1] = part
    else
      contents[#contents + 1] = { role = role, parts = { part } }
    end
  end

  for _, ev in ipairs(events) do
    if ev.type == 'user' then
      append_part('user', { text = ev.text })
    elseif ev.type == 'thinking' then
      local part = { thought = true, text = ev.text or '' }
      if type(ev.raw) == 'table' and type(ev.raw.thoughtSignature) == 'string' then
        part.thoughtSignature = ev.raw.thoughtSignature
      end
      append_part('model', part)
    elseif ev.type == 'assistant' then
      append_part('model', { text = ev.text })
    elseif ev.type == 'tool_call' then
      call_names[ev.id] = ev.name
      local part = { functionCall = { id = ev.id, name = ev.name, args = providers.json_object(ev.args) } }
      if type(ev.raw) == 'table' and type(ev.raw.thoughtSignature) == 'string' then
        part.thoughtSignature = ev.raw.thoughtSignature
      end
      append_part('model', part)
    elseif ev.type == 'tool_result' then
      append_part('user', {
        functionResponse = {
          id = ev.id,
          name = call_names[ev.id] or ev.id,
          response = ev.status == 'error' and { error = ev.output or 'error' } or { output = ev.output or '' },
        },
      })
    end
  end
  return contents
end

local function uses_thinking_budget(model)
  local id = type(model) == 'table' and type(model.id) == 'string' and model.id:lower() or ''
  return id:find('gemini%-2%.5') ~= nil
end

local function build_body(req, model)
  local body = { contents = encode_contents(req.events or {}) }
  local segments = providers.system_segments(req)
  if segments then
    local parts = {}
    for _, seg in ipairs(segments) do
      parts[#parts + 1] = { text = seg }
    end
    body.systemInstruction = { parts = parts }
  end
  if req.tools and #req.tools > 0 then
    local declarations = {}
    for _, tool in ipairs(req.tools) do
      declarations[#declarations + 1] =
        { name = tool.name, description = tool.description, parameters = providers.json_object(tool.parameters) }
    end
    body.tools = { { functionDeclarations = declarations } }
  end
  local gen_config = {}
  if req.max_tokens ~= nil then gen_config.maxOutputTokens = req.max_tokens end
  if req.temperature ~= nil then gen_config.temperature = req.temperature end
  if req.effort then
    if uses_thinking_budget(model) then
      gen_config.thinkingConfig = { includeThoughts = true, thinkingBudget = THINKING_BUDGETS[req.effort] or 8192 }
    else
      gen_config.thinkingConfig = { includeThoughts = true, thinkingLevel = req.effort:upper() }
    end
  end
  if next(gen_config) ~= nil then body.generationConfig = gen_config end
  return body
end

return providers.protocol({
  base_url = 'https://generativelanguage.googleapis.com',
  path = function(model) return ('/v1beta/models/%s:streamGenerateContent?alt=sse'):format(model.id) end,
  auth = 'x-goog-api-key',
  build_body = build_body,
  on_sse = function(stream, _, payload, _, state)
    if type(payload.usageMetadata) == 'table' then
      local usage = payload.usageMetadata
      local output_tokens = (tonumber(usage.candidatesTokenCount) or 0) + (tonumber(usage.thoughtsTokenCount) or 0)
      providers.emit_usage_from_total(stream, usage.promptTokenCount, output_tokens, usage.cachedContentTokenCount)
    end

    local candidate = type(payload.candidates) == 'table' and payload.candidates[1] or nil
    if type(candidate) ~= 'table' then return end

    local parts = type(candidate.content) == 'table'
        and type(candidate.content.parts) == 'table'
        and candidate.content.parts
      or nil
    if parts then
      for _, part in ipairs(parts) do
        local signature_raw = type(part.thoughtSignature) == 'string' and { thoughtSignature = part.thoughtSignature }
          or nil
        if part.thought then
          if type(part.text) == 'string' and part.text ~= '' then stream:thinking(part.text) end
          if signature_raw then stream:thinking_end(signature_raw) end
        elseif type(part.text) == 'string' and part.text ~= '' then
          stream:text(part.text)
        elseif type(part.functionCall) == 'table' then
          state.call_seq = (state.call_seq or 0) + 1
          local fn_call = part.functionCall
          local id = type(fn_call.id) == 'string' and fn_call.id ~= '' and fn_call.id or ('call_' .. state.call_seq)
          stream:tool_call(id, fn_call.name, type(fn_call.args) == 'table' and fn_call.args or {}, signature_raw)
        end
      end
    end

    if candidate.finishReason == 'MAX_TOKENS' then return 'max_tokens' end
    if REFUSAL_REASONS[candidate.finishReason] then return 'refusal' end
  end,
})
