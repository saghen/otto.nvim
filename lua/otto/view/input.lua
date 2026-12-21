--- Prompt-buffer input region helpers (lines from the `:` prompt mark to EOF).

local M = {}

--- @param bufnr integer
--- @return integer 0-indexed row of the first input line
function M.row(bufnr) return math.max(vim.api.nvim_buf_get_mark(bufnr, ':')[1] - 1, 0) end

--- @param bufnr integer
--- @return string
function M.get(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, M.row(bufnr), -1, false)
  return table.concat(lines, '\n')
end

--- Replace the prompt input text.
--- @param bufnr integer
--- @param text string
function M.set(bufnr, text)
  vim.api.nvim_buf_set_lines(bufnr, M.row(bufnr), -1, false, vim.split(text, '\n', { plain = true }))
end

return M
