--- Tool registry (`register`, `unregister`, `get`, `list`), truncation, and built-in registration.

local util = require('otto.util')

--- @class otto.tools.Ctx
--- @field session otto.Session
--- @field call_id string
--- @field cwd string
--- @field on_output? fun(chunk: string)

--- @class otto.tools.StatusCtx
--- @field session otto.Session
--- @field call otto.store.Event Original `tool_call`.
--- @field result otto.store.Event Initial `tool_result` with `status = 'background'`.

--- @class otto.tools.Result
--- @field status 'ok' | 'error' | 'background'
--- @field output? string
--- @field details? table
--- @field truncate? boolean
--- @field finish? async fun(): otto.tools.Result

--- @class otto.tools.TruncateOpts
--- @field max_lines? integer
--- @field max_bytes? integer
--- @field max_chars_per_line? integer
--- @field mode? 'head' | 'tail'
--- @field overflow_file? boolean

--- @class otto.tools.TruncateResult
--- @field text string
--- @field truncated boolean
--- @field total_lines integer
--- @field total_bytes integer
--- @field overflow_file? string

--- @class otto.Tool
--- @field name string
--- @field description string
--- @field parameters table
--- @field parallel? boolean
--- @field render? otto.ToolRenderer
--- @field status? fun(self: otto.Tool, ctx: otto.tools.StatusCtx): string? Live, plain-text background task status.
--- @field execute async fun(self: otto.Tool, args: table, ctx: otto.tools.Ctx): otto.tools.Result

local M = {}

M.DEFAULT_MAX_BYTES = 40960

local registry = {} --- @type table<string, otto.Tool>

--- @param tool otto.Tool
function M.register(tool)
  assert(type(tool) == 'table' and type(tool.name) == 'string', 'tool.name is required')
  assert(type(tool.execute) == 'function', 'tool.execute must be a function')
  registry[tool.name] = tool
end

--- @param name string
function M.unregister(name) registry[name] = nil end

--- @param name string
--- @return otto.Tool?
function M.get(name) return registry[name] end

--- Get live status, falling back to the first line of the initial background response.
--- @param ctx otto.tools.StatusCtx
--- @return string?
function M.status(ctx)
  local tool = M.get(ctx.call.name)
  if tool and tool.status then
    local ok, status = pcall(tool.status, tool, ctx)
    if ok and type(status) == 'string' and status ~= '' then return status end
  end
  return (ctx.result.output or ''):match('^[^\r\n]+')
end

--- List registered tools sorted by `name`, optionally filtered by allowlist `names`.
--- @param names? string[]
--- @return otto.Tool[]
function M.list(names)
  local allowlist --- @type table<string, true>?
  if names ~= nil then
    allowlist = {}
    for _, n in ipairs(names) do
      allowlist[n] = true
    end
  end
  local out = {} --- @type otto.Tool[]
  for name, tool in pairs(registry) do
    if not allowlist or allowlist[name] then out[#out + 1] = tool end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local function count_newlines(text)
  local count, pos = 0, 1
  while true do
    local nl = text:find('\n', pos, true)
    if not nl then return count end
    count, pos = count + 1, nl + 1
  end
end

--- Truncate `text` by line count, byte cap, and per-line character cap from `'head'` or `'tail'`.
--- @param text string
--- @param opts? otto.tools.TruncateOpts
--- @return otto.tools.TruncateResult
function M.truncate(text, opts)
  opts = opts or {}
  local total_bytes = #text
  if total_bytes == 0 then return { text = '', truncated = false, total_lines = 0, total_bytes = 0 } end

  local max_lines, max_bytes, max_chars_per_line = opts.max_lines, opts.max_bytes, opts.max_chars_per_line
  local is_tail = opts.mode == 'tail'

  if not max_lines and not max_chars_per_line and (not max_bytes or total_bytes <= max_bytes) then
    return { text = text, truncated = false, total_lines = count_newlines(text) + 1, total_bytes = total_bytes }
  end

  local work, total_lines, truncated = text, nil, false
  if not max_chars_per_line and max_bytes and total_bytes > max_bytes then
    total_lines = count_newlines(text) + 1
    work = is_tail and text:sub(-max_bytes - 1) or text:sub(1, max_bytes + 1)
    truncated = true
  end

  local lines = vim.split(work, '\n', { plain = true })
  local line_count = #lines
  total_lines = total_lines or line_count
  local first, last, step = 1, line_count, 1
  if is_tail then
    first, last, step = line_count, 1, -1
  end

  local kept_lines, kept_bytes = 0, 0
  for i = first, last, step do
    if max_lines and kept_lines >= max_lines then
      truncated = true
      break
    end
    local line = lines[i]
    if max_chars_per_line and #line > max_chars_per_line then
      line = line:sub(1, max_chars_per_line) .. '...'
      lines[i] = line
      truncated = true
    end
    local line_bytes = #line + (kept_lines > 0 and 1 or 0)
    if max_bytes and kept_bytes + line_bytes > max_bytes then
      if kept_lines == 0 and max_bytes > 0 then
        lines[i] = is_tail and line:sub(-max_bytes) or line:sub(1, max_bytes)
        kept_lines = 1
      end
      truncated = true
      break
    end
    kept_lines = kept_lines + 1
    kept_bytes = kept_bytes + line_bytes
  end

  local out = is_tail and table.concat(lines, '\n', line_count - kept_lines + 1, line_count)
    or table.concat(lines, '\n', 1, kept_lines)

  local overflow_file --- @type string?
  if truncated and opts.overflow_file ~= false then
    local ok, path = pcall(util.write_temp, 'otto-output-XXXXXX', text)
    if ok then overflow_file = path end
    out = out
      .. ('\n[Output truncated: showing %d/%d lines (%d/%d bytes)%s]'):format(
        kept_lines,
        total_lines,
        #out,
        total_bytes,
        overflow_file and ('. Full output saved to ' .. overflow_file) or ''
      )
  end

  return {
    text = out,
    truncated = truncated,
    total_lines = total_lines,
    total_bytes = total_bytes,
    overflow_file = overflow_file,
  }
end

--- Register all built-in tools (`read`, `edit`, `write`, `bash`, `task`).
function M.register_builtins()
  for _, name in ipairs({ 'read', 'edit', 'write', 'bash', 'task' }) do
    M.register(require('otto.tools.' .. name))
  end
end

package.loaded['otto.tools'] = M
M.register_builtins()

return M
