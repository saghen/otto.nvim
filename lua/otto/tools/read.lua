--- Built-in buffer-aware `read` tool (`parallel = true`).

local fs = require('otto.tools.fs')
local tools = require('otto.tools')

local MAX_LINES = 2000

--- @type otto.Tool
return {
  name = 'read',
  description = 'Read a file with 1-based line numbers (buffer-aware when loaded in Neovim).',
  parallel = true,
  parameters = {
    type = 'object',
    properties = {
      path = { type = 'string', description = 'File path (absolute or relative to cwd).' },
      offset = { type = 'integer', description = '1-based starting line number (default 1).' },
      limit = { type = 'integer', description = 'Maximum number of lines to read.' },
    },
    required = { 'path' },
  },
  execute = function(_, args, ctx)
    if type(args.path) ~= 'string' or args.path == '' then return { status = 'error', output = 'path is required' } end

    local abs_path = fs.resolve_path(args.path, ctx.cwd)
    local content, err = fs.read(abs_path)
    if content == nil then return { status = 'error', output = err } end

    local lines = fs.split_lines(content)
    local total_lines = #lines
    local offset = math.max(1, math.floor(tonumber(args.offset) or 1))
    if total_lines == 0 then
      return {
        status = 'ok',
        output = '(empty file)',
        details = { path = abs_path, offset = 1, lines_read = 0, total_lines = 0 },
        truncate = false,
      }
    end
    if offset > total_lines then
      return {
        status = 'error',
        output = ('offset %d exceeds file length (%d lines)'):format(offset, total_lines),
      }
    end

    local limit = args.limit and math.max(1, math.floor(tonumber(args.limit) or 0)) or MAX_LINES
    local last_line = math.min(total_lines, offset + math.min(limit, MAX_LINES) - 1)

    local formatted = {} --- @type string[]
    for i = offset, last_line do
      formatted[#formatted + 1] = ('%d: %s'):format(i, lines[i])
    end

    local truncated = tools.truncate(table.concat(formatted, '\n'), {
      max_lines = MAX_LINES,
      max_bytes = 51200,
      max_chars_per_line = 2000,
      mode = 'head',
      overflow_file = false,
    })

    local lines_read = truncated.text == '' and 0 or (select(2, truncated.text:gsub('\n', '\n')) + 1)
    local end_line = offset + lines_read - 1
    local output = truncated.text
    if end_line < total_lines then
      output = output
        .. ('\n[Showing lines %d-%d of %d. Pass offset=%d to read more.]'):format(
          offset,
          end_line,
          total_lines,
          end_line + 1
        )
    end

    return {
      status = 'ok',
      output = output,
      details = {
        path = abs_path,
        offset = offset,
        lines_read = lines_read,
        total_lines = total_lines,
        truncated = truncated.truncated or end_line < total_lines,
      },
      truncate = false,
    }
  end,
}
