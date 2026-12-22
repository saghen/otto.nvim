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

    local len = #content
    if len == 0 then
      return {
        status = 'ok',
        output = '(empty file)',
        details = { path = abs_path, offset = 1, lines_read = 0, total_lines = 0 },
        truncate = false,
      }
    end

    local offset = math.max(1, math.floor(tonumber(args.offset) or 1))
    local limit = args.limit and math.max(1, math.floor(tonumber(args.limit) or 0)) or MAX_LINES
    local last_line = offset + math.min(limit, MAX_LINES) - 1
    local effective_end = content:byte(len) == 10 and (len - 1) or len

    local formatted, pos, total_lines = {}, 1, 0 --- @type string[], integer, integer
    while true do
      local nl = content:find('\n', pos, true)
      if nl and nl > effective_end then nl = nil end
      total_lines = total_lines + 1
      if total_lines >= offset and total_lines <= last_line then
        local line_end = nl and (nl - 1) or effective_end
        if line_end >= pos and content:byte(line_end) == 13 then line_end = line_end - 1 end
        formatted[#formatted + 1] = ('%d: %s'):format(total_lines, content:sub(pos, line_end))
      end
      if not nl then break end
      pos = nl + 1
    end

    if offset > total_lines then
      return {
        status = 'error',
        output = ('offset %d exceeds file length (%d lines)'):format(offset, total_lines),
      }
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
