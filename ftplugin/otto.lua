--- Buffer/window options, statuscolumn, input anchoring, and `<Plug>` maps for `filetype = 'otto'`.

if vim.b.did_ftplugin then return end
vim.b.did_ftplugin = true

local buffers = require('otto.view.buffers')
local highlight = require('otto.view.render.highlight')
local history = require('otto.view.ui.history')
local input = require('otto.view.input')
local keymaps = require('otto.view.ui.keymaps')
local scroll = require('otto.view.ui.scroll')
local views = require('otto.view')

-- Define `<Plug>(otto-*)` maps before `after/ftplugin/otto.lua` runs.
keymaps.define_plugs()

local bufnr = vim.api.nvim_get_current_buf()
local group = vim.api.nvim_create_augroup('otto.buffer', { clear = false })
vim.b.undo_ftplugin = ("lua vim.api.nvim_clear_autocmds({ group = 'otto.buffer', buffer = %d })"):format(bufnr)

-- Default conceal on; `after/ftplugin/otto.lua` or `FileType otto` can override before `BufWinEnter`.
local init_win
if vim.api.nvim_win_get_buf(0) == bufnr then
  vim.wo[0][0].conceallevel = 2
  init_win = vim.api.nvim_get_current_win()
end
local conceallevel --- @type integer?

--- @return otto.View?
local function current_view() return buffers.get(bufnr) end

vim.api.nvim_create_autocmd('BufWinEnter', {
  group = group,
  buffer = bufnr,
  callback = function()
    local wo = vim.wo[0][0]
    local win = vim.api.nvim_get_current_win()
    if conceallevel == nil then conceallevel = win == init_win and wo.conceallevel or 2 end
    wo.foldmethod = 'manual'
    local view = current_view()
    if view ~= nil then view.transcript:reapply_folds() end
    wo.foldtext = ''
    wo.conceallevel = conceallevel
    wo.wrap = true
    wo.linebreak = true
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = 'no'
    wo.statuscolumn = "%!v:lua.require'otto.view'.statuscolumn()"
    wo.foldcolumn = '0'
    wo.winhighlight = 'Folded:Normal'
    vim.schedule(function()
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then scroll.remember(win) end
    end)
  end,
})

vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
  group = group,
  buffer = bufnr,
  callback = function()
    local view = current_view()
    if view == nil then return end
    view.transcript:sync_input_mark()
    highlight.input(bufnr)
  end,
})

vim.api.nvim_create_autocmd('InsertEnter', {
  group = group,
  buffer = bufnr,
  callback = function()
    if current_view() == nil then return end
    local input_lnum = input.row(bufnr) + 1
    if vim.fn.line('.') >= input_lnum then return end
    vim.api.nvim_win_set_cursor(0, { input_lnum, 0 })
    vim.v.char = 'moved'
  end,
})

vim.api.nvim_create_autocmd('BufUnload', {
  group = group,
  buffer = bufnr,
  callback = function()
    if current_view() == nil then return end
    history.save_drafts({ bufnr })
    views.unload(bufnr)
  end,
})
