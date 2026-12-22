--- Lazily-initialized, coalesced async JSONL writer with `meta.json` updates and `VimLeavePre` drain.

local async = vim.async
local format = require('otto.store.format')
local util = require('otto.util')

--- @class otto.store.Writer
--- @field write fun(self: otto.store.Writer, ev: otto.store.Event)
--- @field flush async fun(self: otto.store.Writer)
--- @field close fun(self: otto.store.Writer)

local M = {}

local in_flight = 0

--- @async
local function write_file(path, mode, data)
  local _, fd = async.await(4, vim.uv.fs_open, path, mode, 420) -- 0644
  if not fd then return end
  async.await(4, vim.uv.fs_write, fd, data, mode == 'a' and -1 or 0)
  async.await(2, vim.uv.fs_close, fd)
end

--- @param opts { id: string, file_path: string, meta_path?: string, parent?: { id: string, tool_call_id: string }, root_id?: string, loaded?: otto.store.Loaded }
--- @return otto.store.Writer
function M.new(opts)
  local file_path, meta_path, loaded = opts.file_path, opts.meta_path, opts.loaded
  local header = loaded and loaded.header or format.new_header(opts.id, opts.parent, opts.root_id)
  local meta = (meta_path and loaded) and vim.deepcopy(loaded.meta) or nil

  local buffered_states = not loaded and {} or nil
  local recovered_turn_end = loaded and loaded._recovered_turn_end or nil
  local pending, lock = {}, async.semaphore(1)
  local scheduled, dir_ready, meta_dirty, closed = false, loaded ~= nil, false, false
  local writer = {} --- @type otto.store.Writer

  local function take_chunk()
    if #pending == 0 then return nil end
    if not dir_ready then
      util.mkdirp(vim.fs.dirname(file_path))
      dir_ready = true
    end
    local chunk = table.concat(pending)
    pending = {}
    return chunk
  end

  local function schedule_flush()
    if scheduled then return end
    scheduled = true
    in_flight = in_flight + 1
    async
      .run('otto.store.write', function()
        util.finally(function()
          async.await(vim.schedule)
          lock:with(function()
            scheduled = false
            while #pending > 0 or meta_dirty do
              local chunk = take_chunk()
              if chunk then write_file(file_path, 'a', chunk) end
              if meta_dirty then
                meta_dirty = false
                write_file(meta_path, 'w', vim.json.encode(meta))
              end
            end
          end)
        end, function() in_flight = in_flight - 1 end)
      end)
      :detach()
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
      if meta_path then
        meta = format.new_meta(header)
        meta_dirty = true
      end
      pending[#pending + 1] = vim.json.encode(header) .. '\n'
      for _, state_ev in ipairs(buffered_states) do
        if meta then format.fold_meta(meta, state_ev) end
        pending[#pending + 1] = vim.json.encode(state_ev) .. '\n'
      end
      buffered_states = nil
    elseif recovered_turn_end then
      pending[#pending + 1] = vim.json.encode(recovered_turn_end) .. '\n'
      recovered_turn_end = nil
      if meta then meta_dirty = true end
    end

    if meta and format.fold_meta(meta, ev) and (ev.type == 'turn_end' or ev.type == 'state') then
      meta_dirty = true
    end
    pending[#pending + 1] = vim.json.encode(ev) .. '\n'
    schedule_flush()
  end

  function writer:flush()
    while scheduled do
      async.await(vim.schedule)
    end
    lock:with(function() end)
    util.exit_fast_event()
  end

  function writer:close()
    if closed then return end
    closed = true
    local chunk = take_chunk()
    if not chunk then return end
    local fd = vim.uv.fs_open(file_path, 'a', 420)
    if fd then
      vim.uv.fs_write(fd, chunk, -1)
      vim.uv.fs_close(fd)
    end
  end

  return writer
end

vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('OttoStoreFlush', { clear = true }),
  callback = function()
    vim.wait(1000, function() return in_flight == 0 end, 5)
  end,
})

return M
