--- Unified provider registry, model resolution, effort mapping, and `llm.call` with retries.

local async = vim.async
local auth = require('otto.auth')
local config = require('otto.config')
local Stream = require('otto.llm.stream')
local util = require('otto.util')

--- @class otto.Model
--- @field id string
--- @field provider_id? string
--- @field context_window integer
--- @field max_output integer
--- @field efforts? string[]
--- @field pricing? { input: number, output: number, cache_read?: number, cache_write?: number }

--- @class otto.Provider
--- @field id string
--- @field name? string
--- @field base_url? string | fun(cred?: otto.auth.Credential, model?: otto.Model): string
--- @field env? string[]
--- @field oauth? otto.auth.OAuth
--- @field resolve_auth? async fun(self: otto.Provider, opts?: { force_refresh?: boolean }): otto.auth.Credential?
--- @field models otto.Model[] | async fun(self: otto.Provider, cred?: otto.auth.Credential): otto.Model[]
--- @field call async fun(self: otto.Provider, req: otto.llm.Request, model: otto.Model, cred?: otto.auth.Credential, stream: otto.llm.Stream): ('max_tokens' | 'refusal')?

--- @alias otto.store.Event
--- | { type: 'state',       at: integer, cwd?: string, name?: string, model?: string, effort?: string, system?: string[], tools?: string[] }
--- | { type: 'user',        at: integer, text: string }
--- | { type: 'thinking',    at: integer, text?: string, duration_ms?: integer, raw?: table }
--- | { type: 'assistant',   at: integer, text: string }
--- | { type: 'tool_call',   at: integer, id: string, name: string, args: table, raw?: table }
--- | { type: 'tool_result', at: integer, id: string, status: 'ok' | 'error' | 'background', output?: string, details?: table }
--- | { type: 'usage',       at: integer, input: integer, output: integer, cache_read?: integer, cache_write?: integer, cost?: number }
--- | { type: 'compaction',  at: integer, summary: string, instructions?: string, before?: integer, after?: integer, first_kept?: integer }
--- | { type: 'error',       at: integer, message: string, kind?: string }
--- | { type: 'turn_end',    at: integer, status: 'done' | 'aborted', duration_ms: integer }
--- | { type: 'custom',      at: integer, kind: string, text?: string, details?: table }

--- @alias otto.llm.Event
--- | otto.store.Event
--- | { type: 'delta', kind: 'thinking' | 'assistant', text: string }
--- | { type: 'delta', kind: 'tool_result', id: string, text: string }
--- | { type: 'retry', attempt: integer, max: integer, delay_ms: integer, err: otto.llm.Error }

--- @class otto.llm.Request
--- @field model string
--- @field system? string[]
--- @field events otto.store.Event[]
--- @field tools? { name: string, description: string, parameters: table }[]
--- @field effort? string
--- @field max_tokens? integer
--- @field temperature? number

--- @class otto.llm.Error
--- @field kind 'rate_limit' | 'overloaded' | 'network' | 'auth' | 'quota' | 'context_overflow' | 'invalid_request'
--- @field message string
--- @field status? integer
--- @field retry_after_ms? integer

local M = {}

local MAX_RETRIES = 3
local RETRY_BASE_DELAY_MS = 1000
local RETRYABLE_KINDS = { rate_limit = true, overloaded = true, network = true }

local providers = {} --- @type table<string, otto.Provider>
local model_cache = {} --- @type table<string, otto.Model[]>
local resolved_cache = {} --- @type table<string, { base: otto.Model[]?, overrides: otto.Model[]?, list: otto.Model[], by_id: table<string, otto.Model> }>

M.error = util.error

--- @param err any
--- @return boolean
function M.is_error(err) return type(err) == 'table' and type(err.kind) == 'string' and type(err.message) == 'string' end

--- Register an `otto.Provider` by `provider.id`.
--- @param provider otto.Provider
function M.register(provider)
  assert(type(provider) == 'table' and type(provider.id) == 'string', 'provider.id is required')
  providers[provider.id] = provider
  model_cache[provider.id] = nil
  resolved_cache[provider.id] = nil
end

--- Get a registered provider with config overrides applied.
--- @param provider_id string
--- @return otto.Provider?
function M.get(provider_id)
  local base = providers[provider_id]
  if not base then return nil end
  local overrides = config.providers and config.providers[base.id]
  if type(overrides) ~= 'table' or next(overrides) == nil then return base end
  local merged = vim.tbl_extend('force', {}, base)
  for k, v in pairs(overrides) do
    if k ~= 'models' or type(v) == 'function' then merged[k] = v end
  end
  return merged
end

--- List all registered providers (with config overrides applied), sorted by id.
--- @return otto.Provider[]
function M.list()
  local out = {}
  for id in pairs(providers) do
    out[#out + 1] = M.get(id)
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

local function resolve_provider_models(provider, base_models)
  local overrides = config.providers and config.providers[provider.id]
  local override_models = (type(overrides) == 'table' and type(overrides.models) == 'table') and overrides.models or nil
  local cached = resolved_cache[provider.id]
  if cached and cached.base == base_models and cached.overrides == override_models then return cached end

  local models, by_id, index_by_id = {}, {}, {} --- @type otto.Model[], table<string, otto.Model>, table<string, integer>
  for _, list in ipairs({ type(base_models) == 'table' and base_models or {}, override_models or {} }) do
    for _, model in ipairs(list) do
      local idx = index_by_id[model.id]
      local entry = idx and vim.tbl_deep_extend('force', {}, models[idx], model) or vim.tbl_extend('force', {}, model)
      entry.provider_id = provider.id
      if idx then
        models[idx] = entry
      else
        models[#models + 1] = entry
        index_by_id[model.id] = #models
      end
      by_id[model.id] = entry
    end
  end

  local entry = { base = base_models, overrides = override_models, list = models, by_id = by_id }
  resolved_cache[provider.id] = entry
  return entry
end

local function fetch_provider_models(provider, refresh)
  local base_models
  if type(provider.models) == 'function' then
    if not refresh and model_cache[provider.id] then
      base_models = model_cache[provider.id]
    else
      local auth_ok, cred = util.pcall(auth.get, provider)
      local models_ok, fetched = util.pcall(provider.models, provider, auth_ok and cred or nil)
      base_models = (models_ok and type(fetched) == 'table') and fetched or {}
      if models_ok then model_cache[provider.id] = base_models end
    end
  else
    base_models = type(provider.models) == 'table' and provider.models or {}
  end
  return resolve_provider_models(provider, base_models)
end

--- List models across registered providers (or a single `opts.provider`).
--- @async
--- @param opts? { refresh?: boolean, provider?: string }
--- @return otto.Model[]
function M.list_models(opts)
  opts = opts or {}
  local provider_ids = opts.provider and (providers[opts.provider] and { opts.provider } or {})
    or vim.tbl_keys(providers)
  table.sort(provider_ids)

  local tasks = {} --- @type vim.async.Task<any>[]
  for i, id in ipairs(provider_ids) do
    local provider = M.get(id)
    tasks[i] = async.run('otto.models.' .. id, function() return fetch_provider_models(provider, opts.refresh).list end)
  end
  local models = {} --- @type otto.Model[]
  for _, task in ipairs(tasks) do
    vim.list_extend(models, async.await(task))
  end
  return models
end

--- Synchronously look up a model definition from static lists or `model_cache` (never performs I/O).
--- @param model_ref? string
--- @return otto.Model?
function M.cached_model(model_ref)
  if type(model_ref) ~= 'string' then return nil end
  local provider_id, model_id = model_ref:match('^([^/]+)/(.+)$')
  local provider = provider_id and M.get(provider_id) or nil
  if not provider then return nil end
  local base = type(provider.models) == 'table' and provider.models or model_cache[provider.id]
  return resolve_provider_models(provider, base).by_id[model_id]
end

--- Resolve a canonical `<provider_id>/<model_id>` reference to `(provider, model)`.
--- @async
--- @param model_ref string
--- @return otto.Provider
--- @return otto.Model
function M.resolve_model(model_ref)
  local provider_id, model_id
  if type(model_ref) == 'string' then
    provider_id, model_id = model_ref:match('^([^/]+)/(.+)$')
  end
  if not provider_id or not model_id then
    error(M.error('invalid_request', ('invalid model reference %q'):format(tostring(model_ref))), 0)
  end
  local provider = M.get(provider_id)
  if not provider then error(M.error('invalid_request', ('unknown provider %q'):format(provider_id)), 0) end
  local found = fetch_provider_models(provider, false).by_id[model_id]
  if found then return provider, found end
  error(M.error('invalid_request', ('unknown model %q for provider %q'):format(model_id, provider_id)), 0)
end

--- Map `effort` when switching from `prev_efforts` to `next_efforts`.
--- @param effort? string
--- @param prev_efforts? string[]
--- @param next_efforts? string[]
--- @return string?
function M.map_effort(effort, prev_efforts, next_efforts)
  if not effort or not next_efforts or #next_efforts == 0 then return nil end
  if vim.tbl_contains(next_efforts, effort) then return effort end
  if prev_efforts and #prev_efforts > 0 then
    for i, e in ipairs(prev_efforts) do
      if e == effort then
        if #prev_efforts == 1 or #next_efforts == 1 then return next_efforts[1] end
        local idx = math.floor(((i - 1) / (#prev_efforts - 1)) * (#next_efforts - 1) + 0.5) + 1
        return next_efforts[idx]
      end
    end
  end
  return next_efforts[math.ceil(#next_efforts / 2)]
end

--- Resolve `model_ref` and validate or map `effort` against `model.efforts`.
--- @async
--- @param model_ref string
--- @param effort? string
--- @param prev_model_ref? string
--- @param prev_effort? string
--- @return string?
function M.resolve_effort(model_ref, effort, prev_model_ref, prev_effort)
  local _, next_model = M.resolve_model(model_ref)
  local next_efforts = next_model.efforts
  if not next_efforts or #next_efforts == 0 then return nil end

  if effort ~= nil then
    if vim.tbl_contains(next_efforts, effort) then return effort end
    error(M.error('invalid_request', ('unsupported effort %q for model %q'):format(effort, model_ref)), 0)
  end

  if not prev_effort or vim.tbl_contains(next_efforts, prev_effort) then return prev_effort end
  local prev_efforts
  if prev_model_ref then
    local prev_ok, _, prev_model = util.pcall(M.resolve_model, prev_model_ref)
    if prev_ok and prev_model then prev_efforts = prev_model.efforts end
  end
  return M.map_effort(prev_effort, prev_efforts, next_efforts)
end

local function sanitize_events(events, target_model)
  local out = {} --- @type otto.store.Event[]
  local active_model --- @type string?
  for _, ev in ipairs(events) do
    if ev.type == 'state' then
      if ev.model ~= nil then active_model = ev.model end
    else
      local keep_raw = ev.raw ~= nil and (active_model == nil or active_model == target_model)
      local has_text = ev.text ~= nil and ev.text ~= ''
      if ev.type ~= 'thinking' or has_text or keep_raw then
        if ev.raw ~= nil and not keep_raw then
          ev = vim.tbl_extend('force', {}, ev)
          ev.raw = nil
        end
        out[#out + 1] = ev
      end
    end
  end
  return out
end

--- Execute a streaming LLM call with auth refresh, model provenance isolation, and retries.
--- @async
--- @param req otto.llm.Request
--- @param on_event? fun(ev: otto.llm.Event)
--- @param opts? { on_tool_start?: fun() }
--- @return otto.store.Event[]
function M.call(req, on_event, opts)
  local provider, model = M.resolve_model(req.model)
  local cred = auth.get(provider)
  local provider_req = vim.tbl_extend('force', {}, req)
  provider_req.events = sanitize_events(req.events or {}, req.model)

  local attempt, refreshed_auth = 0, false
  while true do
    local stream = Stream.new(on_event, opts)
    local ok, res = pcall(provider.call, provider, provider_req, model, cred, stream)
    if ok then return stream:finish(res, model) end

    local closing = util.is_closing(res)
    local err = (not closing and not stream:has_emitted() and M.is_error(res)) and res or nil

    if
      err
      and err.kind == 'auth'
      and not refreshed_auth
      and (provider.resolve_auth or (provider.oauth and cred and cred.type == 'oauth' and cred.refresh))
    then
      refreshed_auth = true
      cred = auth.get(provider, { force_refresh = true })
    elseif err and RETRYABLE_KINDS[err.kind] and attempt < MAX_RETRIES then
      attempt = attempt + 1
      local delay_ms = err.retry_after_ms or (RETRY_BASE_DELAY_MS * (2 ^ (attempt - 1)) + math.random(0, 500))
      if on_event then
        on_event({ type = 'retry', attempt = attempt, max = MAX_RETRIES, delay_ms = delay_ms, err = err })
      end
      async.sleep(delay_ms)
    else
      stream:abort(model)
      error(closing and 'closed' or res, 0)
    end
  end
end

return M
