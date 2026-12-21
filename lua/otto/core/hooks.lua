--- Typed async hook registry (`on_session`, `on_queue`, `on_context`, `on_tool_call`, `on_tool_result`).

local util = require('otto.util')

--- @class otto.hooks.Opts
--- @field priority? integer
--- @field session? otto.Session

--- @class otto.hooks.ToolCallCtx
--- @field call_id string
--- @field name string
--- @field tool otto.Tool
--- @field args table
--- @field cwd string

--- @class otto.hooks.ToolResultCtx
--- @field call_id string
--- @field name string
--- @field args table
--- @field result otto.tools.Result

local M = {}

local DEFAULT_PRIORITY = 50
local next_seq = 0
local global_hooks = { session = {}, queue = {}, context = {}, tool_call = {}, tool_result = {} }
local session_hooks = setmetatable({}, { __mode = 'k' }) --- @type table<otto.Session, table<string, table[]>>

local function register(kind, fn, opts)
  assert(type(fn) == 'function', 'hook callback must be a function')
  opts = opts or {}
  next_seq = next_seq + 1
  local entry = { fn = fn, priority = opts.priority or DEFAULT_PRIORITY, seq = next_seq }

  local bucket
  if opts.session then
    local by_kind = session_hooks[opts.session] or {}
    session_hooks[opts.session] = by_kind
    bucket = by_kind[kind] or {}
    by_kind[kind] = bucket
  else
    bucket = global_hooks[kind]
  end
  bucket[#bucket + 1] = entry

  return util.once(function()
    for i, e in ipairs(bucket) do
      if e == entry then return table.remove(bucket, i) end
    end
  end)
end

local function collect_hooks(kind, sess)
  local list = {}
  vim.list_extend(list, global_hooks[kind])
  local scoped_hooks = sess and session_hooks[sess] and session_hooks[sess][kind]
  if scoped_hooks then vim.list_extend(list, scoped_hooks) end
  table.sort(list, function(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end
    return a.seq < b.seq
  end)
  return list
end

--- @param fn async fun(sess: otto.Session, is_new: boolean)
--- @param opts? { priority?: integer }
--- @return fun()
function M.on_session(fn, opts) return register('session', fn, opts and { priority = opts.priority } or nil) end

--- @param fn async fun(sess: otto.Session, item: otto.session.QueueItem, mode: otto.session.QueueMode): boolean?
--- @param opts? otto.hooks.Opts
--- @return fun()
function M.on_queue(fn, opts) return register('queue', fn, opts) end

--- @param fn async fun(sess: otto.Session, req: otto.llm.Request)
--- @param opts? otto.hooks.Opts
--- @return fun()
function M.on_context(fn, opts) return register('context', fn, opts) end

--- @param fn async fun(sess: otto.Session, ctx: otto.hooks.ToolCallCtx): otto.tools.Result?
--- @param opts? otto.hooks.Opts
--- @return fun()
function M.on_tool_call(fn, opts) return register('tool_call', fn, opts) end

--- @param fn async fun(sess: otto.Session, ctx: otto.hooks.ToolResultCtx)
--- @param opts? otto.hooks.Opts
--- @return fun()
function M.on_tool_result(fn, opts) return register('tool_result', fn, opts) end

--- @param sess otto.Session
function M.clear_session(sess) session_hooks[sess] = nil end

--- Execute registered hooks for `kind` in priority order with per-hook error & short-circuit semantics.
--- @async
--- @param kind 'session' | 'queue' | 'context' | 'tool_call' | 'tool_result'
--- @param sess otto.Session
--- @param ... any
--- @return any
function M.run(kind, sess, ...)
  for _, entry in ipairs(collect_hooks(kind, sess)) do
    local ok, res = util.pcall(entry.fn, sess, ...)
    if not ok then
      if kind == 'tool_call' then return { status = 'error', output = tostring(res) } end
      sess:emit({ type = 'error', message = tostring(res) })
      if kind == 'queue' or kind == 'context' then return false end
    elseif res ~= nil then
      if kind == 'queue' then return res == true end
      if kind == 'tool_call' then return res end
    end
  end
  if kind == 'context' then return true end
end

return M
