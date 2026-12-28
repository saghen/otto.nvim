--- Live session registry, lifecycle (`new`, `open`, `fork`, `get`, `list`), and `otto.Session` class.

local async = vim.async
local config = require('otto.config')
local derived = require('otto.session.derived')
local events = require('otto.session.events')
local hooks = require('otto.core.hooks')
local llm = require('otto.llm')
local loop = require('otto.core.loop')
local queue = require('otto.core.queue')
local store = require('otto.store')
local util = require('otto.util')

--- @alias otto.session.Status 'idle' | 'thinking' | 'running' | 'compacting' | 'waiting'

--- @alias otto.session.Event
--- | otto.llm.Event
--- | { type: 'status', status: otto.session.Status }
--- | { type: 'queue', steer: otto.session.QueueItem[], follow_up: otto.session.QueueItem[], restored?: otto.session.QueueItem[] }

--- @class otto.session.Opts
--- @field cwd? string
--- @field name? string
--- @field model? string
--- @field effort? string
--- @field system? string[]
--- @field tools? string[]
--- @field parent? { id: string, tool_call_id: string }
--- @field root_id? string
--- @field persist? boolean

--- @class otto.session.Retry
--- @field attempt integer
--- @field max integer
--- @field delay_ms integer
--- @field kind? string

--- @class otto.session.BackgroundTask
--- @field task vim.async.Task<any> Detached `finish()` task.
--- @field call otto.store.Event Original `tool_call`.
--- @field result otto.store.Event Initial `tool_result` with `status = 'background'`.

--- @class otto.Session
--- @field id string
--- @field parent? { id: string, tool_call_id: string }
--- @field root_id? string
--- @field events otto.store.Event[]
--- @field status otto.session.Status
--- @field status_since? integer
--- @field turn_started_at? integer
--- @field retry? otto.session.Retry
--- @field queue otto.session.Queue
--- @field children table<string, otto.Session>
--- @field task? vim.async.Task<any>
--- @field background_tasks table<string, otto.session.BackgroundTask> Keyed by tool call ID.
--- @field package _writer? otto.store.Writer
--- @field package _bus otto.session.Bus
--- @field package _derived otto.session.Derived
--- @field package _closed boolean
--- @field package _started boolean
--- @field package _last_llm_event_idx? integer
local Session = {}
Session.__index = Session

local M = {}

local live_sessions = {} --- @type table<string, otto.Session>
local with_open_lock = util.keyed_mutex()

local function prefs_path() return vim.fs.joinpath(vim.fn.stdpath('state'), 'otto', 'model.json') end

--- @return { model: string, effort?: string }?
local function load_model_prefs()
  local content = util.read_file(prefs_path())
  if not content or content == '' then return nil end
  local decoded = util.json_decode(content)
  if not decoded or type(decoded.model) ~= 'string' then return nil end
  return {
    model = decoded.model,
    effort = type(decoded.effort) == 'string' and decoded.effort or nil,
  }
end

--- @async
--- @param model_ref string
--- @param effort? string
local function save_model_prefs(model_ref, effort)
  util.exit_fast_event()
  pcall(util.write_atomic, prefs_path(), vim.json.encode({ model = model_ref, effort = effort }))
end

function Session:_derived_state() return derived.sync(self._derived, self.events) end

function Session:cwd() return self:_derived_state().cwd end
function Session:name() return self:_derived_state().name end
function Session:model()
  local derived_state = self:_derived_state()
  return derived_state.model, derived_state.effort
end
function Session:system() return self:_derived_state().system end
function Session:tools() return self:_derived_state().tools end
function Session:cost() return self:_derived_state().cost end
function Session:context_tokens() return self:_derived_state().context_tokens end
function Session:running_calls() return self:_derived_state().running_calls end

--- Active detached `tool_call` events, oldest first.
--- @return otto.store.Event[]
function Session:background_calls()
  local out = {} --- @type otto.store.Event[]
  for _, bg in pairs(self.background_tasks) do
    out[#out + 1] = bg.call
  end
  table.sort(out, function(a, b) return a.at < b.at or (a.at == b.at and a.id < b.id) end)
  return out
end

--- Emit a persisted `otto.store.Event` or ephemeral `otto.session.Event`.
--- @param ev otto.session.Event
function Session:emit(ev)
  if self._closed then return end

  if events.EPHEMERAL_TYPES[ev.type] then
    if ev.type == 'status' then
      if ev.status == self.status then return end
      local prev = self.status
      local now = vim.uv.now()
      self.status = ev.status
      if ev.status == 'idle' then
        self.status_since = nil
        self.turn_started_at = nil
        self.retry = nil
      elseif ev.status == 'waiting' then
        self.status_since = now
        self.turn_started_at = nil
      elseif ev.status == 'compacting' then
        self.status_since = now
      else
        self.status_since = now
        if self.turn_started_at == nil then self.turn_started_at = now end
      end
      events.fire_autocmd(self, 'OttoStatus', { status = ev.status, prev_status = prev })
    elseif ev.type == 'retry' then
      self.retry = {
        attempt = ev.attempt,
        max = ev.max,
        delay_ms = ev.delay_ms,
        kind = type(ev.err) == 'table' and ev.err.kind or nil,
      }
    elseif ev.type == 'delta' and ev.kind ~= 'tool_result' then
      self.retry = nil
    end
    return self._bus:notify(ev)
  end

  if ev.at == nil then ev.at = util.epoch_ms() end
  if ev.type == 'turn_end' then
    self.turn_started_at = nil
    self.retry = nil
  elseif ev.type == 'tool_call' or ev.type == 'error' or ev.type == 'assistant' then
    self.retry = nil
  end

  local idx = #self.events + 1
  self.events[idx] = ev --[[@as otto.store.Event]]
  if self._writer then
    self._writer:write(ev --[[@as otto.store.Event]])
  end
  self._bus:notify(ev, idx)

  local pattern = events.EVENT_AUTOCMDS[ev.type]
  if pattern then events.fire_autocmd(self, pattern, { event = ev }) end
end

--- Snapshot current state, apply `mutate(ev)`, deepcopy array fields, and emit a `state` event.
--- @param mutate fun(ev: table)
function Session:_emit_state(mutate)
  local derived_state = self:_derived_state()
  local ev = {
    type = 'state',
    cwd = derived_state.cwd,
    name = derived_state.name,
    model = derived_state.model,
    effort = derived_state.effort,
    system = derived_state.system,
    tools = derived_state.tools,
  }
  mutate(ev)
  if ev.system ~= nil then ev.system = vim.deepcopy(ev.system) end
  if ev.tools ~= nil then ev.tools = vim.deepcopy(ev.tools) end
  self:emit(ev)
end

--- Resolve `model_ref`, map `effort` if omitted, and emit a full-snapshot `state` event.
--- @async
--- @param model_ref string
--- @param effort? string
function Session:set_model(model_ref, effort)
  local prev_ref, prev_effort = self:model()
  local resolved_effort = llm.resolve_effort(model_ref, effort, prev_ref, prev_effort)
  self:_emit_state(function(ev)
    ev.model, ev.effort = model_ref, resolved_effort
  end)
  if not self._closed and self.parent == nil and self._writer ~= nil then
    save_model_prefs(model_ref, resolved_effort)
  end
end

--- @param system? string[]
function Session:set_system(system)
  self:_emit_state(function(ev) ev.system = system end)
end

--- @param tools? string[]
function Session:set_tools(tools)
  self:_emit_state(function(ev) ev.tools = tools end)
end

--- @param name? string
function Session:rename(name)
  self:_emit_state(function(ev) ev.name = name end)
end

function Session:_start_loop()
  local task = async.run('otto.loop', loop.run, self):detach()
  self.task = task
  task:on_complete(function()
    if self.task == task then self.task = nil end
  end)
end

function Session:prompt(text, opts) self.queue:push({ type = 'prompt', data = { text = text } }, opts and opts.mode) end
function Session:compact(opts) self.queue:push({ type = 'compact', data = opts }, opts and opts.mode) end

--- Abort active turn (restoring queued items, leaving background tasks running) or cancel background tasks when idle.
--- @return otto.session.QueueItem[] restored
function Session:abort()
  if self.task ~= nil then
    local restored = self.queue:drain(nil, { restore = true })
    self.task:close()
    return restored
  end

  for _, bg in ipairs(vim.tbl_values(self.background_tasks)) do
    bg.task:close()
  end
  return {}
end

--- Await completion of the active turn task (and queued items), not detached background tasks.
--- @async
function Session:wait()
  while self.task ~= nil do
    local task = self.task
    local ok, err = async.pawait(task)
    if self.task == task then self.task = nil end
    if not ok and err ~= 'closed' then error(err, 0) end
  end
  util.exit_fast_event()
end

--- @param on_event fun(ev: otto.session.Event, event_idx?: integer)
--- @return fun() unsubscribe
function Session:subscribe(on_event) return self._bus:subscribe(on_event) end

--- Close the session: abort active turn & background tasks silently, detach listeners/hooks, close writer.
function Session:close()
  if self._closed then return end
  events.fire_autocmd(self, 'OttoSessionClose')
  self._closed = true
  self._bus:close()
  live_sessions[self.id] = nil

  if self.task ~= nil then
    self.task:close()
    self.task = nil
  end
  for call_id, bg in pairs(self.background_tasks) do
    self.background_tasks[call_id] = nil
    bg.task:close()
  end

  hooks.clear_session(self)
  if self._writer then
    self._writer:close()
    self._writer = nil
  end
end

-- detached commands would outlive the editor
vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('OttoSessionLeave', { clear = true }),
  callback = function()
    for _, sess in pairs(live_sessions) do
      sess:close()
    end
  end,
})

local function make_session(id, fields)
  local sess = setmetatable({
    id = id,
    parent = fields.parent,
    root_id = fields.root_id,
    events = fields.events or {},
    status = 'idle',
    status_since = nil,
    turn_started_at = nil,
    retry = nil,
    children = {},
    task = nil,
    background_tasks = {},
    _writer = fields.writer,
    _bus = events.new_bus(),
    _derived = derived.new(),
    _closed = false,
    _started = false,
  }, Session)
  sess.queue = queue.new({
    is_busy = function() return sess.task ~= nil end,
    is_closed = function() return sess._closed end,
    on_start = function() sess:_start_loop() end,
    on_change = function(ev) sess:emit(ev) end,
  })
  return sess
end

--- Register `sess` in `live_sessions`, run `on_session` hooks (rolling back on error), and fire `OttoSessionStart`.
--- @async
local function start_session(sess, is_new)
  live_sessions[sess.id] = sess
  local ok, err = pcall(hooks.run, 'session', sess, is_new)
  if not ok then
    sess:close()
    error(err, 0)
  end
  sess._started = true
  events.fire_autocmd(sess, 'OttoSessionStart', { is_new = is_new })
  return sess
end

--- Create a new session, snapshot initial `state`, and run `on_session` hooks.
--- @async
--- @param opts? otto.session.Opts
--- @return otto.Session
function M.new(opts)
  opts = opts or {}
  local id = store.new_id()
  local cwd = vim.fs.normalize(opts.cwd or vim.fn.getcwd())

  local resolved_model = opts.model
  local resolved_effort = opts.effort
  if resolved_model == nil then
    local saved = load_model_prefs()
    if saved then
      local ok, eff = util.pcall(llm.resolve_effort, saved.model, resolved_effort or saved.effort)
      if ok then
        resolved_model, resolved_effort = saved.model, eff
      elseif resolved_effort == nil and saved.effort ~= nil then
        local ok_model, eff_model = util.pcall(llm.resolve_effort, saved.model, nil)
        if ok_model then
          resolved_model, resolved_effort = saved.model, eff_model
        end
      end
    end
    if resolved_model == nil then
      resolved_model = config.model
      if resolved_effort == nil then resolved_effort = config.effort end
      if resolved_model ~= nil then resolved_effort = llm.resolve_effort(resolved_model, resolved_effort) end
    end
  else
    resolved_effort = llm.resolve_effort(resolved_model, resolved_effort)
  end

  local writer = opts.persist ~= false and store.writer(id, { parent = opts.parent, root_id = opts.root_id }) or nil
  local sess = make_session(id, { parent = opts.parent, root_id = opts.root_id, writer = writer })

  sess:_emit_state(function(ev)
    ev.cwd, ev.name = cwd, opts.name
    ev.model, ev.effort = resolved_model, resolved_effort
    ev.system, ev.tools = opts.system, opts.tools
  end)

  return start_session(sess, true)
end

--- Open a live session or load from store (deduplicating concurrent opens and validating `cwd`).
--- @async
--- @param id string
--- @param root_id? string
--- @return otto.Session
function M.open(id, root_id)
  if live_sessions[id] then return live_sessions[id] end

  return with_open_lock(id, function()
    if live_sessions[id] then return live_sessions[id] end

    local loaded = store.load(id, root_id)
    if not loaded then error(('session not found: %s'):format(id), 0) end

    local saved_cwd = loaded.meta.cwd
    if not saved_cwd or saved_cwd == '' then error(('session %s has no saved cwd'):format(id), 0) end
    local stat = vim.uv.fs_stat(saved_cwd)
    if not stat or stat.type ~= 'directory' then
      error(('session %s cwd does not exist: %s'):format(id, saved_cwd), 0)
    end

    local writer = store.writer(id, { root_id = root_id, loaded = loaded })
    local sess = make_session(id, {
      parent = loaded.header.parent,
      root_id = loaded.header.root_id or root_id,
      events = loaded.events,
      writer = writer,
    })
    return start_session(sess, false)
  end)
end

--- Fork a live or persisted root session before `before_idx`, flushing its writer if open, and open the fork.
--- @async
--- @param id string
--- @param before_idx integer
--- @return otto.Session
function M.fork(id, before_idx)
  local existing = live_sessions[id]
  if existing and existing._writer then existing._writer:flush() end
  local to_id = store.new_id()
  local meta = store.fork(id, to_id, before_idx)
  if not meta then error(('cannot fork session: %s'):format(id), 0) end
  return M.open(to_id)
end

--- @param id string
--- @return otto.Session?
function M.get(id) return live_sessions[id] end

--- @return otto.Session[]
function M.list()
  local out = vim.tbl_values(live_sessions)
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

return M
