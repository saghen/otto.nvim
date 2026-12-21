--- Pure `otto.session.Event` -> `otto.Op[]` transcript layout engine.

local block = require('otto.view.render.block')
local diff = require('otto.view.render.diff')
local render = require('otto.view.render')
local tables = require('otto.view.render.tables')
local tool = require('otto.view.render.tool')
local tool_group = require('otto.view.render.tool_group')
local util = require('otto.util')

local M = {}

local THINKING_MIN_CHARS = 200
local THINKING_LONG_CHARS = 500
local THINKING_MIN_DURATION_MS = 3000

--- @class otto.Op
--- @field type 'block' | 'turn_end'
--- @field block? otto.Block
--- @field replace? boolean

--- @class otto.PendingCall
--- @field id string
--- @field name string
--- @field args table
--- @field at? integer
--- @field seq? integer

--- @class otto.Layout
--- @field last_kind? otto.BlockKind
--- @field tool_group? otto.ToolGroup
--- @field calls table<string, otto.PendingCall>
--- @field width? integer
--- @field thinking_mode 'collapsed' | 'expanded' | 'hidden'
--- @field private _seq integer
--- @field private _last_thought? otto.ThinkingEntry
--- @field private _has_activity boolean
--- @field private _has_tools boolean
local Layout = {}
Layout.__index = Layout

--- @param opts? { thinking?: 'collapsed' | 'expanded' | 'hidden' }
--- @return otto.Layout
function M.new(opts)
  tool.register_builtins()
  return setmetatable({
    calls = {},
    thinking_mode = opts and opts.thinking or 'collapsed',
    _seq = 0,
    _has_activity = false,
    _has_tools = false,
  }, Layout)
end

--- @return integer
function Layout:_next_seq()
  self._seq = self._seq + 1
  return self._seq
end

--- Whether a block of `kind` gets a blank separator line above it.
--- @param kind otto.BlockKind
--- @return boolean
function Layout:spaced(kind)
  return not (
    (kind == 'tool' or kind == 'thinking')
    and (self.last_kind == 'tool' or self.last_kind == 'assistant' or self.last_kind == 'thinking')
  )
end

--- @param text string
--- @return string[]
local function split_lines(text) return vim.split(text, '\n', { plain = true }) end

--- @param tokens integer
--- @return string
local function format_k_tokens(tokens) return math.floor(tokens / 1000) .. 'k' end

--- Emit one compiled block op, resetting tool-group/thinking continuity as needed.
--- @param blk otto.Block
--- @param opts? { replace?: boolean, keep_group?: boolean, keep_thought?: boolean }
--- @return otto.Op[]
function Layout:_emit(blk, opts)
  if not (opts and opts.keep_group) then self.tool_group = nil end
  if not (opts and opts.keep_thought) then self._last_thought = nil end
  self.last_kind = blk.kind
  return { { type = 'block', block = blk, replace = opts and opts.replace or nil } }
end

--- Build and emit a header + sections block.
--- @param kind otto.BlockKind
--- @param header otto.Chunks
--- @param sections otto.Section[]
--- @param opts? { targets?: otto.BlockTarget[], call?: otto.BlockCall, fold?: boolean, line_hl?: string, spaced?: boolean, replace?: boolean }
--- @return otto.Op[]
function Layout:_titled_block(kind, header, sections, opts)
  opts = opts or {}
  local spaced = opts.spaced ~= nil and opts.spaced or self:spaced(kind)
  local blk = block.new(kind, { spaced = spaced })
  blk:add_chunks('', header)
  blk:add_sections(sections, '', { line_hl = opts.line_hl })
  blk:add_targets(opts.targets, 0)
  blk:add_call(0, #blk.lines, opts.call)
  local fold = opts.fold ~= nil and opts.fold or (#blk.lines > 1)
  if fold then blk:add_fold(0, #blk.lines - 1) end
  return self:_emit(blk, { replace = opts.replace })
end

--- Build and emit a standalone diff block (when no file path is available for group merging).
--- @param header otto.Chunks
--- @param diff_lines otto.DiffLine[]
--- @param path? string
--- @param call_record? otto.BlockCall
--- @return otto.Op[]
function Layout:_diff_block(header, diff_lines, path, call_record)
  local blk = block.new('tool', { spaced = self:spaced('tool') })
  blk:add_chunks('', diff.append_stats(header, diff_lines))
  local first_changed = blk:add_diff(diff_lines, path, '')
  if path then table.insert(blk.targets, { row = 0, path = path, lnum = first_changed }) end
  blk:add_call(0, #blk.lines, call_record)
  blk:add_fold(0, #blk.lines - 1)
  return self:_emit(blk)
end

--- @return otto.RenderCtx
function Layout:_render_ctx()
  return {
    width = self.width,
    section = tool.section,
    parse_diff = diff.parse,
    format_duration = util.format_duration,
  }
end

--- Whether thinking text is substantial enough to display (at least 200 chars, and >= 3s or >= 500 chars).
--- @param text string
--- @param duration_ms integer
--- @return boolean
local function should_show_thinking(text, duration_ms)
  if #text < THINKING_MIN_CHARS then return false end
  return #text >= THINKING_LONG_CHARS or duration_ms >= THINKING_MIN_DURATION_MS
end

--- Add an entry to the active `otto.ToolGroup` and emit its updated block op.
--- @param fn fun(group: otto.ToolGroup)
--- @param opts? { spaced_kind?: otto.BlockKind, keep_thought?: boolean }
--- @return otto.Op[]
function Layout:_add_to_group(fn, opts)
  local replace = self.tool_group ~= nil
  if not replace then
    self.tool_group = tool_group.new(self:spaced(opts and opts.spaced_kind or 'tool'), self.thinking_mode)
  end
  fn(self.tool_group)
  local blk = self.tool_group:build(self.width)
  return blk and self:_emit(blk, { replace = replace, keep_group = true, keep_thought = opts and opts.keep_thought })
    or {}
end

--- @param ev table
--- @return otto.Op[]
function Layout:_on_thinking(ev)
  if self.thinking_mode == 'hidden' or type(ev.text) ~= 'string' then return {} end
  local trimmed = vim.trim(ev.text)
  if trimmed == '' then return {} end
  self._has_activity = true
  local duration_ms = tonumber(ev.duration_ms) or 0

  if self._last_thought ~= nil then
    return self:_add_to_group(function()
      table.insert(self._last_thought.texts, ev.text)
      self._last_thought.duration_ms = self._last_thought.duration_ms + duration_ms
    end, { spaced_kind = 'thinking', keep_thought = true })
  end

  if not should_show_thinking(trimmed, duration_ms) then return {} end

  local seq = self:_next_seq()
  return self:_add_to_group(
    function(g) self._last_thought = g:add_thinking(trimmed, duration_ms, seq) end,
    { spaced_kind = 'thinking', keep_thought = true }
  )
end

--- @param ev table
--- @return otto.Op[]
function Layout:_on_tool_result(ev)
  self._has_activity = true
  self._has_tools = true
  local call = self.calls[ev.id] or { id = ev.id, name = '?', args = {} }
  if ev.status ~= 'background' then self.calls[ev.id] = nil end
  local seq = call.seq or self:_next_seq()

  local call_record = { id = ev.id, name = call.name, args = call.args, output = ev.output }
  local args = call.args or {}
  local details = type(ev.details) == 'table' and ev.details or nil

  -- Built-in `read`, `edit`, and `write` coalesce directly into the active tool group on success
  if ev.status == 'ok' then
    local path = details and type(details.path) == 'string' and details.path
      or type(args.path) == 'string' and args.path
      or nil
    if path ~= nil then
      if call.name == 'read' then
        return self:_add_to_group(function(g) g:add_read(path, args, details, call_record, seq) end)
      elseif call.name == 'edit' or call.name == 'write' then
        local diff_str = details and type(details.diff) == 'string' and details.diff or nil
        local parsed = diff_str and diff_str ~= '' and diff.parse(diff_str) or nil
        if parsed and #parsed > 0 then
          return self:_add_to_group(function(g) g:add_edit(path, parsed, nil, call_record, seq) end)
        elseif call.name == 'write' then
          local content = type(args.content) == 'string' and args.content or ''
          local lines = content == '' and {} or split_lines((content:gsub('\n$', '')))
          return self:_add_to_group(function(g) g:add_edit(path, nil, lines, call_record, seq) end)
        end
      end
    end
  end

  local renderer = render.get_tool(call.name)
  local rendered
  if renderer and renderer.result then
    local ok, res = pcall(renderer.result, call, ev, self:_render_ctx())
    if ok then rendered = res end
  end
  if rendered == nil and renderer and renderer.result then return {} end

  if rendered and rendered.diff ~= nil then
    local diff_lines = type(rendered.diff) == 'string' and diff.parse(rendered.diff) or rendered.diff
    if #diff_lines > 0 then
      local path = rendered.diff_path or args.path
      if type(path) == 'string' then
        return self:_add_to_group(function(g) g:add_edit(path, diff_lines, nil, call_record, seq) end)
      end
      return self:_diff_block(rendered.header or tool.header(call), diff_lines, path, call_record)
    end
  end

  local header, sections, targets, standalone
  if rendered then
    header, sections, targets, standalone =
      rendered.header or tool.header(call), rendered.sections or {}, rendered.targets, rendered.standalone
  else
    local lines = ev.output and ev.output ~= '' and split_lines(ev.output) or {}
    header = tool.append_status(tool.header(call), ev, lines[1])
    sections = #lines > 0 and { tool.section(lines) } or {}
  end

  if standalone == nil then standalone = renderer and renderer.standalone == true or false end
  local exit_code = details and tonumber(details.exit_code) or nil
  local failed = ev.status == 'error' or (exit_code ~= nil and exit_code ~= 0)
  if standalone then
    return self:_titled_block('tool', header, sections, { targets = targets, call = call_record, fold = true })
  end

  local item = { header = header, sections = sections, targets = targets, call = call_record }
  return self:_add_to_group(function(g)
    if failed then
      g:add_failure(item, seq)
    elseif call.name == 'bash' then
      g:add_command(item, seq)
    else
      g:add_tool(call.name, item, seq)
    end
  end)
end

--- @param ev table
--- @return otto.Op[]
function Layout:_on_compaction(ev)
  local before, after = ev.before, ev.after
  local tokens = after and before and ('  %s -> %s tokens'):format(format_k_tokens(before), format_k_tokens(after))
    or before and ('  from %s tokens'):format(format_k_tokens(before))
  local header = { { 'compacted', 'OttoToolName' } }
  if tokens then table.insert(header, { tokens, 'OttoToolDetail' }) end
  local sections = type(ev.summary) == 'string'
      and ev.summary ~= ''
      and { { lines = split_lines(ev.summary), filetype = 'markdown' } }
    or {}
  return self:_titled_block('note', header, sections, { fold = #sections > 0 })
end

--- @param ev table
--- @return otto.Op[]
function Layout:_on_turn_end(ev)
  local aborted = ev.status == 'aborted'
  local duration_ms = tonumber(ev.duration_ms) or 0
  local show_note = aborted or (self._has_activity and (self._has_tools or duration_ms >= 1000))
  local ops = {}
  if show_note then
    local at = math.floor((ev.at or util.epoch_ms()) / 1000)
    local time = os.date('%I:%M', at):gsub('^0', '') .. (os.date('*t', at).hour >= 12 and ' p.m' or ' a.m')
    local text = ('worked for %s · %s %s'):format(util.format_duration_ms(duration_ms), aborted and 'aborted' or 'done', time)
    ops = self:_titled_block('note', { { text, 'OttoStatusDone' } }, {}, { fold = false })
  end
  self.tool_group = nil
  self._last_thought = nil
  self._has_activity = false
  self._has_tools = false
  table.insert(ops, { type = 'turn_end' })
  return ops
end

--- @param ev table
--- @return otto.Op[]
function Layout:_on_custom(ev)
  local fn = render.get_custom(ev.kind)
  if fn ~= nil then
    local ok, res = pcall(fn, ev, self:_render_ctx())
    if not ok or type(res) ~= 'table' then return {} end
    local header = res.header or { { ev.kind, 'OttoToolName' } }
    local sections = res.sections or {}
    if res.diff ~= nil then
      local diff_lines = type(res.diff) == 'string' and diff.parse(res.diff) or res.diff
      if #diff_lines > 0 then return self:_diff_block(header, diff_lines, res.diff_path) end
    end
    return self:_titled_block('note', header, sections, {
      targets = res.targets,
      fold = res.fold ~= nil and res.fold or (#sections > 0),
    })
  end

  if type(ev.text) ~= 'string' or ev.text == '' then return {} end
  return self:_titled_block('note', { { ev.kind, 'OttoToolName' } }, {
    { lines = split_lines(ev.text), filetype = 'markdown' },
  }, { fold = true })
end

--- Purely convert one `otto.session.Event` into transcript `otto.Op[]`.
--- @param ev table
--- @param event_idx? integer
--- @return otto.Op[]
function Layout:add(ev, event_idx)
  if ev.type == 'user' then
    local blk = block.new('user', { spaced = self:spaced('user'), event_idx = event_idx })
    blk:add_markdown(split_lines(ev.text))
    return self:_emit(blk)
  elseif ev.type == 'assistant' then
    if type(ev.text) ~= 'string' or ev.text == '' then return {} end
    self._has_activity = true
    local lines, highlights = tables.render(split_lines(ev.text), self.width or math.huge)
    local blk = block.new('assistant', { spaced = self:spaced('assistant') })
    blk:add_markdown(lines)
    blk.highlights = highlights
    return self:_emit(blk)
  elseif ev.type == 'thinking' then
    return self:_on_thinking(ev)
  elseif ev.type == 'error' then
    local lines = split_lines(ev.message or 'Error')
    local blk = block.new('error', { spaced = self:spaced('error') })
    blk.lines = lines
    for row = 0, #lines - 1 do
      table.insert(blk.highlights, { row = row, col = 0, hl_group = 'DiagnosticError' })
    end
    return self:_emit(blk)
  elseif ev.type == 'tool_call' then
    self._has_tools = true
    self._last_thought = nil
    self.calls[ev.id] = { id = ev.id, name = ev.name, args = ev.args or {}, at = ev.at, seq = self:_next_seq() }
    return {}
  elseif ev.type == 'tool_result' then
    return self:_on_tool_result(ev)
  elseif ev.type == 'compaction' then
    return self:_on_compaction(ev)
  elseif ev.type == 'turn_end' then
    return self:_on_turn_end(ev)
  elseif ev.type == 'custom' then
    return self:_on_custom(ev)
  end
  return {}
end

return M
