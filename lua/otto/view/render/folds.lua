--- Manual fold management for transcript blocks.

local M = {}

--- @class otto.Fold
--- @field top integer 1-indexed, like Ex ranges
--- @field bottom integer
--- @field nested boolean Inside the fold of a group

--- @param fold otto.Fold
local function create(fold)
  if fold.bottom > fold.top then vim.cmd(('%d,%dfold'):format(fold.top, fold.bottom)) end
end

--- Add a closed fold in each window currently displaying `bufnr`.
--- @param bufnr integer
--- @param list otto.Fold[]
--- @param top integer
--- @param bottom integer
--- @param nested boolean
--- @return otto.Fold
function M.add(bufnr, list, top, bottom, nested)
  local fold = { top = top, bottom = bottom, nested = nested }
  table.insert(list, fold)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.wo[win].foldmethod == 'manual' then vim.api.nvim_win_call(win, function() create(fold) end) end
  end
  return fold
end

--- Re-apply all recorded folds in the current window (`foldmethod == 'manual'`).
--- @param list otto.Fold[]
function M.apply(list)
  vim.cmd('normal! zE')
  -- inside-out so outer folds cleanly wrap nested folds
  for _, nested in ipairs({ true, false }) do
    for _, fold in ipairs(list) do
      if fold.nested == nested then create(fold) end
    end
  end
end

return M
