--- Compiled `otto.Block` IR and builder shared by `layout.lua` and `tool_group.lua`.

local diff = require('otto.view.render.diff')
local tool = require('otto.view.render.tool')
local util = require('otto.util')

local M = {}

local INDENT = '  '
M.INDENT = INDENT

--- @alias otto.BlockKind 'user' | 'thinking' | 'assistant' | 'tool' | 'error' | 'note'

--- @class otto.BlockHighlight
--- @field row integer 0-based row offset within block
--- @field hl_group? string
--- @field col? integer
--- @field end_col? integer
--- @field conceal? string

--- @class otto.SyntaxSpan
--- @field row integer 0-based row offset within block
--- @field col integer
--- @field lines string[]
--- @field filetype? string
--- @field diff? boolean

--- @class otto.BlockFold
--- @field top integer 0-based row offset within block
--- @field bottom integer 0-based row offset within block
--- @field nested boolean
--- @field deferred? boolean Collapse when the next user turn starts

--- @class otto.BlockCall
--- @field id? string
--- @field name string
--- @field args table
--- @field output? string

--- @class otto.CallSpan
--- @field row integer 0-based row offset within block
--- @field count integer
--- @field call otto.BlockCall

--- @class otto.BlockTarget
--- @field row integer 0-based row offset within block
--- @field count? integer
--- @field path? string
--- @field lnum? integer
--- @field parse? 'diff' | 'location'
--- @field col? integer
--- @field on_open? fun(view: otto.View)

--- @class otto.Block
--- @field kind otto.BlockKind
--- @field spaced boolean
--- @field lines string[]
--- @field highlights otto.BlockHighlight[]
--- @field syntax otto.SyntaxSpan[]
--- @field targets otto.BlockTarget[]
--- @field calls otto.CallSpan[]
--- @field folds otto.BlockFold[]
--- @field event_idx? integer
local Block = {}
Block.__index = Block

--- Create a new compiled block builder.
--- @param kind otto.BlockKind
--- @param opts? { spaced?: boolean, event_idx?: integer }
--- @return otto.Block
function M.new(kind, opts)
  return setmetatable({
    kind = kind,
    spaced = opts and opts.spaced ~= false or false,
    lines = {},
    highlights = {},
    syntax = {},
    targets = {},
    calls = {},
    folds = {},
    event_idx = opts and opts.event_idx or nil,
  }, Block)
end

--- Set markdown body lines on an empty block and schedule markdown highlighting.
--- @param lines string[]
function Block:add_markdown(lines)
  self.lines = lines
  table.insert(self.syntax, { row = 0, col = 0, lines = lines, filetype = 'markdown' })
end

--- Append a highlighted line of `chunks` (with `indent`), returning its 0-based row offset.
--- @param indent string
--- @param chunks otto.Chunks
--- @return integer
function Block:add_chunks(indent, chunks)
  local row = #self.lines
  table.insert(self.lines, indent .. util.join(chunks))
  local col = #indent
  for _, chunk in ipairs(chunks) do
    local text = chunk[1]
    if chunk[2] ~= nil and #text > 0 then
      table.insert(self.highlights, { row = row, col = col, end_col = col + #text, hl_group = chunk[2] })
    end
    if chunk.filetype ~= nil and #text > 0 then
      table.insert(self.syntax, { row = row, col = col, lines = { text }, filetype = chunk.filetype })
    end
    col = col + #text
  end
  return row
end

--- Append `sections` indented under an item at `indent`, wiring highlights, syntax, and targets.
--- @param sections otto.Section[]
--- @param indent string
--- @param opts? { line_hl?: string }
function Block:add_sections(sections, indent, opts)
  local body_indent = indent .. INDENT
  local col = #body_indent
  local line_hl = opts and opts.line_hl or nil
  for _, section in ipairs(sections) do
    local first = #self.lines
    for i, line in ipairs(section.lines) do
      table.insert(self.lines, line == '' and '' or body_indent .. line)
      if line_hl ~= nil then table.insert(self.highlights, { row = first + i - 1, hl_group = line_hl }) end
    end
    local count = #section.lines
    if line_hl == nil and section.filetype ~= nil and count > 0 then
      table.insert(self.syntax, { row = first, col = col, lines = section.lines, filetype = section.filetype })
    end
    if section.path and count > 0 then
      table.insert(self.targets, { row = first, count = count, path = section.path, lnum = section.lnum })
    end
    if section.locations and count > 0 then
      table.insert(self.targets, { row = first, count = count, parse = 'location', col = col })
    end
    for _, loc in ipairs(section.locations and tool.find_locations(section.lines) or {}) do
      local row = first + loc.index - 1
      local path_end = col + #loc.path
      table.insert(self.highlights, { row = row, col = col, end_col = path_end, hl_group = 'OttoPath' })
      table.insert(
        self.highlights,
        { row = row, col = path_end + 1, end_col = path_end + 1 + loc.width, hl_group = 'OttoLineNumber' }
      )
    end
    if (section.truncated or 0) > 0 then
      local row = #self.lines
      table.insert(self.lines, ('%s... %d more lines'):format(body_indent, section.truncated))
      table.insert(self.highlights, { row = row, col = col, hl_group = 'OttoToolDetail' })
    end
  end
end

--- Append a formatted diff indented under an item at `indent`, wiring diff highlights, syntax, and `<CR>` targets.
--- @param diff_lines otto.DiffLine[]
--- @param path? string
--- @param indent string
--- @return integer? first_changed
function Block:add_diff(diff_lines, path, indent)
  if #diff_lines == 0 then return nil end
  local body_indent = indent .. INDENT
  local col = #body_indent
  local formatted, first_changed = diff.format(diff_lines)
  local first = #self.lines
  for i, line in ipairs(formatted) do
    table.insert(self.lines, line == '' and '' or body_indent .. line)
    local sign = diff_lines[i] and diff_lines[i].sign
    local hl_group = sign == '+' and 'DiffAdd' or sign == '-' and 'DiffDelete' or nil
    if hl_group ~= nil then table.insert(self.highlights, { row = first + i - 1, hl_group = hl_group }) end
  end
  if #formatted > 0 then
    table.insert(self.syntax, {
      row = first,
      col = col,
      lines = formatted,
      filetype = path and vim.filetype.match({ filename = path }) or nil,
      diff = true,
    })
    if path then table.insert(self.targets, { row = first, count = #formatted, path = path, parse = 'diff' }) end
  end
  return first_changed
end

--- Append targets shifted by `row_offset` (0-based row within block).
--- @param targets? otto.BlockTarget[]
--- @param row_offset integer
function Block:add_targets(targets, row_offset)
  for _, t in ipairs(targets or {}) do
    local copy = vim.deepcopy(t)
    copy.row = row_offset + (copy.row or 0)
    table.insert(self.targets, copy)
  end
end

--- Record a tool call span covering `[row, row + count)`.
--- @param row integer
--- @param count integer
--- @param call? otto.BlockCall
function Block:add_call(row, count, call)
  if call ~= nil and count > 0 then table.insert(self.calls, { row = row, count = count, call = call }) end
end

--- Record a fold covering `[top, bottom]` when it spans at least 2 lines.
--- @param top integer
--- @param bottom integer
--- @param opts? { nested?: boolean, deferred?: boolean }
function Block:add_fold(top, bottom, opts)
  if bottom > top then
    table.insert(self.folds, {
      top = top,
      bottom = bottom,
      nested = opts ~= nil and opts.nested == true or false,
      deferred = opts ~= nil and opts.deferred or nil,
    })
  end
end

return M
