--- Undo-isolated buffer applier for compiled transcript blocks, folds, `<CR>` targets, and live streaming tail.

local folds = require('otto.view.render.folds')
local highlight = require('otto.view.render.highlight')
local input = require('otto.view.input')
local stream = require('otto.view.render.stream')
local tool = require('otto.view.render.tool')

local block_ns = vim.api.nvim_create_namespace('otto')
local separator_ns = vim.api.nvim_create_namespace('otto.separators')
local meta_ns = vim.api.nvim_create_namespace('otto.separator.meta')
local status_ns = vim.api.nvim_create_namespace('otto.separator.status')
local prompt_ns = vim.api.nvim_create_namespace('otto.prompts')
local call_ns = vim.api.nvim_create_namespace('otto.calls')
local target_ns = vim.api.nvim_create_namespace('otto.targets')
local SEPARATOR = { { ('─'):rep(500), 'OttoSeparator' } }

--- @class otto.Target
--- @field path? string
--- @field lnum? integer
--- @field on_open? fun(view: otto.View)

--- @class otto.TranscriptPrompt
--- @field row integer 0-indexed
--- @field event_idx? integer 1-based index into `sess.events`
--- @field text string

--- @class otto.RenderedBlock
--- @field start_row integer 0-indexed
--- @field end_row integer 0-indexed exclusive
--- @field leading_blank boolean
--- @field folds otto.Fold[]
--- @field deferred_folds otto.Fold[]

--- @class otto.Transcript
--- @field bufnr integer
--- @field folds otto.Fold[]
--- @field deferred_folds otto.Fold[]
--- @field targets table<integer, otto.BlockTarget>
--- @field calls table<integer, otto.BlockCall>
--- @field prompt_indices table<integer, integer>
--- @field on_change fun()
--- @field private _last_block? otto.RenderedBlock
--- @field private _live otto.LiveTail
--- @field private _separator_meta? otto.Chunks
local Transcript = {}
Transcript.__index = Transcript

local M = {}

--- @param bufnr integer
--- @param row integer
--- @return boolean
local function is_separator(bufnr, row)
  return #vim.api.nvim_buf_get_extmarks(bufnr, separator_ns, { row, 0 }, { row, 0 }, {}) > 0
end

--- Run `fn(row, input_row)` outside undo history and maintain the separator above input.
--- @param fn fun(row: integer, input_row: integer)
function Transcript:modify(fn)
  local bufnr = self.bufnr
  local undolevels = vim.bo[bufnr].undolevels
  local modifiable = vim.bo[bufnr].modifiable
  vim.bo[bufnr].undolevels = -1
  vim.bo[bufnr].modifiable = true

  local input_row = input.row(bufnr)
  local end_row = input_row > 0 and is_separator(bufnr, input_row - 1) and input_row - 1 or input_row
  local ok, err = pcall(fn, end_row, input_row)

  input_row = input.row(bufnr)
  if input_row == 0 or not is_separator(bufnr, input_row - 1) then
    vim.api.nvim_buf_set_lines(bufnr, input_row, input_row, false, { '' })
    vim.api.nvim_buf_set_extmark(bufnr, separator_ns, input_row, 0, {
      virt_text = SEPARATOR,
      virt_text_pos = 'overlay',
      hl_mode = 'combine',
    })
    self:_draw_separator_meta()
    self:_draw_separator_status()
  end
  vim.bo[bufnr].undolevels = undolevels
  vim.bo[bufnr].modifiable = modifiable
  if not ok then error(err, 0) end
end

--- @return integer? 0-indexed separator row, if present
function Transcript:separator_row()
  local mark = vim.api.nvim_buf_get_extmarks(self.bufnr, separator_ns, -1, 0, { limit = 1 })[1]
  return mark and mark[2] or nil
end

--- @return boolean true when no transcript lines exist above the separator
function Transcript:is_empty() return (self:separator_row() or 0) == 0 end

--- Keep the prompt `:` mark anchored directly below the separator.
function Transcript:sync_input_mark()
  local bufnr = self.bufnr
  if not vim.bo[bufnr].modifiable then return end
  local sep_row = self:separator_row()
  local row = sep_row and sep_row + 1 or 0
  local missing = row + 1 - vim.api.nvim_buf_line_count(bufnr)
  if missing > 0 then
    pcall(vim.cmd.undojoin)
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, vim.split(('\n'):rep(missing - 1), '\n', { plain = true }))
  end
  if input.row(bufnr) ~= row then vim.api.nvim_buf_set_mark(bufnr, ':', row + 1, 0, {}) end
end

--- Apply `otto.BlockHighlight[]` into `namespace` starting at 0-based `base_row`.
--- @param namespace integer
--- @param base_row integer
--- @param highlights otto.BlockHighlight[]
function Transcript:apply_highlights(namespace, base_row, highlights)
  local bufnr = self.bufnr
  for _, hl in ipairs(highlights) do
    local opts
    if hl.conceal ~= nil then
      opts = { end_col = hl.end_col, conceal = hl.conceal }
    elseif hl.col == nil then
      opts = { line_hl_group = hl.hl_group }
    elseif hl.end_col then
      opts = { hl_group = hl.hl_group, end_col = hl.end_col }
    else
      opts = { hl_group = hl.hl_group, end_row = base_row + hl.row + 1, strict = false }
    end
    vim.api.nvim_buf_set_extmark(bufnr, namespace, base_row + hl.row, hl.col or 0, opts)
  end
end

--- @param list otto.Fold[]
--- @param to_drop otto.Fold[]
--- @return otto.Fold[]
local function drop_folds(list, to_drop)
  if #to_drop == 0 then return list end
  local drop = {}
  for _, f in ipairs(to_drop) do
    drop[f] = true
  end
  local kept = {}
  for _, f in ipairs(list) do
    if not drop[f] then table.insert(kept, f) end
  end
  return kept
end

--- Clear extmarks, metadata maps, lazy highlights, and folds owned by `prev`.
--- @param prev otto.RenderedBlock
function Transcript:_clear_block(prev)
  local bufnr = self.bufnr
  if prev.end_row > prev.start_row then
    local first, last = { prev.start_row, 0 }, { prev.end_row - 1, -1 }
    for _, pair in ipairs({ { call_ns, self.calls }, { target_ns, self.targets } }) do
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, pair[1], first, last, { overlap = true })) do
        pair[2][mark[1]] = nil
      end
    end
    for _, namespace in ipairs({ block_ns, call_ns, target_ns }) do
      vim.api.nvim_buf_clear_namespace(bufnr, namespace, prev.start_row, prev.end_row)
    end
    highlight.clear_range(bufnr, prev.start_row, prev.end_row)
  end
  self.folds = drop_folds(self.folds, prev.folds)
  self.deferred_folds = drop_folds(self.deferred_folds, prev.deferred_folds)
end

--- Apply extmarks, syntax highlighting, calls, targets, and folds for compiled `blk` at 0-based `row`.
--- @param blk otto.Block
--- @param row integer
--- @return otto.Fold[] added_folds
--- @return otto.Fold[] added_deferred
function Transcript:_apply_decorations(blk, row)
  local bufnr = self.bufnr
  if blk.kind == 'user' then
    local opts = { line_hl_group = 'OttoPrompt', end_row = row + #blk.lines - 1 }
    local mark_id = vim.api.nvim_buf_set_extmark(bufnr, prompt_ns, row, 0, opts)
    if blk.event_idx ~= nil then self.prompt_indices[mark_id] = blk.event_idx end
  end

  for _, span in ipairs(blk.syntax) do
    if span.diff then
      highlight.diff(bufnr, row + span.row, span.col, span.lines, span.filetype)
    elseif span.filetype ~= nil then
      highlight.lines(bufnr, row + span.row, span.col, span.lines, span.filetype)
    end
  end

  self:apply_highlights(block_ns, row, blk.highlights)

  for _, span in ipairs(blk.calls) do
    local id = vim.api.nvim_buf_set_extmark(bufnr, call_ns, row + span.row, 0, {
      end_row = row + span.row + span.count - 1,
    })
    self.calls[id] = span.call
  end

  for _, target in ipairs(blk.targets) do
    local id = vim.api.nvim_buf_set_extmark(bufnr, target_ns, row + target.row, 0, {})
    self.targets[id] = target
  end

  local added_folds, added_deferred = {}, {}
  -- Create inner nested folds before outer folds so manual folds nest cleanly
  for _, nested in ipairs({ true, false }) do
    for _, f in ipairs(blk.folds) do
      if f.nested == nested then
        if f.deferred then
          local deferred = { top = row + 1 + f.top, bottom = row + 1 + f.bottom, nested = false }
          table.insert(self.deferred_folds, deferred)
          table.insert(added_deferred, deferred)
        else
          local created = folds.add(bufnr, self.folds, row + 1 + f.top, row + 1 + f.bottom, f.nested)
          table.insert(added_folds, created)
        end
      end
    end
  end
  return added_folds, added_deferred
end

--- Write a compiled `otto.Block` to the buffer, optionally replacing the previous tail block in place.
--- @param blk otto.Block
--- @param replace? boolean
function Transcript:write_block(blk, replace)
  if blk.kind == 'user' then self:collapse_deferred_folds() end
  local bufnr = self.bufnr
  local prev = replace and self._last_block or nil
  if prev ~= nil then self:_clear_block(prev) end

  local start_row, leading_blank, total_lines
  self:modify(function(end_row)
    if prev ~= nil then
      -- Delete old lines first so Neovim cleans up old manual folds in-range without touching earlier folds.
      vim.api.nvim_buf_set_lines(bufnr, prev.start_row, prev.end_row, false, {})
      start_row = prev.start_row
      leading_blank = prev.leading_blank
    else
      start_row = end_row
      leading_blank = end_row > 0 and blk.spaced == true
    end
    local to_insert = leading_blank and vim.list_extend({ '' }, blk.lines) or blk.lines
    total_lines = #to_insert
    vim.api.nvim_buf_set_lines(bufnr, start_row, start_row, false, to_insert)
  end)

  local added_folds, added_deferred = self:_apply_decorations(blk, start_row + (leading_blank and 1 or 0))
  self._last_block = {
    start_row = start_row,
    end_row = start_row + total_lines,
    leading_blank = leading_blank,
    folds = added_folds,
    deferred_folds = added_deferred,
  }
end

--- Collapse deferred outer group folds when a new user turn starts.
function Transcript:collapse_deferred_folds()
  for _, fold in ipairs(self.deferred_folds) do
    folds.add(self.bufnr, self.folds, fold.top, fold.bottom, false)
  end
  self.deferred_folds = {}
  self._last_block = nil
end

--- Apply a layout operation (clearing any live streaming tail first).
--- @param op otto.Op
function Transcript:apply(op)
  self:stream_clear()
  if op.type == 'block' and op.block then
    self:write_block(op.block, op.replace)
  elseif op.type == 'turn_end' then
    self._last_block = nil
  end
  self.on_change()
end

--- Append an ephemeral `assistant` or `thinking` delta into the live streaming tail.
--- @param kind 'assistant' | 'thinking'
--- @param text string
--- @param spaced? boolean
function Transcript:stream_delta(kind, text, spaced) self._live:push(kind, text, spaced) end

--- Flush buffered live streaming output immediately.
function Transcript:stream_flush() self._live:flush() end

--- Remove the live streaming tail (optionally only when matching `kind`).
--- @param kind? 'assistant' | 'thinking'
function Transcript:stream_clear(kind) self._live:clear(kind) end

--- Re-apply manual folds in the current window.
function Transcript:reapply_folds() folds.apply(self.folds) end

--- Resolve the `<CR>` jump/action target at 0-based `row`.
--- @param row integer
--- @return otto.Target?
function Transcript:target_at(row)
  local marks = vim.api.nvim_buf_get_extmarks(self.bufnr, target_ns, { row, -1 }, { 0, 0 }, { limit = 1 })
  local target = marks[1] and self.targets[marks[1][1]]
  if target == nil or row >= marks[1][2] + (target.count or 1) then return nil end
  if target.on_open ~= nil then return { on_open = target.on_open } end
  local line = vim.api.nvim_buf_get_lines(self.bufnr, row, row + 1, false)[1] or ''
  if target.parse == 'diff' then
    local lines = vim.api.nvim_buf_get_lines(self.bufnr, row, marks[1][2] + target.count, false)
    local sign, lnum = line:match('^%s*([+-]?)%s*(%d+) ')
    for _, next_line in ipairs(sign == '-' and lines or {}) do
      local next_sign, next_lnum = next_line:match('^%s*([+-]?)%s*(%d+) ')
      if next_lnum == nil then break end
      if next_sign ~= '-' then
        lnum = next_lnum
        break
      end
    end
    return lnum and { path = target.path, lnum = tonumber(lnum) } or nil
  end
  if target.parse == 'location' then
    local path, lnum = tool.parse_location(line:sub((target.col or 0) + 1))
    return path and { path = path, lnum = tonumber(lnum) } or nil
  end
  if target.path == nil then return nil end
  return { path = target.path, lnum = target.lnum and target.lnum + row - marks[1][2] or nil }
end

--- @param row integer 0-indexed
--- @return boolean
function Transcript:is_prompt(row)
  return #vim.api.nvim_buf_get_extmarks(self.bufnr, prompt_ns, { row, 0 }, { row, 0 }, { overlap = true, limit = 1 })
    > 0
end

--- @return otto.TranscriptPrompt[] oldest first
function Transcript:prompts()
  local marks = vim.api.nvim_buf_get_extmarks(self.bufnr, prompt_ns, 0, -1, { details = true })
  return vim.tbl_map(function(mark)
    local lines = vim.api.nvim_buf_get_lines(self.bufnr, mark[2], mark[4].end_row + 1, false)
    return { row = mark[2], event_idx = self.prompt_indices[mark[1]], text = table.concat(lines, '\n') }
  end, marks)
end

--- @param row integer 0-indexed
--- @return otto.BlockCall?
function Transcript:call_at(row)
  local mark =
    vim.api.nvim_buf_get_extmarks(self.bufnr, call_ns, { row, 0 }, { row, 0 }, { overlap = true, limit = 1 })[1]
  return mark and self.calls[mark[1]] or nil
end

--- @param row integer 0-indexed
--- @param backward boolean
--- @return integer?
function Transcript:find_prompt(row, backward)
  local start = backward and { math.max(row - 1, 0), 0 } or { row + 1, 0 }
  local marks = vim.api.nvim_buf_get_extmarks(self.bufnr, prompt_ns, start, backward and 0 or -1, { limit = 1 })
  return marks[1] and marks[1][2] or nil
end

--- Remove the submitted prompt lines left by `buftype = 'prompt'`.
--- @param text string
function Transcript:clear_submitted(text)
  local count = #vim.split(text, '\n', { plain = true })
  self:modify(function(_, input_row)
    local from = math.max(input_row - count, 0)
    if from < input_row then vim.api.nvim_buf_set_lines(self.bufnr, from, input_row, false, {}) end
  end)
  self.on_change()
end

function Transcript:_draw_separator_meta()
  local bufnr = self.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, meta_ns, 0, -1)
  local chunks = self._separator_meta
  if not chunks or #chunks == 0 then return end

  local sep_mark = vim.api.nvim_buf_get_extmarks(bufnr, separator_ns, -1, 0, { limit = 1 })[1]
  local virt_text = {} --- @type otto.Chunks
  if sep_mark then
    table.insert(virt_text, { ' ', 'OttoSeparator' })
    vim.list_extend(virt_text, chunks)
    table.insert(virt_text, { ' ─', 'OttoSeparator' })
  else
    vim.list_extend(virt_text, chunks)
  end
  vim.api.nvim_buf_set_extmark(bufnr, meta_ns, sep_mark and sep_mark[2] or 0, 0, {
    virt_text = virt_text,
    virt_text_pos = 'right_align',
    hl_mode = 'replace',
    priority = 5000,
  })
end

--- Render right-aligned metadata chunks on the input separator (or input row 0 when empty).
--- @param chunks otto.Chunks
function Transcript:set_separator_meta(chunks)
  self._separator_meta = chunks
  self:_draw_separator_meta()
end

function Transcript:_draw_separator_status()
  local bufnr = self.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, status_ns, 0, -1)
  local chunks = self._separator_status
  if not chunks or #chunks == 0 then return end

  local sep_mark = vim.api.nvim_buf_get_extmarks(bufnr, separator_ns, -1, 0, { limit = 1 })[1]
  local virt_text = {} --- @type otto.Chunks
  if sep_mark then
    table.insert(virt_text, { '─ ', 'OttoSeparator' })
    vim.list_extend(virt_text, chunks)
    table.insert(virt_text, { ' ', 'OttoSeparator' })
  else
    vim.list_extend(virt_text, chunks)
  end
  vim.api.nvim_buf_set_extmark(bufnr, status_ns, sep_mark and sep_mark[2] or 0, 0, {
    virt_text = virt_text,
    virt_text_pos = 'overlay',
    hl_mode = 'replace',
    priority = 5001,
  })
end

--- Render left-aligned status chunks on the input separator.
--- @param chunks? otto.Chunks
function Transcript:set_separator_status(chunks)
  self._separator_status = chunks
  self:_draw_separator_status()
end

--- Clean up streaming timer and pending lazy highlight callbacks.
function Transcript:close()
  self:stream_clear()
  highlight.clear(self.bufnr)
  if vim.api.nvim_buf_is_valid(self.bufnr) then
    vim.api.nvim_buf_clear_namespace(self.bufnr, meta_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(self.bufnr, status_ns, 0, -1)
  end
end

--- Initialize a clean transcript for `bufnr`.
--- @param bufnr integer
--- @param on_change fun()
--- @return otto.Transcript
function M.new(bufnr, on_change)
  local transcript = setmetatable({
    bufnr = bufnr,
    folds = {},
    deferred_folds = {},
    targets = {},
    calls = {},
    prompt_indices = {},
    on_change = on_change,
  }, Transcript)
  transcript._live = stream.new(transcript)
  highlight.clear(bufnr)
  stream.clear_namespaces(bufnr)
  for _, namespace in ipairs({ block_ns, separator_ns, meta_ns, status_ns, prompt_ns, target_ns, call_ns }) do
    vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
  end
  transcript:modify(function(_, input_row) vim.api.nvim_buf_set_lines(bufnr, 0, input_row, false, {}) end)
  return transcript
end

return M
