--- Lazily-initialized, coalesced async JSONL writer with atomic `meta.json` and `VimLeavePre` drain.

local async = vim.async
local format = require('otto.store.format')
local util = require('otto.util')

--- @class otto.store.Writer
--- @field write fun(self: otto.store.Writer, ev: otto.store.Event)
--- @field flush async fun(self: otto.store.Writer)
--- @field close fun(self: otto.store.Writer)

local M = {}

local active_writers = {} --- @type table<otto.store.Writer, true>

--- @param opts { id: string, file_path: string, meta_path?: string, parent?: { id: string, tool_call_id: string }, root_id?: string, loaded?: otto.store.Loaded }
--- @return otto.store.Writer
function M.new(opts)
  local file_path, meta_path, loaded = opts.file_path, opts.meta_path, opts.loaded
  local header = loaded and loaded.header or format.new_header(opts.id, opts.parent, opts.root_id)
  local meta = loaded and vim.deepcopy(loaded.meta) or nil

  local buffered_states = not loaded and {} or nil
  local recovered_turn_end = loaded and loaded._recovered_turn_end or nil
  local pending = {}
  local fd, flush_task, write_in_flight, meta_dirty, closed = nil, nil, false, false, false
  local writer = {} --- @type otto.store.Writer

  local function ensure_fd()
    if not fd then
      util.mkdirp(vim.fs.dirname(file_path))
      fd = assert(vim.uv.fs_open(file_path, 'a', 420)) -- 0644
    end
    return fd
  end

  local function flush_meta()
    if meta_dirty and meta_path and meta then
      meta_dirty = false
      pcall(util.write_atomic, meta_path, vim.json.encode(meta))
    end
  end

  local function drain_and_close_sync()
    if not buffered_states then
      if #pending > 0 then
        vim.uv.fs_write(ensure_fd(), table.concat(pending), -1)
        pending = {}
      end
      flush_meta()
    end
    if fd then
      pcall(vim.uv.fs_close, fd)
      fd = nil
    end
    active_writers[writer] = nil
  end

  local function schedule_flush()
    if flush_task then return end
    local task
    task = async
      .run('otto.store.write', function()
        async.await(vim.schedule)
        while not closed do
          if #pending > 0 then
            local write_fd, chunk = ensure_fd(), table.concat(pending)
            pending = {}
            write_in_flight = true
            util.uv(4, vim.uv.fs_write, write_fd, chunk, -1)
            write_in_flight = false
          elseif meta_dirty then
            flush_meta()
          else
            break
          end
        end
        if flush_task == task then flush_task = nil end
        if closed then drain_and_close_sync() end
      end)
      :detach()
    if not task:completed() then
      flush_task = task
      task:on_complete(function()
        if flush_task == task then flush_task = nil end
      end)
    end
  end

  function writer:write(ev)
    if closed then return end
    if buffered_states then
      if ev.type == 'state' then
        buffered_states[#buffered_states + 1] = ev
        return
      end
      local first_at = (buffered_states[1] and buffered_states[1].at) or ev.at
      if type(first_at) == 'number' and first_at < header.at then header.at = first_at end
      meta = format.new_meta(header)
      pending[#pending + 1] = vim.json.encode(header) .. '\n'
      for _, state_ev in ipairs(buffered_states) do
        format.fold_meta(meta, state_ev)
        pending[#pending + 1] = vim.json.encode(state_ev) .. '\n'
      end
      buffered_states = nil
      if meta_path then meta_dirty = true end
    elseif recovered_turn_end then
      pending[#pending + 1] = vim.json.encode(recovered_turn_end) .. '\n'
      recovered_turn_end = nil
      if meta_path then meta_dirty = true end
    end

    if format.fold_meta(meta, ev) and meta_path then meta_dirty = true end
    pending[#pending + 1] = vim.json.encode(ev) .. '\n'
    schedule_flush()
  end

  function writer:flush()
    while flush_task and not flush_task:completed() do
      async.pawait(flush_task)
    end
    util.exit_fast_event()
  end

  function writer:close()
    if closed then return end
    closed = true
    if not write_in_flight then drain_and_close_sync() end
  end

  active_writers[writer] = true
  return writer
end

vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('OttoStoreFlush', { clear = true }),
  callback = function()
    for _, w in ipairs(vim.tbl_keys(active_writers)) do
      w:close()
    end
    vim.wait(1000, function() return next(active_writers) == nil end, 5)
  end,
})

return M
