--- Serialized, fast-event-safe, abort-safe interactive user prompt helpers (`otto.ui`).

local async = vim.async
local util = require('otto.util')

local M = {}

local prompt_lock = async.semaphore(1)

local function fire_request(kind, opts)
  vim.api.nvim_exec_autocmds('User', {
    pattern = 'OttoRequest',
    modeline = false,
    data = { kind = kind, prompt = opts and opts.prompt or nil },
  })
end

--- Await a callback-based `vim.ui.*` prompt with `Closable` cancellation safety.
--- @async
local function await_ui(invoke)
  return async.await(function(done)
    local settled = false
    local function finish(...)
      if settled then return end
      settled = true
      done(...)
    end
    invoke(finish)
    return {
      is_closing = function() return settled end,
      close = function(_, cb)
        settled = true
        if cb then cb() end
      end,
    }
  end)
end

--- Present a serialized `vim.ui.select` prompt.
--- @async
--- @generic T
--- @param items T[]
--- @param opts? { prompt?: string, format_item?: fun(item: T): string }
--- @return T? item
--- @return integer? idx
function M.select(items, opts)
  opts = opts or {}
  return prompt_lock:with(function()
    util.exit_fast_event()
    fire_request('select', opts)
    return await_ui(function(finish) vim.ui.select(items, opts, finish) end)
  end)
end

--- Present a serialized `vim.ui.input` (or `inputsecret` when `opts.secret = true`) prompt.
--- @async
--- @param opts? { prompt?: string, default?: string, completion?: string, secret?: boolean }
--- @return string?
function M.input(opts)
  opts = opts or {}
  return prompt_lock:with(function()
    util.exit_fast_event()
    fire_request('input', opts)
    if opts.secret then
      local ok, value = pcall(vim.fn.inputsecret, opts.prompt or '')
      if not ok or value == '' then return nil end
      return value
    end
    return await_ui(function(finish) vim.ui.input(opts, finish) end)
  end)
end

--- Present a serialized yes/no confirmation prompt.
--- @async
--- @param prompt string
--- @param opts? { default?: boolean }
--- @return boolean
function M.confirm(prompt, opts)
  opts = opts or {}
  local choices = opts.default == false and { 'No', 'Yes' } or { 'Yes', 'No' }
  local select_opts = { prompt = prompt }
  return prompt_lock:with(function()
    util.exit_fast_event()
    fire_request('confirm', select_opts)
    local choice = await_ui(function(finish) vim.ui.select(choices, select_opts, finish) end)
    return choice == 'Yes'
  end)
end

return M
