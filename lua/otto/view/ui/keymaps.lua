--- Buffer-local keymaps from `config.view.keymaps` via `<Plug>(otto-<command>)` (preserving ftplugin maps).

local buffers = require('otto.view.buffers')
local config = require('otto.config')
local util = require('otto.util')

local M = {}

--- Define `<Plug>(otto-<name>)` mapping for one command.
--- @param command otto.Command
function M.define_plug(command)
  local commands = require('otto.view.ui.commands')
  vim.keymap.set(command.modes or 'n', commands.plug(command.name), function()
    local view = buffers.current()
    if view == nil then return '' end
    return commands.run(view, command.name)
  end, { desc = 'Otto: ' .. (command.description or command.name), expr = command.keys ~= nil })
end

--- Ensure built-in commands and their `<Plug>(otto-*)` maps are defined (before `after/ftplugin/otto.lua`).
function M.define_plugs() require('otto.view.ui.commands').register_builtins() end

--- @param lhs string
--- @param mode string
--- @param name string
--- @return otto.Command?
--- @return string?
local function resolve_command(lhs, mode, name)
  local commands = require('otto.view.ui.commands')
  local command = commands.get(name)
  if command == nil then return nil, ('keymaps[%s]: unknown command %s'):format(lhs, vim.inspect(name)) end
  if not vim.list_contains(command.modes or { 'n' }, mode) then
    return nil, ('keymaps[%s]: %s has no keymap in mode %s'):format(lhs, name, mode)
  end
  return command
end

--- Attach configured keymaps to `view.bufnr` without overwriting existing buffer-local mappings.
--- @param view otto.View
function M.attach(view)
  local commands = require('otto.view.ui.commands')
  commands.register_builtins()

  local bufnr = view.bufnr
  local maps = config.view.keymaps
  vim.api.nvim_buf_call(bufnr, function()
    for _, prev in ipairs(vim.b.otto_keymaps or {}) do
      if vim.fn.maparg(prev.lhs, prev.mode, false, true).rhs == prev.rhs then
        pcall(vim.keymap.del, prev.mode, prev.lhs, { buf = bufnr })
      end
    end
    local applied = {}
    if type(maps) == 'table' then
      for lhs, value in pairs(maps) do
        for mode, name in pairs(commands.by_mode(value, lhs)) do
          local command, err = resolve_command(lhs, mode, name)
          if err then util.notify(err) end
          if command and vim.fn.maparg(lhs, mode, false, true).buffer ~= 1 then
            local rhs = commands.plug(name)
            vim.keymap.set(mode, lhs, rhs, {
              buf = bufnr,
              desc = command.name:gsub('_', ' '):gsub('^%l', string.upper),
            })
            table.insert(applied, { mode = mode, lhs = lhs, rhs = rhs })
          end
        end
      end
    end
    vim.b.otto_keymaps = applied
  end)
end

return M
