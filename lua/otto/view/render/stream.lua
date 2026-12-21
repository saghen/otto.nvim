--- Ephemeral live streaming tail for assistant markdown (with table pausing) and thinking previews.

local highlight = require('otto.view.render.highlight')
local tables = require('otto.view.render.tables')
local util = require('otto.util')

local stream_ns = vim.api.nvim_create_namespace('otto.stream')
local stream_table_ns = vim.api.nvim_create_namespace('otto.stream.tables')

local STREAM_DEBOUNCE_MS = 40
local THINKING_PREFIX = 'thought'
local THINKING_SEP = '  '
local DEFAULT_THINKING_WIDTH = 100

--- @class otto.LiveState
--- @field kind 'assistant' | 'thinking'
--- @field chunks? string[]
--- @field table_scanner? otto.TableScanner
--- @field highlighter? otto.IncrementalHighlighter
--- @field start_row? integer
--- @field line_count integer
--- @field leading_blank boolean
--- @field spaced boolean
--- @field timer? uv.uv_timer_t

--- @class otto.LiveTail
--- @field transcript otto.Transcript
--- @field state? otto.LiveState
local LiveTail = {}
LiveTail.__index = LiveTail

local M = {}

--- Clear streaming extmark namespaces on `bufnr`.
--- @param bufnr integer
function M.clear_namespaces(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, stream_ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, stream_table_ns, 0, -1)
end

--- Create a live-tail streaming controller bound to `transcript`.
--- @param transcript otto.Transcript
--- @return otto.LiveTail
function M.new(transcript) return setmetatable({ transcript = transcript }, LiveTail) end

--- Extract a compact single-line preview from streamed thinking `text`.
--- Prefers the latest standalone markdown/bold heading; otherwise uses the latest non-empty line.
--- @param text string
--- @param max_width integer
--- @return string
local function extract_thinking_preview(text, max_width)
  local raw = vim.split(text, '\n', { plain = true })
  local preview
  for i = #raw, 1, -1 do
    local trimmed = vim.trim(raw[i])
    if trimmed ~= '' then
      preview = preview or trimmed
      local heading = trimmed:match('^%*%*(.-)%*%*$') or trimmed:match('^#+%s+(.+)$')
      if heading and vim.trim(heading) ~= '' then
        preview = heading
        break
      end
    end
  end
  if not preview then return '' end
  preview = vim.trim(preview:gsub('^%*%*', ''):gsub('^#+%s+', ''):gsub('%s+', ' '))
  return preview ~= '' and util.truncate_width(preview, max_width) or ''
end

--- @param state otto.LiveState
local function stop_timer(state)
  if state.timer then
    if not state.timer:is_closing() then
      state.timer:stop()
      state.timer:close()
    end
    state.timer = nil
  end
end

--- Flush buffered live `assistant` markdown incrementally, pausing while a pipe table is incomplete.
--- @param state otto.LiveState
function LiveTail:_flush_assistant(state)
  local bufnr = self.transcript.bufnr
  local chunks = state.table_scanner:drain(util.win_text_width(bufnr) or math.huge)
  if #chunks == 0 then return end

  self.transcript:modify(function(row)
    for _, chunk in ipairs(chunks) do
      local parts = vim.split(chunk.text, '\n', { plain = true })
      local first_row, table_base
      if state.start_row == nil then
        local spaced = row > 0 and state.spaced
        state.leading_blank, state.start_row = spaced, row
        first_row = row + (spaced and 1 or 0)
        table_base = first_row
        local to_insert = spaced and vim.list_extend({ '' }, parts) or parts
        vim.api.nvim_buf_set_lines(bufnr, row, row, false, to_insert)
        state.line_count = #to_insert
      else
        first_row = state.start_row + (state.leading_blank and 1 or 0)
        local last_row, last_col = state.highlighter:end_pos()
        table_base = first_row + last_row
        vim.api.nvim_buf_set_text(bufnr, table_base, last_col, table_base, last_col, parts)
        state.line_count = state.line_count + (#parts - 1)
      end
      state.highlighter:append(first_row, parts)
      if chunk.highlights then self.transcript:apply_highlights(stream_table_ns, table_base, chunk.highlights) end
    end
  end)
  self.transcript.on_change()
end

--- Flush buffered live `delta` text into the mutable tail range above the separator.
function LiveTail:flush()
  local state = self.state
  local bufnr = self.transcript.bufnr
  if not state or not vim.api.nvim_buf_is_valid(bufnr) then return end
  stop_timer(state)
  if state.kind == 'assistant' then return self:_flush_assistant(state) end

  local text = table.concat(state.chunks)
  if text == '' then return end

  local max_preview = (util.win_text_width(bufnr) or DEFAULT_THINKING_WIDTH) - #THINKING_PREFIX - #THINKING_SEP
  local preview = max_preview > 0 and extract_thinking_preview(text, max_preview) or ''
  if preview == '' then return end
  local lines = { THINKING_PREFIX .. THINKING_SEP .. preview }

  self.transcript:modify(function(row)
    vim.api.nvim_buf_clear_namespace(bufnr, stream_ns, 0, -1)
    if state.start_row == nil then
      state.leading_blank = row > 0 and state.spaced
      state.start_row = row
    end
    local to_insert = state.leading_blank and vim.list_extend({ '' }, lines) or lines
    vim.api.nvim_buf_set_lines(bufnr, state.start_row, state.start_row + state.line_count, false, to_insert)
    state.line_count = #to_insert
    local first_row = state.start_row + (state.leading_blank and 1 or 0)
    vim.api.nvim_buf_set_extmark(bufnr, stream_ns, first_row, 0, {
      hl_group = 'OttoToolName',
      end_col = #THINKING_PREFIX,
    })
    vim.api.nvim_buf_set_extmark(bufnr, stream_ns, first_row, #THINKING_PREFIX, {
      hl_group = 'OttoThinkingPreview',
      end_col = #lines[1],
    })
  end)
  self.transcript.on_change()
end

--- Append an ephemeral `assistant` or `thinking` delta into the coalesced live tail.
--- @param kind 'assistant' | 'thinking'
--- @param text string
--- @param spaced? boolean
function LiveTail:push(kind, text, spaced)
  if text == '' then return end
  if self.state and self.state.kind ~= kind then self:clear() end
  if not self.state then
    self.state = { kind = kind, line_count = 0, leading_blank = false, spaced = spaced ~= false }
    if kind == 'assistant' then
      self.state.table_scanner = tables.new_scanner()
      self.state.highlighter = highlight.incremental(self.transcript.bufnr, stream_ns, 'markdown')
    else
      self.state.chunks = {}
    end
  end
  if kind == 'assistant' then
    self.state.table_scanner:push(text)
  else
    table.insert(self.state.chunks, text)
    if self.state.start_row == nil then
      self:flush()
      return
    end
  end
  if self.state.timer == nil then
    local timer = vim.uv.new_timer()
    if timer then
      self.state.timer = timer
      timer:start(STREAM_DEBOUNCE_MS, 0, vim.schedule_wrap(function() self:flush() end))
    else
      self:flush()
    end
  end
end

--- Remove the live streaming tail (optionally only when matching `kind`).
--- @param kind? 'assistant' | 'thinking'
function LiveTail:clear(kind)
  local state = self.state
  if not state or (kind ~= nil and state.kind ~= kind) then return end
  self.state = nil
  stop_timer(state)
  if state.highlighter then state.highlighter:close() end
  local bufnr = self.transcript.bufnr
  if vim.api.nvim_buf_is_valid(bufnr) then
    if state.start_row ~= nil and state.line_count > 0 then
      self.transcript:modify(function()
        M.clear_namespaces(bufnr)
        vim.api.nvim_buf_set_lines(bufnr, state.start_row, state.start_row + state.line_count, false, {})
      end)
      self.transcript.on_change()
    else
      M.clear_namespaces(bufnr)
    end
  end
end

return M
