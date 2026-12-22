--- Built-in tool renderers (`read`, `edit`, `write`, `bash`), path helpers, and location matching.

local render = require('otto.view.render')
local util = require('otto.util')

local M = {}

M.max_output_lines = 50
local SLOW_COMMAND_SEC = 15
local SIMPLE_COMMAND_WIDTH = 100

local FILE_READ_CMDS = { cat = true, head = true, tail = true, sed = true, nl = true, bat = true }
local SEARCH_CMDS = { rg = true, grep = true, ag = true }

--- Whether a bash command is short and single-line enough to show directly instead of `args.description`.
--- @param command string
--- @return boolean
local function is_simple_command(command)
  return not command:find('\n', 1, true) and vim.fn.strdisplaywidth(command) <= SIMPLE_COMMAND_WIDTH
end

--- Whether a bash tool header should display `args.description` instead of `args.command`.
--- @param args table
--- @param trimmed? string
--- @return boolean
local function use_bash_description(args, trimmed)
  return type(args.description) == 'string'
    and args.description ~= ''
    and (not trimmed or not is_simple_command(trimmed))
end

--- @param text string
--- @return string
local function first_line(text) return text:match('[^\n]*') or '' end

--- Split `path` into highlighted directory (`OttoToolArg`) + filename (`OttoPath`) chunks.
--- @param path string
--- @param suffix? otto.Chunks
--- @return otto.Chunks
function M.path_chunks(path, suffix)
  local dir, file = path:match('^(.-/)([^/]+)$')
  local chunks = dir and { { dir, 'OttoToolArg' }, { file, 'OttoPath' } } or { { path, 'OttoPath' } }
  return suffix and vim.list_extend(chunks, suffix) or chunks
end

--- Build a `<verb> <dir/><file>[suffix]` tool header.
--- @param verb string
--- @param path string
--- @param suffix? otto.Chunks
--- @return otto.Chunks
function M.path_header(verb, path, suffix)
  return vim.list_extend({ { verb .. ' ', 'OttoToolName' } }, M.path_chunks(path, suffix))
end

--- @param lines string[]
--- @param filetype? string
--- @return otto.Section
function M.section(lines, filetype)
  return {
    lines = vim.list_slice(lines, 1, M.max_output_lines),
    filetype = filetype,
    truncated = math.max(#lines - M.max_output_lines, 0),
  }
end

--- @class otto.Location
--- @field index integer 1-based line index
--- @field path string
--- @field lnum integer
--- @field width integer

--- Parse a `path:12:` or `path-12-` location prefix from a line.
--- @param line string
--- @return string? path
--- @return string? lnum
function M.parse_location(line)
  local path, _, lnum = line:match('^([^:%s][^:]-)([:-])(%d+)%2')
  return path, lnum
end

--- @param lines string[]
--- @return otto.Location[]
function M.find_locations(lines)
  local out = {}
  for i, line in ipairs(lines) do
    local path, lnum = M.parse_location(line)
    if path ~= nil then table.insert(out, { index = i, path = path, lnum = tonumber(lnum), width = #lnum }) end
  end
  return out
end

--- Generic fallback header for tools without a custom header (or when args are malformed).
--- @param name string
--- @param args table
--- @return otto.Chunks
function M.default_header(name, args)
  if type(args.path) == 'string' then return M.path_header(name, first_line(util.short_path(args.path))) end
  local arg = type(args.description) == 'string' and args.description
    or next(args) ~= nil and vim.json.encode(args)
    or nil
  if arg == nil then return { { name, 'OttoToolName' } } end
  return { { name, 'OttoToolName' }, { ' ' .. first_line(arg), 'OttoToolArg' } }
end

--- Build a tool call's header chunks using its registered `ToolRenderer.header` or fallback.
--- @param call { name: string, args: table }
--- @return otto.Chunks
function M.header(call)
  local renderer = render.get_tool(call.name)
  if renderer and renderer.header then
    local ok, header = pcall(renderer.header, call)
    if ok and type(header) == 'table' and #header > 0 then return header end
  end
  return M.default_header(call.name, call.args or {})
end

--- Append standard failure/background status suffix onto `header`, returning a copy.
--- @param header otto.Chunks
--- @param ev table
--- @param detail? string
--- @return otto.Chunks
function M.append_status(header, ev, detail)
  local out = vim.deepcopy(header)
  if ev.status == 'background' then
    table.insert(out, { '  background', 'OttoToolDetail' })
  elseif ev.status == 'error' then
    table.insert(out, { '  failed', 'OttoToolFailed' })
    if detail and detail ~= '' then table.insert(out, { ' ' .. detail, 'OttoToolDetail' }) end
  end
  return out
end

--- Classify bash output for syntax highlighting or `<CR>` location jumps.
--- @param command string
--- @param text string
--- @return otto.Section
local function bash_output_section(command, text)
  local lines = text == '' and {} or vim.split(text, '\n', { plain = true })
  local section = M.section(lines)
  local trimmed = vim.trim(command)
  local program = trimmed:match('^%S+')
  local git = trimmed:match('^git%s+(%a+)')
  if program == 'diff' or git == 'diff' or git == 'show' then
    section.filetype = 'diff'
  elseif SEARCH_CMDS[program] or git == 'grep' then
    section.locations = true
  elseif FILE_READ_CMDS[program] and not trimmed:find('[|;&<>\n]') then
    local path = trimmed:match('(%S+)$')
    if path then
      section.path = path:gsub('^([\'"])(.*)%1$', '%2')
      section.filetype = vim.filetype.match({ filename = section.path })
      local range = trimmed:match('^sed %-n [\'"]?(%S+)')
      if range ~= nil then
        section.lnum = tonumber(range:match('^(%d+)[,p]'))
      elseif program ~= 'tail' then
        section.lnum = 1
      end
    end
  elseif text:match('^[%[{]') and util.json_decode(text) ~= nil then
    section.filetype = 'json'
  end
  return section
end

--- Generic fallback render result for tools without custom output formatting (or on error).
--- @param call { name: string, args: table }
--- @param ev table
--- @return otto.RenderResult
function M.default_result(call, ev)
  local lines = ev.output and ev.output ~= '' and vim.split(ev.output, '\n', { plain = true }) or {}
  return {
    header = M.append_status(M.header(call), ev, lines[1]),
    sections = #lines > 0 and { M.section(lines) } or {},
  }
end

--- @param call { args?: table }
--- @param ev table
--- @return string?
local function resolve_result_path(call, ev)
  local args = call.args or {}
  local details = type(ev.details) == 'table' and ev.details or nil
  return details and type(details.path) == 'string' and details.path or type(args.path) == 'string' and args.path or nil
end

--- @param ev table
--- @param ctx otto.RenderCtx
--- @return otto.DiffLine[]?
local function parse_details_diff(ev, ctx)
  local details = type(ev.details) == 'table' and ev.details or nil
  local diff_str = details and type(details.diff) == 'string' and details.diff or nil
  if not diff_str or diff_str == '' then return nil end
  local parsed = ctx.parse_diff(diff_str)
  return #parsed > 0 and parsed or nil
end

local builtins_registered = false

--- Register built-in tool renderers (`read`, `edit`, `write`, `bash`) through `otto.view.render`.
function M.register_builtins()
  if builtins_registered then return end
  builtins_registered = true

  render.register_tool('read', {
    summary = 'read %d file',
    header = function(call)
      local args = call.args or {}
      if type(args.path) ~= 'string' then return M.default_header('read', args) end
      local offset, limit = tonumber(args.offset), tonumber(args.limit)
      local suffix --- @type otto.Chunks?
      if offset or limit then
        local first = offset or 1
        suffix = { { ':' .. first .. (limit and ('-' .. (first + limit - 1)) or ''), 'OttoToolArg' } }
      end
      return M.path_header('read', first_line(util.short_path(args.path)), suffix)
    end,
    result = function(call, ev)
      if ev.status ~= 'ok' then return M.default_result(call, ev) end
      local path = resolve_result_path(call, ev)
      if path == nil then return M.default_result(call, ev) end
      local args = call.args or {}
      local details = type(ev.details) == 'table' and ev.details or nil
      local arg_offset, arg_limit = tonumber(args.offset), tonumber(args.limit)
      local det_offset = details and tonumber(details.offset) or nil
      local det_lines = details and tonumber(details.lines_read) or nil
      local det_total = details and tonumber(details.total_lines) or nil

      local first, last
      if det_offset and det_lines and det_lines > 0 then
        first, last = det_offset, det_offset + det_lines - 1
      elseif arg_offset ~= nil or arg_limit ~= nil then
        first = arg_offset or 1
        last = arg_limit and (first + arg_limit - 1) or nil
      end
      return {
        read = {
          path = path,
          first = first,
          last = last,
          total_lines = det_total and det_total > 0 and det_total or nil,
        },
      }
    end,
  })

  render.register_tool('edit', {
    summary = 'edited %d file',
    result = function(call, ev, ctx)
      if ev.status == 'ok' then
        local path = resolve_result_path(call, ev)
        local parsed = path and parse_details_diff(ev, ctx) or nil
        if parsed then return { diff = parsed, diff_path = path } end
      end
      return M.default_result(call, ev)
    end,
  })

  render.register_tool('write', {
    summary = 'wrote %d file',
    result = function(call, ev, ctx)
      if ev.status == 'ok' then
        local path = resolve_result_path(call, ev)
        if path ~= nil then
          local parsed = parse_details_diff(ev, ctx)
          if parsed then return { diff = parsed, diff_path = path } end
          local args = call.args or {}
          local content = type(args.content) == 'string' and args.content or ''
          local lines = content == '' and {} or vim.split((content:gsub('\n$', '')), '\n', { plain = true })
          return { created = { path = path, lines = lines } }
        end
      end
      return M.default_result(call, ev)
    end,
  })

  render.register_tool('bash', {
    summary = 'ran %d command',
    group = 'command',
    header = function(call)
      local args = call.args or {}
      local trimmed = type(args.command) == 'string' and vim.trim(args.command) or nil
      if use_bash_description(args, trimmed) then
        return { { '$', 'OttoToolName' }, { ' ' .. first_line(args.description), 'OttoToolArg' } }
      end
      if not trimmed then return M.default_header('bash', args) end
      local header = { { '$', 'OttoToolName' }, { ' ' .. first_line(trimmed), filetype = 'bash' } }
      local more = #vim.split(trimmed, '\n', { plain = true }) - 1
      if more > 0 then table.insert(header, { ('  +%d lines'):format(more), 'OttoToolDetail' }) end
      return header
    end,
    result = function(call, ev, ctx)
      local args = call.args or {}
      local header = vim.deepcopy(M.header(call))
      local ms = call.at and ev.at and (ev.at - call.at) or nil
      if ms and ms >= SLOW_COMMAND_SEC * 1000 and ev.status ~= 'background' then
        table.insert(header, { '  ' .. util.format_duration_ms(ms), 'OttoStatusTime' })
      end
      local exit_code = type(ev.details) == 'table' and tonumber(ev.details.exit_code) or nil
      if ev.status == 'background' then
        table.insert(header, { '  background', 'OttoToolDetail' })
      elseif exit_code and exit_code ~= 0 then
        table.insert(header, { '  exit ' .. exit_code, 'OttoToolFailed' })
      elseif ev.status == 'error' then
        local first = first_line(ev.output or '')
        table.insert(header, { '  failed', 'OttoToolFailed' })
        if first ~= '' then table.insert(header, { ' ' .. first, 'OttoToolDetail' }) end
      end

      local output = bash_output_section(type(args.command) == 'string' and args.command or '', ev.output or '')
      local sections = #output.lines > 0 and { output } or {}
      if type(args.command) == 'string' then
        local trimmed = vim.trim(args.command)
        local cmd_lines = vim.split(trimmed, '\n', { plain = true })
        if #cmd_lines > 1 or use_bash_description(args, trimmed) then
          table.insert(sections, 1, ctx.section(cmd_lines, 'bash'))
        end
      end
      return {
        header = header,
        sections = sections,
        targets = output.path and { { row = 0, path = output.path, lnum = output.lnum } } or nil,
      }
    end,
  })
end

return M
