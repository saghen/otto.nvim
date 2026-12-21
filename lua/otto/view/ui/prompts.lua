--- Prompt jump picker with live scroll preview.

local pick = require('otto.view.ui.pick')
local util = require('otto.util')

local M = {}

--- Pick a prompt from the session transcript and jump to it (with live scroll preview).
--- @param view otto.View
function M.pick(view)
  local list = view.transcript:prompts()
  if #list == 0 then return util.notify('no prompts yet', vim.log.levels.WARN) end

  local items = {}
  for i = #list, 1, -1 do
    local p = list[i]
    table.insert(items, { index = i, row = p.row, event_idx = p.event_idx, text = p.text })
  end

  local win = vim.api.nvim_get_current_buf() == view.bufnr and vim.api.nvim_get_current_win()
    or vim.fn.bufwinid(view.bufnr)
  local saved = win ~= -1 and vim.api.nvim_win_call(win, vim.fn.winsaveview) or nil

  local function has_win() return win ~= -1 and vim.api.nvim_win_is_valid(win) end

  pick.select({
    prompt = 'Prompt: ',
    items = items,
    format = function(item)
      local lines = vim.split(item.text, '\n', { plain = true })
      local chunks = { { lines[1] } }
      if #lines > 1 then table.insert(chunks, { ('  +%d lines'):format(#lines - 1), 'Comment' }) end
      return chunks, { { tostring(item.index), 'Comment' } }
    end,
    text = function(item) return item.text end,
    preview = function(item)
      if not has_win() then return end
      vim.api.nvim_win_call(win, function()
        if item == nil then
          if saved then vim.fn.winrestview(saved) end
          return
        end
        vim.api.nvim_win_set_cursor(win, { item.row + 1, 0 })
        vim.cmd('normal! zt')
      end)
    end,
    on_accept = function(item)
      if has_win() then vim.api.nvim_win_set_cursor(win, { item.row + 1, 0 }) end
    end,
  })
end

return M
