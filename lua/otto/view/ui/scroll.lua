--- Sticky follow-tail scroll tracking per window as output arrives above the input.

local input = require('otto.view.input')

local M = {}

--- @class otto.Scroll
--- @field height integer
--- @field offset? integer Lines below input at window bottom, or nil when pinned to EOF

--- Remember whether `win` is currently showing the input region.
--- @param win integer
function M.remember(win)
  local bufnr = vim.api.nvim_win_get_buf(win)
  vim.w[win].otto_scroll = vim.api.nvim_win_call(win, function()
    local bottom = vim.fn.line('w$')
    local input_lnum = input.row(bufnr) + 1
    if bottom < input_lnum then return nil end
    local offset = bottom < vim.api.nvim_buf_line_count(bufnr) and bottom - input_lnum or nil
    return { height = vim.api.nvim_win_get_height(win), offset = offset }
  end)
end

--- Restore `win`'s remembered bottom offset relative to the input row.
--- @param win integer
local function restore(win)
  local scroll = vim.w[win].otto_scroll --- @type otto.Scroll?
  if scroll == nil then return end
  local bufnr = vim.api.nvim_win_get_buf(win)
  vim.api.nvim_win_call(win, function()
    local last = vim.api.nvim_buf_line_count(bufnr)
    local input_lnum = input.row(bufnr) + 1
    local cursor = vim.api.nvim_win_get_cursor(win)
    local scrolloff = vim.api.nvim_get_option_value('scrolloff', { win = win, scope = 'local' })
    vim.wo[win].scrolloff = 0
    vim.api.nvim_win_set_cursor(win, { math.min(input_lnum + (scroll.offset or last), last), 0 })
    vim.cmd('normal! zb')
    vim.api.nvim_set_option_value('scrolloff', scrolloff, { win = win, scope = 'local' })
    vim.cmd('normal! H')
    if cursor[1] >= vim.fn.line('.') then vim.api.nvim_win_set_cursor(win, cursor) end
  end)
end

--- Keep every window showing `bufnr` pinned to the same input line as transcript lines change.
--- @param bufnr integer
function M.follow(bufnr)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    restore(win)
    M.remember(win)
  end
end

--- Re-anchor scroll on window height changes, otherwise update remembered scroll position.
--- @param win integer
function M.scrolled(win)
  local scroll = vim.w[win].otto_scroll
  if scroll ~= nil and scroll.height ~= vim.api.nvim_win_get_height(win) then restore(win) end
  M.remember(win)
end

return M
