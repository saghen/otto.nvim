--- Built-in buffer-aware `write` tool (`parallel = false`).

local fs = require('otto.tools.fs')

--- @type otto.Tool
return {
  name = 'write',
  description = 'Write content to a file, creating parent directories as needed (buffer-aware when loaded).',
  parallel = false,
  parameters = {
    type = 'object',
    properties = {
      path = { type = 'string', description = 'File path (absolute or relative to cwd).' },
      content = { type = 'string', description = 'Full file contents to write.' },
    },
    required = { 'path', 'content' },
  },
  execute = function(_, args, ctx)
    if type(args.path) ~= 'string' or args.path == '' then return { status = 'error', output = 'path is required' } end
    if type(args.content) ~= 'string' then return { status = 'error', output = 'content must be a string' } end

    local abs_path = fs.resolve_path(args.path, ctx.cwd)
    local before = fs.read(abs_path)

    fs.write(abs_path, args.content)

    local diff = before ~= nil and vim.text.diff(before, args.content, { ctxlen = 3 }) or nil
    return {
      status = 'ok',
      output = ('Wrote %s (%d bytes)'):format(args.path, #args.content),
      details = { path = abs_path, diff = diff },
    }
  end,
}
