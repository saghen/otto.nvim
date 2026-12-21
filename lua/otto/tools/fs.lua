--- Internal buffer-aware file I/O helpers shared by `read`, `edit`, and `write` tools.

local config = require('otto.config')
local util = require('otto.util')

local M = {}

--- Resolve `path` (absolute, `~`, or relative to `cwd`) into a normalized absolute path.
--- @param path string
--- @param cwd string
--- @return string
function M.resolve_path(path, cwd)
  if path:sub(1, 1) == '~' then path = vim.fs.normalize(path) end
  if path:sub(1, 1) ~= '/' and not path:match('^%a:[/\\]') then path = vim.fs.joinpath(cwd, path) end
  return vim.fs.normalize(path)
end

--- Split file `content` into lines consistently for both buffer and disk representations.
--- @param content string
--- @return string[]
function M.split_lines(content)
  local normalized = content:gsub('\r\n', '\n')
  local has_trailing_newline = normalized:sub(-1) == '\n'
  if has_trailing_newline then normalized = normalized:sub(1, -2) end
  return (normalized == '' and not has_trailing_newline) and {} or vim.split(normalized, '\n', { plain = true })
end

local function find_loaded_buf(abs_path)
  local real_target = vim.uv.fs_realpath(abs_path) or abs_path
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= '' then
        local normalized_name = vim.fs.normalize(name)
        if normalized_name == abs_path or (vim.uv.fs_realpath(normalized_name) or normalized_name) == real_target then
          -- reload if the file changed on disk, silent! skips vim's 1s pause on E211
          vim.cmd('silent! checktime ' .. buf)
          return buf
        end
      end
    end
  end
  return nil
end

--- Buffer-aware file read: returns `(content, eol)` or `(nil, err)`.
--- @async
--- @param abs_path string
--- @return string? content
--- @return string eol_or_err
function M.read(abs_path)
  util.exit_fast_event()
  local buf = find_loaded_buf(abs_path)
  if buf then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local eol = vim.bo[buf].fileformat == 'dos' and '\r\n' or '\n'
    local content = table.concat(lines, eol)
    if vim.bo[buf].endofline and #content > 0 then content = content .. eol end
    return content, eol
  end

  local data, err = util.read_file(abs_path)
  if not data then return nil, tostring(err) end
  return data, data:find('\r\n', 1, true) and '\r\n' or '\n'
end

--- Apply minimal line-range splice into a loaded buffer so marks/folds/extmarks outside the edit survive.
--- @param buf integer
--- @param new_lines string[]
local function patch_buf_lines(buf, new_lines)
  local old_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local old_count, new_count = #old_lines, #new_lines
  local common_prefix = 0
  while
    common_prefix < old_count
    and common_prefix < new_count
    and old_lines[common_prefix + 1] == new_lines[common_prefix + 1]
  do
    common_prefix = common_prefix + 1
  end
  local common_suffix = 0
  while
    common_suffix < (old_count - common_prefix)
    and common_suffix < (new_count - common_prefix)
    and old_lines[old_count - common_suffix] == new_lines[new_count - common_suffix]
  do
    common_suffix = common_suffix + 1
  end
  if common_prefix == old_count and common_prefix == new_count then return end
  vim.api.nvim_buf_set_lines(
    buf,
    common_prefix,
    old_count - common_suffix,
    false,
    vim.list_slice(new_lines, common_prefix + 1, new_count - common_suffix)
  )
end

--- Buffer-aware file write: patches loaded buffer + `:silent noautocmd write` + `BufWritePost`, or writes via `vim.uv`.
--- @async
--- @param abs_path string
--- @param content string
function M.write(abs_path, content)
  util.exit_fast_event()
  local dir = vim.fs.dirname(abs_path)
  if dir and dir ~= '' then util.mkdirp(dir) end

  local buf = find_loaded_buf(abs_path)
  if buf then
    if not vim.bo[buf].modifiable then error(('buffer for %s is not modifiable'):format(abs_path), 0) end
    if vim.bo[buf].modified and not config.tools.write_modified then
      error(('buffer for %s has unsaved changes, ask the user to save or discard them'):format(abs_path), 0)
    end
    patch_buf_lines(buf, M.split_lines(content))
    vim.api.nvim_buf_call(buf, function()
      vim.cmd('silent noautocmd write')
      -- noautocmd skips format-on-save, but lsp didSave and signs still need the event
      vim.api.nvim_exec_autocmds('BufWritePost', { buffer = buf, modeline = false })
    end)
    return
  end

  local fd = assert(vim.uv.fs_open(abs_path, 'w', 420)) -- 0644
  local ok, err = true, nil
  if #content > 0 then
    ok, err = vim.uv.fs_write(fd, content, 0)
  end
  vim.uv.fs_close(fd)
  if not ok then error(err, 0) end
end

return M
