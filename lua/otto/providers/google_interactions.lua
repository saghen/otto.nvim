--- Google Interactions API protocol factory (`POST /v1beta/interactions:createPerUserQuota`, SSE streaming).

local http = require('otto.http')
local providers = require('otto.providers')
local util = require('otto.util')

local SKIP_THOUGHT_SIGNATURE = 'skip_thought_signature_validator'
local UPGRADE_URL = 'https://ai.dev/ultra'
local GUIDE_URL = 'https://ai.dev/connect'
local SIGN_IN_AGAIN = 'Run /login to sign in again.'
local MIN_RESET_SECONDS = 300
local MAX_CHAIN_ENTRIES = 64

local function encode_input(events)
  local steps, call_names, signed = {}, {}, false
  for _, ev in ipairs(events) do
    if ev.type == 'user' then
      signed = false
      steps[#steps + 1] = { type = 'user_input', content = { { type = 'text', text = ev.text } } }
    elseif ev.type == 'thinking' then
      local sig = type(ev.raw) == 'table'
          and (type(ev.raw.signature) == 'string' and ev.raw.signature or type(ev.raw.thoughtSignature) == 'string' and ev.raw.thoughtSignature)
        or nil
      local has_text = type(ev.text) == 'string' and vim.trim(ev.text) ~= ''
      if sig or has_text then
        if sig then signed = true end
        local step = { type = 'thought' }
        if sig then step.signature = sig end
        if has_text then step.summary = { { type = 'text', text = ev.text } } end
        steps[#steps + 1] = step
      end
    elseif ev.type == 'assistant' then
      if type(ev.text) == 'string' and ev.text ~= '' then
        local text_part = { type = 'text', text = ev.text }
        local prev = steps[#steps]
        if prev and prev.type == 'model_output' then
          prev.content[#prev.content + 1] = text_part
        else
          steps[#steps + 1] = { type = 'model_output', content = { text_part } }
        end
      end
    elseif ev.type == 'tool_call' then
      call_names[ev.id] = ev.name
      if not signed then
        steps[#steps + 1] = { type = 'thought', signature = SKIP_THOUGHT_SIGNATURE }
        signed = true
      end
      steps[#steps + 1] = {
        type = 'function_call',
        id = ev.id,
        name = ev.name,
        arguments = providers.json_object(ev.args),
      }
    elseif ev.type == 'tool_result' then
      signed = false
      steps[#steps + 1] = {
        type = 'function_result',
        call_id = ev.id,
        name = call_names[ev.id] or ev.id,
        result = ev.output or '',
        is_error = ev.status == 'error' or nil,
      }
    end
  end
  return steps
end

local function build_body(req, model)
  local body = {
    model = model.id,
    store = true,
    stream = true,
  }
  local instruction = providers.join_system(req)
  if instruction then body.system_instruction = instruction end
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
  local gen_config = {}
  if req.effort then
    gen_config.thinking_level = req.effort:lower()
    gen_config.thinking_summaries = 'auto'
  end
  if req.max_tokens ~= nil then gen_config.max_output_tokens = req.max_tokens end
  if req.temperature ~= nil then gen_config.temperature = req.temperature end
  if next(gen_config) ~= nil then body.generation_config = gen_config end
  return body
end

local function advance_hash(prev_hash, step) return vim.fn.sha256(prev_hash .. '\0' .. util.json_encode_canonical(step)) end

local function format_reset_duration(seconds)
  local total_min = math.ceil(seconds / 60)
  local days = math.floor(total_min / 1440)
  local hours = math.floor((total_min % 1440) / 60)
  local mins = total_min % 60
  if days > 0 then return ('%dd %dh'):format(days, hours) end
  return hours > 0 and ('%dh %dm'):format(hours, mins) or ('%dm'):format(mins)
end

local function parse_error_body(raw_body)
  local trimmed = vim.trim(raw_body or '')
  local json_str = trimmed
  if not trimmed:match('^[%[{]') then
    for line in trimmed:gmatch('[^\r\n]+') do
      local data = line:match('^data:%s*(.+)$')
      if data then
        json_str = vim.trim(data)
        break
      end
    end
  end
  local decoded = util.json_decode(json_str)
  if not decoded then return { message = trimmed } end
  local first = type(decoded[1]) == 'table' and decoded[1] or decoded
  local err = type(first.error) == 'table' and first.error or nil
  if not err or type(err.message) ~= 'string' then return { message = trimmed } end
  local reason, quota = nil, nil
  if type(err.details) == 'table' then
    for _, detail in ipairs(err.details) do
      if type(detail) == 'table' and type(detail['@type']) == 'string' then
        if detail['@type']:sub(-20) == 'google.rpc.ErrorInfo' and type(detail.reason) == 'string' then
          reason = detail.reason
        elseif detail['@type']:sub(-23) == 'google.rpc.QuotaFailure' and type(detail.violations) == 'table' then
          for _, v in ipairs(detail.violations) do
            if type(v) == 'table' then
              local qid = type(v.quotaId) == 'string' and v.quotaId or ''
              local is_allowance = qid:find('Month', 1, true) ~= nil
                or qid:find('Per30Days', 1, true) ~= nil
                or qid:find('Week', 1, true) ~= nil
                or qid:find('PerDay', 1, true) ~= nil
              local limit = tonumber(v.quotaValue)
              if is_allowance or not quota then quota = { allowance = is_allowance, limit = limit } end
              if is_allowance then break end
            end
          end
        end
      end
    end
  end
  return { message = err.message, reason = reason, quota = quota }
end

local function classify_http_error(res, model)
  local status = res.status or 0
  local info = parse_error_body(res.body)
  local base_msg = info.message ~= '' and info.message or ('HTTP %d'):format(status)
  local lower = base_msg:lower()
  local retry_after = res.headers and tonumber(res.headers['retry-after']) or nil
  local model_id = model and model.id or 'model'

  if status == 429 then
    local allowance_msg = lower:find('reached your monthly', 1, true) ~= nil
      or lower:find("reached today's", 1, true) ~= nil
    local sanitized_limit = lower:match('rate limit exceeded.-%(limit: (%d+) %a+ per month%)')
      or lower:match('rate limit exceeded.-%(limit: (%d+) %a+ per day%)')
    local sanitized = sanitized_limit ~= nil
      or lower:find('per month)', 1, true) ~= nil
      or lower:find('per day)', 1, true) ~= nil
    local upgrade_only = base_msg:find('Please upgrade your tier', 1, true) ~= nil
      and base_msg:find('Please retry in', 1, true) == nil
      and retry_after == nil

    if sanitized_limit == '0' or (not allowance_msg and ((info.quota and info.quota.limit == 0) or upgrade_only)) then
      return util.error(
        'quota',
        ('%s %s is not available on the Google AI Ultra plan. Choose another model.'):format(base_msg, model_id),
        { status = status }
      )
    end
    if
      allowance_msg
      or sanitized
      or (info.quota and info.quota.allowance)
      or (retry_after and retry_after >= MIN_RESET_SECONDS)
    then
      local resets_in = retry_after and retry_after >= MIN_RESET_SECONDS and format_reset_duration(retry_after) or nil
      local hint
      if allowance_msg then
        hint = resets_in and ('Resets in %s. Learn more: %s'):format(resets_in, GUIDE_URL)
          or ('Learn more: %s'):format(GUIDE_URL)
      else
        hint = ('Monthly Google AI Ultra allowance reached%s. Use a Gemini API key until then. Learn more: %s'):format(
          resets_in and (' (resets in ' .. resets_in .. ')') or '',
          GUIDE_URL
        )
      end
      return util.error('quota', base_msg .. ' ' .. hint, { status = status })
    end
    return util.error('rate_limit', base_msg, {
      status = status,
      retry_after_ms = retry_after and math.max(0, math.floor(retry_after * 1000)) or nil,
    })
  end

  if
    status == 400
    and (lower:find('not supported for per-user quota', 1, true) or lower:find('supported for this request', 1, true))
  then
    return util.error(
      'invalid_request',
      ('%s %s is not available on the Google AI Ultra plan. Choose another model.'):format(base_msg, model_id),
      { status = status }
    )
  end
  if status == 401 then return util.error('auth', base_msg .. ' ' .. SIGN_IN_AGAIN, { status = status }) end
  if status == 403 then
    if
      info.reason == 'ACCESS_TOKEN_SCOPE_INSUFFICIENT' or lower:find('insufficient authentication scopes', 1, true)
    then
      return util.error('auth', base_msg .. ' ' .. SIGN_IN_AGAIN, { status = status })
    end
    if info.reason == 'SERVICE_DISABLED' or lower:find('oauth client is not authorized', 1, true) then
      return util.error('auth', base_msg .. ' The Google AI Ultra plan is currently unavailable.', { status = status })
    end
    return util.error(
      'quota',
      ('%s Your Google account does not have an eligible Google AI Ultra plan. Upgrade at %s, or use a Gemini API key.'):format(
        base_msg,
        UPGRADE_URL
      ),
      { status = status }
    )
  end
  if status == 402 then
    return util.error(
      'quota',
      ('%s Your Google account does not have an eligible Google AI Ultra plan. Upgrade at %s, or use a Gemini API key.'):format(
        base_msg,
        UPGRADE_URL
      ),
      { status = status }
    )
  end

  return providers.http_error(res)
end

local function handle_sse(stream, sse_event, payload, raw, state)
  local event_type = payload.event_type or sse_event
  local blocks = state.blocks
  if event_type == 'step.start' and type(payload.step) == 'table' then
    local index, step = payload.index, payload.step
    if step.type == 'thought' then
      blocks[index] = { kind = 'thinking', signature = type(step.signature) == 'string' and step.signature or nil }
    elseif step.type == 'model_output' then
      blocks[index] = { kind = 'text' }
    elseif step.type == 'function_call' then
      blocks[index] = { kind = 'tool_call' }
      stream:tool_start(index, step.id or ('call_' .. tostring(index)), step.name or '')
      if type(step.arguments) == 'table' and next(step.arguments) ~= nil then
        stream:tool_delta(index, util.json_encode_canonical(step.arguments))
      end
    end
  elseif event_type == 'step.delta' and type(payload.delta) == 'table' then
    local index, delta = payload.index, payload.delta
    local block = blocks[index]
    if not block then return end
    if delta.type == 'text' and block.kind == 'text' and type(delta.text) == 'string' and delta.text ~= '' then
      stream:text(delta.text)
    elseif delta.type == 'thought_summary' and block.kind == 'thinking' then
      local text = type(delta.content) == 'table' and delta.content.type == 'text' and delta.content.text or ''
      if type(text) == 'string' and text ~= '' then stream:thinking(text) end
    elseif delta.type == 'thought_signature' and block.kind == 'thinking' then
      if type(delta.signature) == 'string' and delta.signature ~= '' then
        block.signature = (block.signature or '') .. delta.signature
      end
    elseif delta.type == 'arguments_delta' and block.kind == 'tool_call' then
      if type(delta.arguments) == 'string' and delta.arguments ~= '' then stream:tool_delta(index, delta.arguments) end
    end
  elseif event_type == 'step.stop' then
    local block = blocks[payload.index]
    blocks[payload.index] = nil
    if block and block.kind == 'thinking' then
      stream:thinking_end(block.signature and { signature = block.signature } or nil)
    end
  elseif event_type == 'interaction.completed' and type(payload.interaction) == 'table' then
    local interaction = payload.interaction
    state.status = interaction.status
    state.interaction_id = type(interaction.id) == 'string' and interaction.id ~= '' and interaction.id or nil
    if type(interaction.usage) == 'table' then
      local u = interaction.usage
      local output_tokens = (tonumber(u.total_output_tokens) or 0) + (tonumber(u.total_thought_tokens) or 0)
      providers.emit_usage_from_total(stream, u.total_input_tokens, output_tokens, u.total_cached_tokens)
    end
    if interaction.status == 'incomplete' then return 'max_tokens' end
    if interaction.status ~= 'completed' and interaction.status ~= 'requires_action' then
      error(util.error('invalid_request', 'Interaction ended with status ' .. tostring(interaction.status)), 0)
    end
  elseif event_type == 'error' or type(payload.error) == 'table' then
    error(providers.sse_error(payload, raw), 0)
  end
end

local function merge_headers(dst, src, cred, model)
  if type(src) == 'function' then src = src(cred, model) end
  if type(src) == 'table' then
    for k, v in pairs(src) do
      dst[k] = v
    end
  end
end

local M = {}

M.classify_http_error = classify_http_error

function M.new(opts)
  local opt_headers, opt_path = opts.headers, opts.path
  local chains, order = {}, {} --- @type table<string, string>, string[]
  local provider = {}
  for k, v in pairs(opts) do
    if k ~= 'headers' and k ~= 'path' then provider[k] = v end
  end
  function provider:call(req, model, cred, stream)
    local path = self.path or opt_path or '/v1beta/interactions:createPerUserQuota'
    if type(path) == 'function' then path = path(model) end
    local url = providers.resolve_base_url(self, cred, model, 'https://generativelanguage.googleapis.com') .. path
    local base_headers = { ['Content-Type'] = 'application/json', ['Accept'] = 'text/event-stream' }
    merge_headers(base_headers, opt_headers, cred, model)
    merge_headers(base_headers, self.headers, cred, model)
    local headers = providers.auth_headers(cred, base_headers)
    if req.effort ~= nil and (not model.efforts or #model.efforts == 0) then
      req = vim.tbl_extend('force', {}, req)
      req.effort = nil
    end

    local body = build_body(req, model)
    local steps = encode_input(req.events or {})
    local cur_hash = vim.fn.sha256(util.json_encode_canonical({
      model = body.model,
      system_instruction = body.system_instruction,
      tools = body.tools,
    }))
    local matched_id, matched_idx, matched_hash
    for i = 1, #steps do
      cur_hash = advance_hash(cur_hash, steps[i])
      if i < #steps and chains[cur_hash] then
        matched_id, matched_idx, matched_hash = chains[cur_hash], i, cur_hash
      end
    end

    local function send(input_steps, prev_id)
      body.input, body.previous_interaction_id = input_steps, prev_id
      local state, err_kind = { blocks = {}, status = nil, interaction_id = nil }, nil
      local res = http.stream({
        method = 'POST',
        url = url,
        headers = headers,
        body = util.json_encode_canonical(body),
      }, function(sse_event, data)
        if data == '' or data == '[DONE]' then return end
        local payload = util.json_decode(data)
        if not payload then return end
        local stop_err = handle_sse(stream, sse_event, payload, data, state)
        if stop_err then err_kind = stop_err end
      end)
      return res, state, err_kind
    end

    local res, state, err_kind =
      send(matched_id and vim.list_slice(steps, matched_idx + 1, #steps) or steps, matched_id)
    if matched_id and (res.status == 400 or res.status == 404) and not stream:has_emitted() then
      chains[matched_hash] = nil
      res, state, err_kind = send(steps, nil)
    end

    if res.status >= 400 then error(classify_http_error(res, model), 0) end
    if state.status == nil then error(util.error('network', 'Google stream ended before interaction.completed'), 0) end

    local emitted = not err_kind
      and state.interaction_id
      and (#steps == 0 or steps[#steps].type ~= 'model_output')
      and stream:snapshot()
    if emitted then
      local final_hash = cur_hash
      for _, step in ipairs(encode_input(emitted)) do
        final_hash = advance_hash(final_hash, step)
      end
      if not chains[final_hash] then
        order[#order + 1] = final_hash
        if #order > MAX_CHAIN_ENTRIES then chains[table.remove(order, 1)] = nil end
      end
      chains[final_hash] = state.interaction_id
    end

    return err_kind
  end
  return provider
end

return M
