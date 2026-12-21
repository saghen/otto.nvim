--- Built-in buffer-aware exact-match `edit` tool (`parallel = false`).

local fs = require('otto.tools.fs')

local function trim_trailing_whitespace(line) return (line:gsub('[ \t]+$', '')) end

--- Single-pass literal replacement enforcing uniqueness unless `replace_all` is true.
--- @return string? updated
--- @return integer count
local function replace_literal(haystack, needle, replacement, replace_all)
  local parts, cursor, count = {}, 1, 0
  while true do
    local match_start, match_end = haystack:find(needle, cursor, true)
    if not match_start then break end
    count = count + 1
    if count == 1 or replace_all then
      parts[#parts + 1] = haystack:sub(cursor, match_start - 1)
      parts[#parts + 1] = replacement
    end
    cursor = match_end + 1
  end
  if count == 0 or (count > 1 and not replace_all) then return nil, count end
  parts[#parts + 1] = haystack:sub(cursor)
  return table.concat(parts), count
end

--- 3-tier replacement: exact literal -> CRLF-normalized literal -> trailing-whitespace whole-line match.
--- @return string? updated
--- @return integer count
local function replace_content(content, old_string, new_string, eol, replace_all)
  local after, count = replace_literal(content, old_string, new_string, replace_all)
  if count > 0 then return after, count end

  local normalized_content = content:gsub('\r\n', '\n')
  local normalized_old = old_string:gsub('\r\n', '\n')
  local normalized_new = new_string:gsub('\r\n', '\n')

  if normalized_content ~= content or normalized_old ~= old_string then
    after, count = replace_literal(normalized_content, normalized_old, normalized_new, replace_all)
    if count > 0 then return after and (eol == '\r\n' and after:gsub('\n', '\r\n') or after), count end
  end

  local content_lines = vim.split(normalized_content, '\n', { plain = true })
  local trimmed_content_lines = vim.tbl_map(trim_trailing_whitespace, content_lines)
  local trimmed_old_lines = vim.tbl_map(trim_trailing_whitespace, vim.split(normalized_old, '\n', { plain = true }))
  local old_line_count = #trimmed_old_lines
  if old_line_count == 0 or old_line_count > #trimmed_content_lines then return nil, 0 end

  local match_starts, line_idx = {}, 1
  while line_idx <= #trimmed_content_lines - old_line_count + 1 do
    local matched = true
    for j = 1, old_line_count do
      if trimmed_content_lines[line_idx + j - 1] ~= trimmed_old_lines[j] then
        matched = false
        break
      end
    end
    if matched then
      match_starts[#match_starts + 1] = line_idx
      line_idx = line_idx + old_line_count
    else
      line_idx = line_idx + 1
    end
  end

  if #match_starts == 0 or (#match_starts > 1 and not replace_all) then return nil, #match_starts end

  local new_lines = vim.split(normalized_new, '\n', { plain = true })
  local result_lines, cursor = {}, 1
  for _, start_line in ipairs(match_starts) do
    vim.list_extend(result_lines, content_lines, cursor, start_line - 1)
    vim.list_extend(result_lines, new_lines)
    cursor = start_line + old_line_count
  end
  vim.list_extend(result_lines, content_lines, cursor, #content_lines)
  return table.concat(result_lines, eol), #match_starts
end

--- @type otto.Tool
return {
  name = 'edit',
  description = 'Edit a file by replacing an exact string (buffer-aware when loaded in Neovim).',
  parallel = false,
  parameters = {
    type = 'object',
    properties = {
      path = { type = 'string', description = 'File path (absolute or relative to cwd).' },
      old_string = { type = 'string', description = 'Exact text to replace.' },
      new_string = { type = 'string', description = 'Replacement text.' },
      replace_all = { type = 'boolean', description = 'Replace all occurrences instead of requiring uniqueness.' },
    },
    required = { 'path', 'old_string', 'new_string' },
  },
  execute = function(_, args, ctx)
    if type(args.path) ~= 'string' or args.path == '' then return { status = 'error', output = 'path is required' } end
    if type(args.old_string) ~= 'string' or args.old_string == '' then
      return { status = 'error', output = 'old_string must be a non-empty string' }
    end
    if type(args.new_string) ~= 'string' then return { status = 'error', output = 'new_string must be a string' } end
    if args.old_string == args.new_string then
      return { status = 'error', output = 'old_string and new_string are identical' }
    end

    local abs_path = fs.resolve_path(args.path, ctx.cwd)
    local before, eol_or_err = fs.read(abs_path)
    if before == nil then return { status = 'error', output = eol_or_err } end

    local after, count = replace_content(before, args.old_string, args.new_string, eol_or_err, args.replace_all == true)
    if not after then
      local msg = count > 1
          and ('old_string matched %d times; provide more context or set replace_all = true'):format(count)
        or ('old_string not found in %s'):format(args.path)
      return { status = 'error', output = msg }
    end

    fs.write(abs_path, after)
    return {
      status = 'ok',
      output = ('Edited %s (%d replacement%s)'):format(args.path, count, count == 1 and '' or 's'),
      details = { path = abs_path, diff = vim.text.diff(before, after, { ctxlen = 3 }), replacements = count },
    }
  end,
}
