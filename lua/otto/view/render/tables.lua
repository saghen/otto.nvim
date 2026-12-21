--- Pure markdown pipe-table reflowing with conceal-compensated alignment, cell coloring, and streaming scanner.

local highlight = require('otto.view.render.highlight')

local M = {}

local RULE_CHAR = '─'
local RULE_CHAR_BYTES = #RULE_CHAR

local CELL_HIGHLIGHT_WORDS = {}
for hl_group, words in pairs({
  OttoTablePositive = 'yes true ok pass passed done ✓ ✔ ✅',
  OttoTableNegative = 'no false fail failed ✗ ✘ ❌',
  OttoTableEmpty = '- – — ? n/a na none null nil tbd unknown',
}) do
  for word in words:gmatch('%S+') do
    CELL_HIGHLIGHT_WORDS[word] = hl_group
  end
end

--- Parse a markdown pipe-table row into trimmed cell strings, or `nil` if not a pipe row.
--- @param line string
--- @return string[]?
local function parse_row(line)
  local inner = line:gsub('\\|', '\0'):match('^%s*|(.-)|?%s*$')
  if inner == nil then return nil end
  return vim.tbl_map(
    function(cell) return (vim.trim(cell):gsub('%z', '|')) end,
    vim.split(inner, '|', { plain = true })
  )
end

--- Return parsed delimiter cells when `line` is a valid separator row matching `header`.
--- @param header string[]
--- @param line string
--- @return string[]?
local function parse_delimiter(header, line)
  local delimiter = parse_row(line)
  if
    delimiter
    and #delimiter == #header
    and vim.iter(delimiter):all(function(cell) return cell:match('^:?%-+:?$') ~= nil end)
  then
    return delimiter
  end
  return nil
end

--- @param cell string
--- @return string?
local function cell_hl_group(cell)
  if CELL_HIGHLIGHT_WORDS[cell:lower()] then return CELL_HIGHLIGHT_WORDS[cell:lower()] end
  if not cell:match('%d') then return nil end
  for word in cell:gmatch('%S+') do
    if word ~= 'to' and not word:match('^[~<>]?[-+]?%$?%d[%d.,]*%a*%%?$') then return nil end
  end
  local sign = cell:match('^[~<>]?([-+])%S+$')
  return sign == '+' and 'OttoTablePositive' or sign == '-' and 'OttoTableNegative' or 'OttoTableNumber'
end

--- @param rows string[][]
--- @param delimiters string[]
local function align_signs(rows, delimiters)
  for column, dashes in ipairs(delimiters) do
    local body = vim.list_slice(rows, 2)
    local signed = vim.iter(body):any(function(row) return (row[column] or ''):match('^[-+]%d') ~= nil end)
    for _, row in ipairs(signed and not dashes:match('^%-+:$') and body or {}) do
      if row[column] and not row[column]:match('^[-+~]%S') then row[column] = ' ' .. row[column] end
    end
  end
end

--- @param cell string
--- @param width integer
--- @return string[]
local function wrap_cell(cell, width)
  if highlight.visible_width(cell) <= width then return { cell } end
  local lines = {}
  for word in cell:gmatch('%S+') do
    local line = lines[#lines]
    if line ~= nil and highlight.visible_width(line .. ' ' .. word) <= width then
      lines[#lines] = line .. ' ' .. word
    else
      table.insert(lines, word)
    end
  end
  return lines
end

--- Format one table with compensating concealed padding so columns and the header rule
--- align identically at both `conceallevel = 0` and `conceallevel = 2`.
--- @param rows string[][]
--- @param delimiters string[]
--- @param max_width integer
--- @param out_lines string[]
--- @param highlights otto.BlockHighlight[]
local function format_table(rows, delimiters, max_width, out_lines, highlights)
  local col_count = #delimiters
  local budgets, min_widths = {}, {}
  local total = 2 * (col_count - 1)
  for column = 1, col_count do
    budgets[column], min_widths[column] = 0, 0
    for _, row in ipairs(rows) do
      row[column] = row[column] or ''
      budgets[column] = math.max(budgets[column], highlight.visible_width(row[column]))
      for word in row[column]:gmatch('%S+') do
        min_widths[column] = math.max(min_widths[column], highlight.visible_width(word))
      end
    end
    total = total + budgets[column]
  end
  while total > max_width do
    local widest
    for column, width in ipairs(budgets) do
      if width > min_widths[column] and width > (budgets[widest] or 0) then widest = column end
    end
    if widest == nil then break end
    budgets[widest] = budgets[widest] - 1
    total = total - 1
  end
  if total > max_width and col_count > 2 then
    for r = 2, #rows do
      if r > 2 then table.insert(out_lines, '') end
      local record = vim.tbl_map(
        function(column) return { rows[1][column], vim.trim(rows[r][column]) } end,
        vim.fn.range(1, col_count)
      )
      format_table(record, { '-', '-' }, max_width, out_lines, highlights)
    end
    return
  end

  -- Wrap all cells to their budgeted visible width and measure exact raw/visible widths per wrapped line.
  local grid = {} --- @type { text: string, raw_w: integer, delta: integer }[][][]
  local vis_widths, raw_widths, max_deltas = {}, {}, {}
  for column = 1, col_count do
    vis_widths[column], raw_widths[column], max_deltas[column] = 0, 0, 0
  end
  for r, row in ipairs(rows) do
    grid[r] = {}
    for column = 1, col_count do
      local wrapped = wrap_cell(row[column], budgets[column])
      grid[r][column] = {}
      for l, text in ipairs(wrapped) do
        local raw_w = vim.api.nvim_strwidth(text)
        local vis_w = highlight.visible_width(text)
        local delta = math.max(raw_w - vis_w, 0)
        grid[r][column][l] = { text = text, raw_w = raw_w, delta = delta }
        vis_widths[column] = math.max(vis_widths[column], vis_w)
        raw_widths[column] = math.max(raw_widths[column], raw_w)
        max_deltas[column] = math.max(max_deltas[column], delta)
      end
    end
  end

  -- Target widths: `vis_widths[c]` at `conceallevel = 2`, `raw_targets[c]` at `conceallevel = 0`.
  -- Concealing `(raw_targets[c] - vis_widths[c]) - delta` padding spaces keeps both modes aligned.
  -- A left-aligned final column needs no trailing padding, so its rule only spans `raw_widths[c]`.
  local raw_targets = {} --- @type integer[]
  for column = 1, col_count do
    local right = delimiters[column]:match('^%-+:$') ~= nil
    if column == col_count and not right then
      raw_targets[column] = raw_widths[column]
    else
      raw_targets[column] = math.max(raw_widths[column], vis_widths[column] + max_deltas[column])
    end
  end

  for r = 1, #rows do
    local height = 1
    for column = 1, col_count do
      height = math.max(height, #grid[r][column])
    end
    for l = 1, height do
      local last_non_empty = 0
      for column = col_count, 1, -1 do
        local entry = grid[r][column][l]
        if entry and entry.text ~= '' then
          last_non_empty = column
          break
        end
      end

      local out_row = #out_lines
      local line = ''
      for column = 1, last_non_empty do
        local entry = grid[r][column][l]
        local cell = entry and entry.text or ''
        local raw_w = entry and entry.raw_w or 0
        local delta = entry and entry.delta or 0
        local pad_len = raw_targets[column] - raw_w
        local conceal_len = (raw_targets[column] - vis_widths[column]) - delta
        local right = delimiters[column]:match('^%-+:$') ~= nil

        if right then
          if conceal_len > 0 then
            table.insert(highlights, { row = out_row, col = #line, end_col = #line + conceal_len, conceal = '' })
          end
          line = line .. (' '):rep(pad_len)
        end

        local cell_start = #line
        local trimmed = vim.trim(cell)
        local hl_group = r > 1 and #grid[r][column] == 1 and cell_hl_group(trimmed)
        if hl_group then
          local col = cell_start + #cell - #trimmed
          table.insert(highlights, { row = out_row, col = col, end_col = col + #trimmed, hl_group = hl_group })
        end
        line = line .. cell

        if column < last_non_empty then
          if not right then
            if conceal_len > 0 then
              table.insert(highlights, { row = out_row, col = #line, end_col = #line + conceal_len, conceal = '' })
            end
            line = line .. (' '):rep(pad_len)
          end
          line = line .. '  '
        end
      end

      if r == 1 then table.insert(highlights, { row = out_row, col = 0, hl_group = 'OttoTableHeader' }) end
      table.insert(out_lines, line)
    end

    if r == 1 then
      local rule_row = #out_lines
      local rule = ''
      for column = 1, col_count do
        rule = rule .. RULE_CHAR:rep(raw_targets[column])
        local extra = raw_targets[column] - vis_widths[column]
        if extra > 0 then
          local extra_bytes = extra * RULE_CHAR_BYTES
          table.insert(highlights, { row = rule_row, col = #rule - extra_bytes, end_col = #rule, conceal = '' })
        end
        if column < col_count then rule = rule .. '  ' end
      end
      table.insert(highlights, { row = rule_row, col = 0, hl_group = 'OttoTableRule' })
      table.insert(out_lines, rule)
    end
  end
end

--- Reflow pipe tables outside fenced code blocks in `lines`, returning rendered lines and highlights/conceal marks.
--- @param lines string[]
--- @param max_width integer
--- @return string[], otto.BlockHighlight[]
function M.render(lines, max_width)
  local out, highlights = {}, {}
  local fenced, i = false, 1
  while i <= #lines do
    if lines[i]:match('^%s*```') then fenced = not fenced end
    local header = not fenced and parse_row(lines[i])
    local delimiters = header and parse_delimiter(header, lines[i + 1] or '')
    if delimiters then
      local rows = { header }
      i = i + 2
      while i <= #lines and parse_row(lines[i]) do
        table.insert(rows, parse_row(lines[i]))
        i = i + 1
      end
      align_signs(rows, delimiters)
      format_table(rows, delimiters, max_width, out, highlights)
    else
      table.insert(out, lines[i])
      i = i + 1
    end
  end
  return out, highlights
end

--- @class otto.ScanChunk
--- @field text string
--- @field highlights? otto.BlockHighlight[]

--- @class otto.TableScanner
--- @field pending string
--- @field fenced boolean
--- @field in_line boolean
--- @field line_prefix string
local TableScanner = {}
TableScanner.__index = TableScanner

--- Create a stateful scanner that incrementally emits prose/code while pausing incomplete pipe tables.
--- @return otto.TableScanner
function M.new_scanner()
  return setmetatable({ pending = '', fenced = false, in_line = false, line_prefix = '' }, TableScanner)
end

--- Buffer `chunk` for the next `drain()`.
--- @param chunk string
function TableScanner:push(chunk) self.pending = self.pending .. chunk end

--- Try parsing a complete pipe table starting at `lines[i]`.
--- Returns `'pause'` if more input is needed, `'none'` if `lines[i]` is not a table,
--- or `next_i, chunk` when a complete table was rendered.
--- @param lines string[]
--- @param i integer
--- @param max_width integer
--- @return 'pause' | 'none' | integer
--- @return otto.ScanChunk?
local function scan_table(lines, i, max_width)
  if i == #lines then return 'pause' end
  local header = parse_row(lines[i])
  if not header then return 'none' end
  if i + 1 == #lines then return lines[i + 1]:match('^[%s|%-%:]*$') and 'pause' or 'none' end
  if not parse_delimiter(header, lines[i + 1]) then return 'none' end

  local j = i + 2
  while j < #lines and parse_row(lines[j]) ~= nil do
    j = j + 1
  end
  if j == #lines and (lines[j]:match('^%s*$') or lines[j]:match('^%s*|')) then return 'pause' end

  local t_lines, t_hls = M.render(vim.list_slice(lines, i, j - 1), max_width)
  return j, { text = table.concat(t_lines, '\n') .. '\n', highlights = t_hls }
end

--- Drain ready prose chunks and completed reflowed tables up to `max_width`.
--- @param max_width integer
--- @return otto.ScanChunk[]
function TableScanner:drain(max_width)
  local pending = self.pending
  if pending == '' then return {} end

  local out = {} --- @type otto.ScanChunk[]
  local function emit_text(text)
    if text == '' then return end
    local prev = out[#out]
    if prev and not prev.highlights then
      prev.text = prev.text .. text
    else
      table.insert(out, { text = text })
    end
  end

  if self.in_line then
    local nl = pending:find('\n', 1, true)
    if not nl then
      emit_text(pending)
      self.line_prefix = self.line_prefix .. pending
      self.pending = ''
      return out
    end
    emit_text(pending:sub(1, nl))
    if (self.line_prefix .. pending:sub(1, nl - 1)):match('^%s*```') then self.fenced = not self.fenced end
    self.in_line, self.line_prefix = false, ''
    pending = pending:sub(nl + 1)
  end

  if pending == '' then
    self.pending = ''
    return out
  end

  local lines = vim.split(pending, '\n', { plain = true })
  local paused_from
  local i = 1
  while i <= #lines do
    local line = lines[i]
    local complete = i < #lines
    if not self.fenced and line:match('^%s*|') then
      local status, chunk = scan_table(lines, i, max_width)
      if status == 'pause' then
        paused_from = i
        break
      elseif type(status) == 'number' then
        table.insert(out, chunk)
        i = status
      else
        emit_text(line .. '\n')
        i = i + 1
      end
    elseif not self.fenced and not complete and line:match('^%s+$') then
      paused_from = i
      break
    else
      if complete then
        emit_text(line .. '\n')
        if line:match('^%s*```') then self.fenced = not self.fenced end
      elseif line ~= '' then
        emit_text(line)
        self.in_line, self.line_prefix = true, line
      end
      i = i + 1
    end
  end

  self.pending = paused_from and table.concat(lines, '\n', paused_from) or ''
  return out
end

return M
