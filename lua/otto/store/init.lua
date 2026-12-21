--- Persistence module (`version = 1`): paths, IDs, load, writer, list, fork, and delete.

local async = vim.async
local format = require('otto.store.format')
local util = require('otto.util')
local writer = require('otto.store.writer')

local M = {}

local DEFAULT_ROOT = vim.fs.joinpath(vim.fn.stdpath('state'), 'otto', 'sessions')
local meta_cache = {} --- @type table<string, { key: string, meta: otto.store.Meta }>
local last_id_ms, id_seq = 0, 0

local function stat_key(stat)
  return (stat and stat.mtime) and ('%d:%d:%d'):format(stat.mtime.sec, stat.mtime.nsec, stat.size or 0) or ''
end

local function is_mtime_newer(a, b)
  return a.mtime.sec > b.mtime.sec or (a.mtime.sec == b.mtime.sec and a.mtime.nsec > b.mtime.nsec)
end

--- @async
local function read_file_async(path)
  local open_err, fd = util.uv(4, vim.uv.fs_open, path, 'r', 420)
  if open_err or not fd then return nil end
  return util.finally(function()
    local stat_err, stat = util.uv(2, vim.uv.fs_fstat, fd)
    if stat_err or not stat then return nil end
    if stat.size == 0 then return '' end
    local read_err, raw = util.uv(4, vim.uv.fs_read, fd, stat.size, 0)
    return not read_err and raw or nil
  end, function() vim.uv.fs_close(fd) end)
end

local function meta_path_for(id) return vim.fs.joinpath(M.root(), id, 'meta.json') end

--- @return string
function M.root() return M.dir or DEFAULT_ROOT end

--- Generate a time-ordered, filename/URI-safe unique session ID.
--- @return string
function M.new_id()
  local ms = util.epoch_ms()
  if ms <= last_id_ms then
    id_seq = id_seq + 1
  else
    last_id_ms, id_seq = ms, 0
  end
  local hex = ((vim.uv.random(4) or '0000'):gsub('.', function(c) return ('%02x'):format(c:byte()) end))
  return ('%011x-%03x-%s'):format(ms, id_seq % 4096, hex)
end

--- @param id string
--- @param root_id? string
--- @return string
function M.path(id, root_id)
  if root_id then return vim.fs.joinpath(M.root(), root_id, 'subagents', id .. '.jsonl') end
  return vim.fs.joinpath(M.root(), id, 'session.jsonl')
end

--- Load a session (or nested subagent) from disk asynchronously with crash recovery.
--- @async
--- @param id string
--- @param root_id? string
--- @return otto.store.Loaded?
function M.load(id, root_id)
  local content = read_file_async(M.path(id, root_id))
  return content and format.parse_session(content) or nil
end

--- Create a lazily-initialized, coalesced async JSONL writer.
--- @param id string
--- @param opts? { parent?: { id: string, tool_call_id: string }, root_id?: string, loaded?: otto.store.Loaded }
--- @return otto.store.Writer
function M.writer(id, opts)
  opts = opts or {}
  return writer.new({
    id = id,
    file_path = M.path(id, opts.root_id),
    meta_path = opts.root_id == nil and meta_path_for(id) or nil,
    parent = opts.parent,
    root_id = opts.root_id,
    loaded = opts.loaded,
  })
end

--- @async
local function load_root_meta(id)
  local session_path = M.path(id)
  local _, session_stat = util.uv(2, vim.uv.fs_stat, session_path)
  if not session_stat then return nil end

  local meta_path = meta_path_for(id)
  local _, meta_stat = util.uv(2, vim.uv.fs_stat, meta_path)
  local session_key, meta_key = stat_key(session_stat), stat_key(meta_stat)

  local cached = meta_cache[session_path]
  if cached and cached.key == session_key .. '|' .. meta_key then return vim.deepcopy(cached.meta) end

  local meta
  if meta_stat and not is_mtime_newer(session_stat, meta_stat) then
    local decoded = util.json_decode(read_file_async(meta_path) or '')
    if decoded and decoded.version == 1 and decoded.id == id then meta = decoded end
  end

  if not meta then
    local loaded = M.load(id)
    if not loaded then return nil end
    meta = loaded.meta
    pcall(util.write_atomic, meta_path, vim.json.encode(meta))
    _, meta_stat = util.uv(2, vim.uv.fs_stat, meta_path)
    meta_key = stat_key(meta_stat)
  end

  meta_cache[session_path] = { key = session_key .. '|' .. meta_key, meta = meta }
  return vim.deepcopy(meta)
end

local function iter_subagents(root_id)
  local dir = vim.fs.joinpath(M.root(), root_id, 'subagents')
  local next_entry = vim.fs.dir(dir, { plain = true })
  return function()
    for name, entry_type in next_entry do
      if entry_type == 'file' and name:sub(-6) == '.jsonl' then return name:sub(1, -7), vim.fs.joinpath(dir, name) end
    end
  end
end

--- List persisted sessions (or subagents when `opts.root_id` is set), sorted newest-first.
--- @async
--- @param opts? { cwd?: string, root_id?: string }
--- @return otto.store.Meta[]
function M.list(opts)
  opts = opts or {}
  local out = {} --- @type otto.store.Meta[]

  if opts.root_id then
    for child_id in iter_subagents(opts.root_id) do
      local loaded = M.load(child_id, opts.root_id)
      if loaded then out[#out + 1] = loaded.meta end
    end
  else
    local filter_cwd = opts.cwd and vim.fs.normalize(opts.cwd) or nil
    for name, entry_type in vim.fs.dir(M.root(), { plain = true }) do
      if entry_type == 'directory' then
        local meta = load_root_meta(name)
        if meta and (not filter_cwd or vim.fs.normalize(meta.cwd) == filter_cwd) then out[#out + 1] = meta end
      end
    end
  end

  table.sort(out, function(a, b)
    if a.updated_at ~= b.updated_at then return a.updated_at > b.updated_at end
    return a.id > b.id
  end)
  return out
end

--- @async
local function copy_referenced_subagents(from_id, to_id, tool_call_ids)
  if next(tool_call_ids) == nil then return end

  local subagents, included = {}, {}
  for child_id, file_path in iter_subagents(from_id) do
    local content = read_file_async(file_path)
    if content then
      local header, body = format.split_header(content)
      if header then
        subagents[child_id] = { header = header, body = body }
        if header.parent and tool_call_ids[header.parent.tool_call_id] then included[child_id] = true end
      end
    end
  end
  if next(included) == nil then return end

  local changed = true
  while changed do
    changed = false
    for child_id, subagent in pairs(subagents) do
      if not included[child_id] and subagent.header.parent and included[subagent.header.parent.id] then
        included[child_id], changed = true, true
      end
    end
  end

  for child_id in pairs(included) do
    local subagent = subagents[child_id]
    subagent.header.root_id = to_id
    util.write_atomic(M.path(child_id, to_id), vim.json.encode(subagent.header) .. '\n' .. subagent.body)
  end
end

--- Fork a root session by copying events `1 .. before_idx - 1` and referenced subagents into `<to_id>/`.
--- @async
--- @param from_id string
--- @param to_id string
--- @param before_idx integer
--- @return otto.store.Meta?
function M.fork(from_id, to_id, before_idx)
  local content = read_file_async(M.path(from_id))
  if not content then return nil end
  local src_header, body = format.split_header(content)
  if not src_header or not body then return nil end

  local header = format.new_header(to_id)
  local meta = format.new_meta(header)
  local out_lines, tool_call_ids, event_idx = { vim.json.encode(header) }, {}, 0

  for ev, line in format.iter_events(body) do
    event_idx = event_idx + 1
    if event_idx >= before_idx then break end
    out_lines[#out_lines + 1] = line
    format.fold_meta(meta, ev)
    if ev.type == 'tool_call' and type(ev.id) == 'string' then tool_call_ids[ev.id] = true end
  end

  util.write_atomic(M.path(to_id), table.concat(out_lines, '\n') .. '\n')
  copy_referenced_subagents(from_id, to_id, tool_call_ids)
  util.write_atomic(meta_path_for(to_id), vim.json.encode(meta))
  meta_cache[M.path(to_id)] = nil
  return meta
end

--- Recursively delete `<root>/<id>/` including nested `subagents/`.
--- @async
--- @param id string
function M.delete(id)
  meta_cache[M.path(id)] = nil
  async.await(vim.schedule)
  pcall(vim.fs.rm, vim.fs.joinpath(M.root(), id), { recursive = true, force = true })
end

return M
