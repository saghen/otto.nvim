--- Lazy on-draw per-block and incremental streaming treesitter highlighting for transcript buffers.

local input = require('otto.view.input')

local M = {}

local syntax_ns = vim.api.nvim_create_namespace('otto.highlights')
local input_ns = vim.api.nvim_create_namespace('otto.input.highlights')
local pending_ns = vim.api.nvim_create_namespace('otto.highlights.pending')

--- Pending lazy highlight callbacks by `bufnr` -> `extmark_id`.
local pending = {} --- @type table<integer, table<integer, fun(row: integer)>>

local SKIPPED_CAPTURES = { spell = true, nospell = true }

--- @class otto.Place
--- @field row integer 0-indexed
--- @field col integer
--- @field hidden? boolean

--- Build `count` contiguous 0-based buffer coordinates starting at `(row, col)`.
--- @param row integer
--- @param col integer
--- @param count integer
--- @return otto.Place[]
local function sequential_places(row, col, count)
  local places = {} --- @type otto.Place[]
  for i = 0, count - 1 do
    table.insert(places, { row = row + i, col = col })
  end
  return places
end

--- Iterate highlight captures on `tree` (optionally bounded to `[r_start, r_end)`).
--- @param tree TSTree
--- @param language string
--- @param source integer | string
--- @param fn fun(range: Range6, hl_group: string, priority: integer, conceal?: string | boolean, conceal_lines?: string)
--- @param r_start? integer
--- @param r_end? integer
local function emit_tree_captures(tree, language, source, fn, r_start, r_end)
  local query = vim.treesitter.query.get(language, 'highlights')
  if query == nil then return end
  for id, node, metadata in query:iter_captures(tree:root(), source, r_start, r_end) do
    local name = query.captures[id]
    local approximate = name == 'markup.strikethrough'
      and not vim.startswith(vim.treesitter.get_node_text(node, source), '~~')
    if not SKIPPED_CAPTURES[name] and not vim.startswith(name, '_') and not approximate then
      local m = metadata[id]
      local range = vim.treesitter.get_range(node, source, m)
      local priority = tonumber(metadata.priority or m and m.priority)
      local conceal = m and m.conceal
      if conceal == nil then conceal = metadata.conceal end
      if name == 'noconceal' then conceal = false end
      local conceal_lines = m and m.conceal_lines
      if conceal_lines == nil then conceal_lines = metadata.conceal_lines end
      fn(range, '@' .. name .. '.' .. language, vim.hl.priorities.treesitter + (priority or 0), conceal, conceal_lines)
    end
  end
end

--- Parse `text` as `lang` and invoke `fn` for every highlight capture across all injected trees.
--- @param text string
--- @param lang string
--- @param fn fun(range: Range6, hl_group: string, priority: integer, conceal?: string | boolean, conceal_lines?: string)
local function iter_string_captures(text, lang, fn)
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
  if not ok then return end
  parser:parse(true)
  parser:for_each_tree(function(tree, ltree) emit_tree_captures(tree, ltree:lang(), text, fn) end)
end

--- Emit highlight and conceal extmarks for one treesitter capture across `[ctx.lo, ctx.hi]`.
--- @param bufnr integer
--- @param namespace integer
--- @param range Range6
--- @param hl_group string
--- @param priority integer
--- @param conceal? string | boolean
--- @param conceal_lines? string
--- @param ctx { lo: integer, hi: integer, concealed_lines: table<integer, boolean>, allow_conceal: boolean, invalidate: boolean, undo_restore: boolean, line_at: fun(line: integer): integer?, integer?, string? }
local function apply_capture(bufnr, namespace, range, hl_group, priority, conceal, conceal_lines, ctx)
  local opts = {
    hl_group = hl_group,
    priority = priority,
    invalidate = ctx.invalidate,
    undo_restore = ctx.undo_restore,
  }
  if ctx.allow_conceal and conceal ~= nil then opts.conceal = conceal end

  for line = math.max(range[1], ctx.lo), math.min(range[4], ctx.hi) do
    local row, col, text = ctx.line_at(line)
    if row ~= nil and col ~= nil and text ~= nil then
      local first = line == range[1] and range[2] or 0
      local last = line == range[4] and math.min(range[5], #text) or #text
      if last > first then
        opts.end_col = col + last
        vim.api.nvim_buf_set_extmark(bufnr, namespace, row, col + first, opts)
      end
    end
  end

  if ctx.allow_conceal and conceal_lines ~= nil then
    local cl_end = range[5] == 0 and math.max(range[1], range[4] - 1) or range[4]
    for line = math.max(range[1], ctx.lo), math.min(cl_end, ctx.hi) do
      local row = ctx.line_at(line)
      if row ~= nil and not ctx.concealed_lines[row] then
        ctx.concealed_lines[row] = true
        vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 0, {
          end_row = row,
          conceal_lines = conceal_lines,
          invalidate = ctx.invalidate,
          undo_restore = ctx.undo_restore,
        })
      end
    end
  end
end

--- @param bufnr integer
--- @param namespace integer
--- @param places otto.Place[]
--- @param lines string[]
--- @param lang string
--- @param transient? boolean
local function highlight_places(bufnr, namespace, places, lines, lang, transient)
  local ctx = {
    lo = 0,
    hi = #lines - 1,
    concealed_lines = {},
    allow_conceal = not transient,
    invalidate = transient == true,
    undo_restore = not transient,
    line_at = function(line)
      local place = places[line + 1]
      if place == nil or place.hidden then return nil end
      return place.row, place.col, lines[line + 1] or ''
    end,
  }
  iter_string_captures(
    table.concat(lines, '\n'),
    lang,
    function(range, hl_group, priority, conceal, conceal_lines)
      apply_capture(bufnr, namespace, range, hl_group, priority, conceal, conceal_lines, ctx)
    end
  )
end

--- Display width of a single markdown-inline line after treesitter `conceal` captures (`conceallevel = 2`).
--- @param text string
--- @return integer
function M.visible_width(text)
  if text == '' or not text:find('[*_`~%[\\<]') then return vim.api.nvim_strwidth(text) end
  local spans = {} --- @type { first: integer, last: integer, conceal: string | boolean, priority: integer, i: integer }[]
  iter_string_captures(text, 'markdown_inline', function(range, _, priority, conceal)
    if conceal ~= nil then
      local first = range[1] == 0 and range[2] or 0
      local last = range[4] == 0 and math.min(range[5], #text) or #text
      if last > first then
        table.insert(spans, { first = first, last = last, conceal = conceal, priority = priority, i = #spans })
      end
    end
  end)
  if #spans == 0 then return vim.api.nvim_strwidth(text) end
  table.sort(spans, function(a, b) return a.priority < b.priority or a.priority == b.priority and a.i < b.i end)

  local owner = {} --- @type table<integer, integer?>
  for idx, span in ipairs(spans) do
    local val = span.conceal == false and nil or idx
    for byte = span.first + 1, span.last do
      owner[byte] = val
    end
  end

  local width, byte = 0, 1
  while byte <= #text do
    local id = owner[byte]
    local start = byte
    while byte <= #text and owner[byte] == id do
      byte = byte + 1
    end
    if id == nil then
      width = width + vim.api.nvim_strwidth(text:sub(start, byte - 1))
    else
      width = width + vim.api.nvim_strwidth(spans[id].conceal --[[@as string]])
    end
  end
  return width
end

--- Highlight a single line as `filetype` into `otto.Chunks` for virtual text.
--- @param text string
--- @param filetype string
--- @return otto.Chunks
function M.chunks(text, filetype)
  local lang = vim.treesitter.language.get_lang(filetype)
  local found = {}
  if lang ~= nil then
    iter_string_captures(text, lang, function(range, hl_group, priority)
      local last = range[4] == 0 and range[5] or #text
      table.insert(found, { first = range[2], last = last, hl_group = hl_group, priority = priority, i = #found })
    end)
  end
  table.sort(found, function(a, b) return a.priority < b.priority or a.priority == b.priority and a.i < b.i end)
  local groups = {}
  for byte = 1, #text do
    groups[byte] = {}
  end
  for _, capture in ipairs(found) do
    for byte = capture.first + 1, math.min(capture.last, #text) do
      table.insert(groups[byte], capture.hl_group)
    end
  end
  local chunks = {}
  local start = 1
  local function same(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
      if a[i] ~= b[i] then return false end
    end
    return true
  end
  for byte = 1, #text do
    if byte == #text or not same(groups[byte], groups[byte + 1]) then
      table.insert(chunks, { text:sub(start, byte), #groups[byte] > 0 and groups[byte] or nil })
      start = byte + 1
    end
  end
  return chunks
end

local provider_registered = false
local function ensure_decoration_provider()
  if provider_registered then return end
  provider_registered = true
  vim.api.nvim_set_decoration_provider(pending_ns, {
    on_win = function(_, _, bufnr, top, bottom)
      if pending[bufnr] == nil then return false end
      return #vim.api.nvim_buf_get_extmarks(
        bufnr,
        pending_ns,
        { top, 0 },
        { bottom, -1 },
        { overlap = true, limit = 1 }
      ) > 0
    end,
    on_line = function(_, _, bufnr, row)
      if pending[bufnr] == nil then return end
      for _, mark in
        ipairs(vim.api.nvim_buf_get_extmarks(bufnr, pending_ns, { row, 0 }, { row, -1 }, {
          overlap = true,
          details = true,
        }))
      do
        if mark[2] == row or mark[4].end_row > row then
          local fn = pending[bufnr][mark[1]]
          pending[bufnr][mark[1]] = nil
          vim.api.nvim_buf_del_extmark(bufnr, pending_ns, mark[1])
          if fn then fn(mark[2]) end
        end
      end
    end,
  })
end

--- Schedule `fn(first_row)` to run the first time any row in `[row, row + count)` is drawn.
--- @param bufnr integer
--- @param row integer 0-indexed
--- @param count integer
--- @param fn fun(row: integer)
local function schedule_on_draw(bufnr, row, count, fn)
  if count == 0 then return end
  local id = vim.api.nvim_buf_set_extmark(bufnr, pending_ns, row, 0, {
    end_row = row + count,
    end_right_gravity = false,
  })
  pending[bufnr] = pending[bufnr] or {}
  pending[bufnr][id] = fn
  ensure_decoration_provider()
end

--- Clear transcript highlights and pending lazy callbacks for `bufnr`.
--- @param bufnr integer
function M.clear(bufnr)
  pending[bufnr] = nil
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, pending_ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(bufnr, syntax_ns, 0, -1)
end

--- Clear transcript highlights and pending lazy callbacks within `[start_row, end_row)` (0-indexed).
--- @param bufnr integer
--- @param start_row integer
--- @param end_row integer
function M.clear_range(bufnr, start_row, end_row)
  if end_row <= start_row or not vim.api.nvim_buf_is_valid(bufnr) then return end
  if pending[bufnr] ~= nil then
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, pending_ns, { start_row, 0 }, { end_row - 1, -1 }, {
      overlap = true,
    })
    for _, mark in ipairs(marks) do
      pending[bufnr][mark[1]] = nil
      vim.api.nvim_buf_del_extmark(bufnr, pending_ns, mark[1])
    end
  end
  vim.api.nvim_buf_clear_namespace(bufnr, syntax_ns, start_row, end_row)
end

--- Lazily highlight transcript lines as `filetype`.
--- @param bufnr integer
--- @param row integer 0-indexed
--- @param col integer
--- @param lines string[]
--- @param filetype string
function M.lines(bufnr, row, col, lines, filetype)
  local lang = vim.treesitter.language.get_lang(filetype)
  if lang == nil then return end
  schedule_on_draw(
    bufnr,
    row,
    #lines,
    function(first) highlight_places(bufnr, syntax_ns, sequential_places(first, col, #lines), lines, lang) end
  )
end

--- @param bufnr integer
--- @param row integer
--- @param col integer
--- @param lines string[]
--- @param lang? string
local function highlight_diff(bufnr, row, col, lines, lang)
  local before, after
  local function flush_hunk()
    if before ~= nil and lang ~= nil then
      highlight_places(bufnr, syntax_ns, before.places, before.lines, lang)
      highlight_places(bufnr, syntax_ns, after.places, after.lines, lang)
    end
    before, after = { lines = {}, places = {} }, { lines = {}, places = {} }
  end
  flush_hunk()
  local next_lnum
  for i, line in ipairs(lines) do
    local sign = line:sub(1, 1)
    local number, code = line:match('^.(%s*%d+ )(.*)$')
    local lnum = tonumber(number)
    if lnum == nil or (sign ~= '-' and next_lnum ~= nil and lnum ~= next_lnum) then flush_hunk() end
    if sign ~= '-' then next_lnum = lnum and lnum + 1 end
    if number ~= nil then
      local code_col = col + 1 + #number
      vim.api.nvim_buf_set_extmark(
        bufnr,
        syntax_ns,
        row + i - 1,
        col + 1,
        { end_col = code_col - 1, hl_group = 'OttoLineNumber' }
      )
      if sign ~= '+' then
        table.insert(before.lines, code)
        table.insert(before.places, { row = row + i - 1, col = code_col, hidden = sign == ' ' })
      end
      if sign ~= '-' then
        table.insert(after.lines, code)
        table.insert(after.places, { row = row + i - 1, col = code_col })
      end
    end
  end
  flush_hunk()
end

--- Lazily highlight formatted diff lines (`+12 code`) as `filetype`.
--- @param bufnr integer
--- @param row integer 0-indexed
--- @param col integer
--- @param lines string[]
--- @param filetype? string
function M.diff(bufnr, row, col, lines, filetype)
  local lang = filetype and vim.treesitter.language.get_lang(filetype)
  schedule_on_draw(bufnr, row, #lines, function(first) highlight_diff(bufnr, first, col, lines, lang) end)
end

--- Re-highlight prompt input lines as markdown (without conceal).
--- @param bufnr integer
function M.input(bufnr)
  local row = input.row(bufnr)
  vim.api.nvim_buf_clear_namespace(bufnr, input_ns, row, -1)
  local lines = vim.api.nvim_buf_get_lines(bufnr, row, -1, false)
  highlight_places(bufnr, input_ns, sequential_places(row, 0, #lines), lines, 'markdown', true)
end

--- @class otto.IncrementalHighlighter
--- @field bufnr integer
--- @field namespace integer
--- @field scratch_buf integer
--- @field parser? vim.treesitter.LanguageTree
--- @field started boolean
--- @field private _edit_lo integer
--- @field private _dirty_lo? integer
--- @field private _dirty_hi? integer
local IncrementalHighlighter = {}
IncrementalHighlighter.__index = IncrementalHighlighter

--- Create an incremental treesitter highlighter backed by a scratch buffer for streaming text.
--- @param bufnr integer
--- @param namespace integer
--- @param lang string
--- @return otto.IncrementalHighlighter
function M.incremental(bufnr, namespace, lang)
  local scratch_buf = vim.api.nvim_create_buf(false, true)
  local ok, parser = pcall(vim.treesitter.get_parser, scratch_buf, lang)
  local self = setmetatable({
    bufnr = bufnr,
    namespace = namespace,
    scratch_buf = scratch_buf,
    parser = ok and parser or nil,
    started = false,
    _edit_lo = 0,
  }, IncrementalHighlighter)
  if self.parser ~= nil then
    self.parser:register_cbs({
      on_changedtree = function(changes)
        for _, ch in ipairs(changes) do
          if ch[4] >= self._edit_lo - 1 then
            self._dirty_lo = self._dirty_lo and math.min(self._dirty_lo, ch[1]) or ch[1]
            self._dirty_hi = self._dirty_hi and math.max(self._dirty_hi, ch[4]) or ch[4]
          end
        end
      end,
    }, true)
  end
  return self
end

--- 0-indexed `(last_row, last_col)` of the scratch buffer (`0, 0` before first append).
--- @return integer last_row
--- @return integer last_col
function IncrementalHighlighter:end_pos()
  if not self.started or not vim.api.nvim_buf_is_valid(self.scratch_buf) then return 0, 0 end
  local last = vim.api.nvim_buf_line_count(self.scratch_buf) - 1
  return last, #(vim.api.nvim_buf_get_lines(self.scratch_buf, last, last + 1, true)[1] or '')
end

--- Append `parts` (split on `\n`) to the scratch buffer and incrementally update highlights/conceal in `self.bufnr`.
--- @param row_offset integer 0-indexed first row of streamed text in `self.bufnr`
--- @param parts string[]
function IncrementalHighlighter:append(row_offset, parts)
  if not vim.api.nvim_buf_is_valid(self.scratch_buf) or not vim.api.nvim_buf_is_valid(self.bufnr) then return end
  local edit_lo, edit_hi
  if not self.started then
    self.started = true
    vim.api.nvim_buf_set_lines(self.scratch_buf, 0, -1, false, parts)
    edit_lo, edit_hi = 0, #parts - 1
  else
    local last, col = self:end_pos()
    vim.api.nvim_buf_set_text(self.scratch_buf, last, col, last, col, parts)
    edit_lo, edit_hi = last, last + #parts - 1
  end

  if self.parser == nil then return end

  local line_count = vim.api.nvim_buf_line_count(self.scratch_buf)
  self._edit_lo = edit_lo
  self._dirty_lo, self._dirty_hi = nil, nil
  self.parser:parse({ edit_lo, edit_hi + 1 })

  local lo = math.max(0, math.min(self._dirty_lo or edit_lo, edit_lo, line_count - 1))
  local hi = math.max(lo, math.min(math.max(self._dirty_hi or edit_hi, edit_hi), line_count - 1))
  if lo < edit_lo then self.parser:parse({ lo, hi + 1 }) end

  local target = self.bufnr
  local namespace = self.namespace
  vim.api.nvim_buf_clear_namespace(target, namespace, row_offset + lo, row_offset + hi + 1)
  local lines = vim.api.nvim_buf_get_lines(self.scratch_buf, lo, hi + 1, false)
  local ctx = {
    lo = lo,
    hi = hi,
    concealed_lines = {},
    allow_conceal = true,
    invalidate = true,
    undo_restore = false,
    line_at = function(line) return row_offset + line, 0, lines[line - lo + 1] or '' end,
  }

  self.parser:for_each_tree(function(tree, ltree)
    local sr, _, er = tree:root():range()
    if er < lo or sr > hi then return end
    emit_tree_captures(
      tree,
      ltree:lang(),
      self.scratch_buf,
      function(range, hl_group, priority, conceal, conceal_lines)
        apply_capture(target, namespace, range, hl_group, priority, conceal, conceal_lines, ctx)
      end,
      lo,
      hi + 1
    )
  end)
end

--- Release the scratch buffer and parser.
function IncrementalHighlighter:close()
  self.parser = nil
  if vim.api.nvim_buf_is_valid(self.scratch_buf) then vim.api.nvim_buf_delete(self.scratch_buf, { force = true }) end
end

return M
