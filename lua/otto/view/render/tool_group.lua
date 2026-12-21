--- Contiguous tool-call and thinking group aggregator: summary header, call-ordered entries, and consecutive same-type merging.

local block = require('otto.view.render.block')
local diff = require('otto.view.render.diff')
local render = require('otto.view.render')
local tool = require('otto.view.render.tool')
local util = require('otto.util')

local MAX_INLINE_RANGES = 3
local TREE_MIN_ENTRIES = 8
local DEFAULT_THINKING_WIDTH = 100

--- @class otto.ReadRange
--- @field first integer
--- @field last? integer

--- @class otto.ReadEntry
--- @field path string
--- @field display_path string
--- @field ranges otto.ReadRange[]
--- @field total_lines? integer
--- @field call otto.BlockCall

--- @class otto.EditEntry
--- @field path string
--- @field display_path string
--- @field created boolean
--- @field diff? otto.DiffLine[]
--- @field lines? string[]
--- @field call otto.BlockCall

--- @class otto.ToolItem
--- @field header otto.Chunks
--- @field sections otto.Section[]
--- @field targets? otto.BlockTarget[]
--- @field call otto.BlockCall

--- @class otto.ThinkingEntry
--- @field texts string[]
--- @field duration_ms integer

--- @alias otto.GroupRecord
--- | { kind: 'read', seq: integer, path: string, args: table, details?: table, call: otto.BlockCall }
--- | { kind: 'edit', seq: integer, path: string, diff?: otto.DiffLine[], lines?: string[], call: otto.BlockCall }
--- | { kind: 'command', seq: integer, item: otto.ToolItem }
--- | { kind: 'failure', seq: integer, item: otto.ToolItem }
--- | { kind: 'tool', seq: integer, name: string, item: otto.ToolItem }
--- | { kind: 'thinking', seq: integer, entry: otto.ThinkingEntry }

--- @class otto.ToolGroup
--- @field spaced boolean
--- @field thinking_mode 'collapsed' | 'expanded' | 'hidden'
--- @field records otto.GroupRecord[]
local ToolGroup = {}
ToolGroup.__index = ToolGroup

local M = {}

--- @param spaced boolean
--- @param thinking_mode? 'collapsed' | 'expanded' | 'hidden'
--- @return otto.ToolGroup
function M.new(spaced, thinking_mode)
  return setmetatable({
    spaced = spaced,
    thinking_mode = thinking_mode or 'collapsed',
    records = {},
  }, ToolGroup)
end

--- @param path string
--- @return string
local function display_path(path) return util.short_path(path):match('[^\n]*') or path end

--- Merge sorted line ranges for a read entry (joining adjacent/overlapping within <= 2 lines).
--- @param entry otto.ReadEntry
--- @return otto.ReadRange[]
local function merge_ranges(entry)
  if #entry.ranges == 0 then return {} end
  local sorted = vim.list_slice(entry.ranges)
  table.sort(sorted, function(a, b)
    if a.first ~= b.first then return a.first < b.first end
    if a.last == nil then return false end
    if b.last == nil then return true end
    return a.last < b.last
  end)
  local merged = {} --- @type otto.ReadRange[]
  for _, range in ipairs(sorted) do
    local prev = merged[#merged]
    if prev == nil then
      table.insert(merged, { first = range.first, last = range.last })
    elseif prev.last == nil then
      -- already extends to EOF
    elseif range.first <= prev.last + 3 then
      prev.last = range.last == nil and nil or math.max(prev.last, range.last)
    else
      table.insert(merged, { first = range.first, last = range.last })
    end
  end
  return merged
end

--- Build highlighted range suffix chunks (`:226`, `:1-400`, `:1-50,180-240,+1`) and jump line number.
--- @param entry otto.ReadEntry
--- @return otto.Chunks? suffix
--- @return integer lnum
local function format_read_ranges(entry)
  local merged = merge_ranges(entry)
  if #merged == 0 then return nil, 1 end
  if
    #merged == 1
    and merged[1].first == 1
    and entry.total_lines ~= nil
    and merged[1].last ~= nil
    and merged[1].last >= entry.total_lines
  then
    return { { ':' .. entry.total_lines, 'OttoToolArg' } }, 1
  end
  local parts = {} --- @type string[]
  local limit = math.min(#merged, MAX_INLINE_RANGES)
  for i = 1, limit do
    local range = merged[i]
    if range.last == nil or range.first == range.last then
      table.insert(parts, tostring(range.first))
    else
      table.insert(parts, ('%d-%d'):format(range.first, range.last))
    end
  end
  local chunks = { { ':' .. table.concat(parts, ','), 'OttoToolArg' } } --- @type otto.Chunks
  if #merged > MAX_INLINE_RANGES then
    table.insert(chunks, { (',+%d'):format(#merged - MAX_INLINE_RANGES), 'OttoToolDetail' })
  end
  return chunks, merged[1].first
end

--- Merge one raw read record into `(list, by_path)`.
--- @param list otto.ReadEntry[]
--- @param by_path table<string, otto.ReadEntry>
--- @param rec { path: string, args: table, details?: table, call: otto.BlockCall }
local function merge_read(list, by_path, rec)
  local short = display_path(rec.path)
  local entry = by_path[short]
  if entry == nil then
    entry = { path = rec.path, display_path = short, ranges = {}, call = rec.call }
    by_path[short] = entry
    table.insert(list, entry)
  end

  local args, details = rec.args, rec.details
  local arg_offset, arg_limit = tonumber(args.offset), tonumber(args.limit)
  local det_offset = details and tonumber(details.offset) or nil
  local det_lines = details and tonumber(details.lines_read) or nil
  local det_total = details and tonumber(details.total_lines) or nil
  if det_total and det_total > 0 then entry.total_lines = det_total end

  if det_offset and det_lines and det_lines > 0 then
    table.insert(entry.ranges, { first = det_offset, last = det_offset + det_lines - 1 })
  elseif arg_offset ~= nil or arg_limit ~= nil then
    local first = arg_offset or 1
    table.insert(entry.ranges, { first = first, last = arg_limit and (first + arg_limit - 1) or nil })
  end
end

--- Merge one raw edit/write record into `(list, by_path)`.
--- @param list otto.EditEntry[]
--- @param by_path table<string, otto.EditEntry>
--- @param rec { path: string, diff?: otto.DiffLine[], lines?: string[], call: otto.BlockCall }
local function merge_edit(list, by_path, rec)
  local short = display_path(rec.path)
  local existing = by_path[short]
  if existing == nil then
    local entry = {
      path = rec.path,
      display_path = short,
      created = rec.diff == nil,
      diff = rec.diff,
      lines = rec.lines,
      call = rec.call,
    }
    by_path[short] = entry
    table.insert(list, entry)
    return
  end

  existing.call = rec.call
  if existing.created then
    if rec.lines ~= nil then
      existing.lines = rec.lines
    elseif rec.diff ~= nil and existing.lines ~= nil then
      existing.lines = diff.apply(existing.lines, rec.diff)
    end
  elseif rec.diff ~= nil then
    existing.diff = diff.merge(existing.diff or {}, rec.diff)
  elseif rec.lines ~= nil then
    existing.created = true
    existing.diff = nil
    existing.lines = rec.lines
  end
end

--- Record a succeeded `read` call into the group.
--- @param path string
--- @param args table
--- @param details? table
--- @param call_record otto.BlockCall
--- @param seq? integer
function ToolGroup:add_read(path, args, details, call_record, seq)
  table.insert(self.records, {
    kind = 'read',
    seq = seq or (#self.records + 1),
    path = path,
    args = args,
    details = details,
    call = call_record,
  })
end

--- Record a succeeded `edit` or `write` into the group.
--- @param path string
--- @param diff_lines? otto.DiffLine[]
--- @param created_lines? string[]
--- @param call_record otto.BlockCall
--- @param seq? integer
function ToolGroup:add_edit(path, diff_lines, created_lines, call_record, seq)
  table.insert(self.records, {
    kind = 'edit',
    seq = seq or (#self.records + 1),
    path = path,
    diff = diff_lines,
    lines = created_lines,
    call = call_record,
  })
end

--- Record a succeeded bash command.
--- @param item otto.ToolItem
--- @param seq? integer
function ToolGroup:add_command(item, seq)
  table.insert(self.records, { kind = 'command', seq = seq or (#self.records + 1), item = item })
end

--- Record a failed tool call.
--- @param item otto.ToolItem
--- @param seq? integer
function ToolGroup:add_failure(item, seq)
  table.insert(self.records, { kind = 'failure', seq = seq or (#self.records + 1), item = item })
end

--- Record a non-standalone custom/other tool call.
--- @param name string
--- @param item otto.ToolItem
--- @param seq? integer
function ToolGroup:add_tool(name, item, seq)
  table.insert(self.records, { kind = 'tool', seq = seq or (#self.records + 1), name = name, item = item })
end

--- Record a thinking block in the group and return its entry.
--- @param text string
--- @param duration_ms integer
--- @param seq? integer
--- @return otto.ThinkingEntry
function ToolGroup:add_thinking(text, duration_ms, seq)
  local entry = { texts = { text }, duration_ms = duration_ms }
  table.insert(self.records, { kind = 'thinking', seq = seq or (#self.records + 1), entry = entry })
  return entry
end

--- Extract a single-line summary preview from committed thinking lines (first heading, else first non-empty line).
--- @param lines string[]
--- @param max_width integer
--- @return string
local function extract_thinking_preview(lines, max_width)
  if max_width <= 0 then return '' end
  local preview
  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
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
  preview = vim.trim(preview:gsub('%*%*', ''):gsub('^#+%s+', ''):gsub('%s+', ' '))
  return preview ~= '' and util.truncate_width(preview, max_width) or ''
end

--- @param ms? integer
--- @param lines string[]
--- @param width? integer
--- @return otto.Chunks
local function thinking_header(ms, lines, width)
  local duration = ms and ms >= 1000 and (' for %s'):format(util.format_duration_ms(ms)) or ''
  local header = { { 'thought', 'OttoToolName' } }
  if duration ~= '' then table.insert(header, { duration, 'OttoThinking' }) end
  local sep = ' · '
  local max_preview = (width or DEFAULT_THINKING_WIDTH) - vim.fn.strdisplaywidth('thought' .. duration .. sep)
  local preview = extract_thinking_preview(lines, max_preview)
  if preview ~= '' then table.insert(header, { sep .. preview, 'OttoThinkingPreview' }) end
  return header
end

--- @param blk otto.Block
--- @param entry otto.ThinkingEntry
--- @param opts? { fold?: boolean, nested?: boolean, width?: integer }
local function append_thinking_entry(blk, entry, opts)
  local lines = {}
  for _, chunk in ipairs(entry.texts) do
    vim.list_extend(lines, vim.split(chunk, '\n', { plain = true }))
  end
  local start_row = blk:add_chunks('', thinking_header(entry.duration_ms, lines, opts and opts.width))
  blk:add_sections({ { lines = lines } }, '', { line_hl = 'OttoThinking' })
  local end_row = #blk.lines - 1
  if opts and opts.fold then blk:add_fold(start_row, end_row, { nested = opts.nested }) end
end

--- @param blk otto.Block
--- @param item otto.ToolItem
--- @param opts? { fold?: boolean, nested?: boolean }
local function append_item(blk, item, opts)
  local start_row = blk:add_chunks('', item.header)
  blk:add_sections(item.sections, '')
  local end_row = #blk.lines - 1
  blk:add_targets(item.targets, start_row)
  blk:add_call(start_row, end_row - start_row + 1, item.call)
  if opts and opts.fold then blk:add_fold(start_row, end_row, { nested = opts.nested }) end
end

--- @param blk otto.Block
--- @param entry otto.EditEntry
--- @param nested boolean
--- @param indent? string
--- @param label? string
local function append_edit_entry(blk, entry, nested, indent, label)
  indent = indent or ''
  local start_row, jump_lnum
  if entry.created then
    local lines = entry.lines or {}
    local stat = diff.stat_chunks(#lines, 0, true)
    local header = label and tool.path_chunks(label, stat) or tool.path_header('write', entry.display_path, stat)
    start_row = blk:add_chunks(indent, header)
    if #lines > 0 then
      local ft = vim.filetype.match({ filename = entry.path })
      blk:add_sections({ { lines = lines, filetype = ft, path = entry.path, lnum = 1 } }, indent)
    end
  else
    local diff_lines = entry.diff or {}
    local added, removed = diff.counts(diff_lines)
    local stat = diff.stat_chunks(added, removed)
    local header = label and tool.path_chunks(label, stat) or tool.path_header('edit', entry.display_path, stat)
    start_row = blk:add_chunks(indent, header)
    jump_lnum = blk:add_diff(diff_lines, entry.path, indent)
  end
  local end_row = #blk.lines - 1
  table.insert(blk.targets, { row = start_row, path = entry.path, lnum = jump_lnum })
  blk:add_call(start_row, end_row - start_row + 1, entry.call)
  blk:add_fold(start_row, end_row, { nested = nested })
end

--- @param blk otto.Block
--- @param entry otto.ReadEntry
--- @param indent? string
--- @param label? string
local function append_read_entry(blk, entry, indent, label)
  indent = indent or ''
  local suffix, lnum = format_read_ranges(entry)
  local header = label and tool.path_chunks(label, suffix) or tool.path_header('read', entry.display_path, suffix)
  local row = blk:add_chunks(indent, header)
  table.insert(blk.targets, { row = row, path = entry.path, lnum = lnum })
  blk:add_call(row, 1, entry.call)
end

--- @class otto.DirNode
--- @field name string
--- @field dirs table<string, otto.DirNode>
--- @field files { name: string, entry: any }[]

--- Compress single-child directory chains in place (`lua` -> `otto` -> `view` becomes `lua/otto/view`).
--- @param node otto.DirNode
--- @return otto.DirNode
local function compress_dir(node)
  while #node.files == 0 do
    local first_key = next(node.dirs)
    if first_key == nil or next(node.dirs, first_key) ~= nil then break end
    local child = node.dirs[first_key]
    node.name = node.name == '/' and ('/' .. child.name) or (node.name .. '/' .. child.name)
    node.dirs = child.dirs
    node.files = child.files
  end
  local compressed = {} --- @type table<string, otto.DirNode>
  for _, child in pairs(node.dirs) do
    local next_child = compress_dir(child)
    compressed[next_child.name] = next_child
  end
  node.dirs = compressed
  return node
end

--- Build a compressed directory tree from entries having `display_path`.
--- @param entries { display_path: string }[]
--- @return otto.DirNode
local function build_tree(entries)
  local root = { name = '', dirs = {}, files = {} } --- @type otto.DirNode
  for _, entry in ipairs(entries) do
    local parts = vim.split(entry.display_path, '/', { plain = true })
    local filename = table.remove(parts)
    if parts[1] == '' then
      if #parts >= 2 then
        table.remove(parts, 1)
        parts[1] = '/' .. parts[1]
      else
        parts[1] = '/'
      end
    end
    local node = root
    for _, seg in ipairs(parts) do
      if node.dirs[seg] == nil then node.dirs[seg] = { name = seg, dirs = {}, files = {} } end
      node = node.dirs[seg]
    end
    table.insert(node.files, { name = filename, entry = entry })
  end
  local compressed = {} --- @type table<string, otto.DirNode>
  for _, child in pairs(root.dirs) do
    local next_child = compress_dir(child)
    compressed[next_child.name] = next_child
  end
  root.dirs = compressed
  return root
end

--- Render a compressed directory tree into `blk`, invoking `append_leaf(blk, entry, indent, filename)` for each file.
--- @param blk otto.Block
--- @param node otto.DirNode
--- @param indent string
--- @param append_leaf fun(blk: otto.Block, entry: any, indent: string, filename: string)
local function append_tree_node(blk, node, indent, append_leaf)
  local files = vim.list_slice(node.files)
  table.sort(files, function(a, b) return a.name < b.name end)
  for _, file in ipairs(files) do
    append_leaf(blk, file.entry, indent, file.name)
  end

  local dirs = vim.tbl_values(node.dirs)
  table.sort(dirs, function(a, b) return a.name < b.name end)
  for _, dir in ipairs(dirs) do
    local prefix = dir.name == '/' and '/' or (dir.name .. '/')
    if #dir.files == 1 and next(dir.dirs) == nil then
      append_leaf(blk, dir.files[1].entry, indent, prefix .. dir.files[1].name)
    else
      blk:add_chunks(indent, { { prefix, 'OttoToolArg' } })
      append_tree_node(blk, dir, indent .. block.INDENT, append_leaf)
    end
  end
end

--- @param count integer
--- @param fmt string
--- @return string
local function format_count(count, fmt)
  local plural = fmt:match('[sh]$') and 'es' or 's'
  return fmt:format(count) .. (count > 1 and plural or '')
end

--- Build the edit summary chunks (e.g. `"edited 2 files  +12 -4"`).
--- @param edits otto.EditEntry[]
--- @return otto.Chunks
local function edit_summary(edits)
  local total_added, total_removed, all_created = 0, 0, true
  for _, entry in ipairs(edits) do
    if entry.created then
      total_added = total_added + #(entry.lines or {})
    else
      all_created = false
      local a, r = diff.counts(entry.diff or {})
      total_added = total_added + a
      total_removed = total_removed + r
    end
  end
  local verb = all_created and 'wrote' or 'edited'
  local chunks = { { format_count(#edits, verb .. ' %d file'), 'OttoToolSummary' } }
  return vim.list_extend(chunks, diff.stat_chunks(total_added, total_removed, all_created))
end

--- Build the top-level summary header chunks across all records in the group.
--- @param records otto.GroupRecord[]
--- @return otto.Chunks
local function summary_header(records)
  local edits, edits_by_path = {}, {}
  local reads, reads_by_path = {}, {}
  local commands_count, failures_count = 0, 0
  local tool_order, tool_counts = {}, {}

  for _, rec in ipairs(records) do
    if rec.kind == 'edit' then
      merge_edit(edits, edits_by_path, rec)
    elseif rec.kind == 'read' then
      merge_read(reads, reads_by_path, rec)
    elseif rec.kind == 'command' then
      commands_count = commands_count + 1
    elseif rec.kind == 'failure' then
      failures_count = failures_count + 1
    elseif rec.kind == 'tool' then
      if tool_counts[rec.name] == nil then
        tool_counts[rec.name] = 0
        table.insert(tool_order, rec.name)
      end
      tool_counts[rec.name] = tool_counts[rec.name] + 1
    end
  end

  local chunks = {} --- @type otto.Chunks
  local function add(part)
    if #chunks > 0 then table.insert(chunks, { ', ', 'OttoToolSummary' }) end
    vim.list_extend(chunks, part)
  end

  if #edits > 0 then add(edit_summary(edits)) end
  if #reads > 0 then add({ { format_count(#reads, 'read %d file'), 'OttoToolSummary' } }) end
  if commands_count > 0 then add({ { format_count(commands_count, 'ran %d command'), 'OttoToolSummary' } }) end
  for _, name in ipairs(tool_order) do
    local renderer = render.get_tool(name)
    local fmt = renderer and renderer.summary or 'called %d tool'
    add({ { format_count(tool_counts[name], fmt), 'OttoToolSummary' } })
  end
  if failures_count > 0 then add({ { ('%d failed'):format(failures_count), 'OttoToolFailed' } }) end
  return chunks
end

--- @param blk otto.Block
--- @param entries otto.ReadEntry[]
--- @param subheaded boolean
local function append_read_tree(blk, entries, subheaded)
  local start_row = #blk.lines
  local indent = ''
  if subheaded then
    blk:add_chunks('', { { format_count(#entries, 'read %d file'), 'OttoToolSummary' } })
    indent = block.INDENT
  end
  append_tree_node(blk, build_tree(entries), indent, append_read_entry)
  if subheaded then blk:add_fold(start_row, #blk.lines - 1, { nested = true }) end
end

--- @param blk otto.Block
--- @param entries otto.EditEntry[]
--- @param subheaded boolean
local function append_edit_tree(blk, entries, subheaded)
  local indent = ''
  if subheaded then
    blk:add_chunks('', edit_summary(entries))
    indent = block.INDENT
  end
  append_tree_node(
    blk,
    build_tree(entries),
    indent,
    function(b, entry, leaf_indent, filename) append_edit_entry(b, entry, true, leaf_indent, filename) end
  )
end

--- Coalesce consecutive same-type records in call order (merging consecutive reads/edits/thoughts and collapsing >=N runs into a directory tree).
--- @param records otto.GroupRecord[]
--- @return ({ kind: 'read', entry: otto.ReadEntry } | { kind: 'read_tree', entries: otto.ReadEntry[] } | { kind: 'edit', entry: otto.EditEntry } | { kind: 'edit_tree', entries: otto.EditEntry[] } | { kind: 'thinking', entry: otto.ThinkingEntry } | { kind: 'item', item: otto.ToolItem })[]
local function coalesce_runs(records)
  local out = {}
  local i = 1
  while i <= #records do
    local rec = records[i]
    if rec.kind == 'read' then
      local run, by_path = {}, {}
      while i <= #records and records[i].kind == 'read' do
        merge_read(run, by_path, records[i])
        i = i + 1
      end
      if #run >= TREE_MIN_ENTRIES then
        table.insert(out, { kind = 'read_tree', entries = run })
      else
        for _, entry in ipairs(run) do
          table.insert(out, { kind = 'read', entry = entry })
        end
      end
    elseif rec.kind == 'edit' then
      local run, by_path = {}, {}
      while i <= #records and records[i].kind == 'edit' do
        merge_edit(run, by_path, records[i])
        i = i + 1
      end
      if #run >= TREE_MIN_ENTRIES then
        table.insert(out, { kind = 'edit_tree', entries = run })
      else
        for _, entry in ipairs(run) do
          table.insert(out, { kind = 'edit', entry = entry })
        end
      end
    elseif rec.kind == 'thinking' then
      local texts, duration_ms = {}, 0
      while i <= #records and records[i].kind == 'thinking' do
        local entry = records[i].entry
        vim.list_extend(texts, entry.texts)
        duration_ms = duration_ms + entry.duration_ms
        i = i + 1
      end
      table.insert(out, { kind = 'thinking', entry = { texts = texts, duration_ms = duration_ms } })
    else
      table.insert(out, { kind = 'item', item = rec.item })
      i = i + 1
    end
  end
  return out
end

--- Compile the group into a standalone item (when count == 1) or one summary-headed block ordered by call sequence.
--- @param width? integer
--- @return otto.Block?
function ToolGroup:build(width)
  if #self.records == 0 then return nil end

  table.sort(self.records, function(a, b) return a.seq < b.seq end)
  local rendered = coalesce_runs(self.records)
  if #rendered == 0 then return nil end

  local multi = #rendered > 1 or rendered[1].kind == 'read_tree' or rendered[1].kind == 'edit_tree'
  local kind = (not multi and rendered[1].kind == 'thinking') and 'thinking' or 'tool'
  local blk = block.new(kind, { spaced = self.spaced })
  if multi then blk:add_chunks('', summary_header(self.records)) end

  local fold_thoughts = self.thinking_mode == 'collapsed'
  local subheaded = #rendered > 1
  for _, node in ipairs(rendered) do
    if node.kind == 'item' then
      append_item(blk, node.item, { fold = true, nested = multi })
    elseif node.kind == 'edit' then
      append_edit_entry(blk, node.entry, multi)
    elseif node.kind == 'edit_tree' then
      append_edit_tree(blk, node.entries, subheaded)
    elseif node.kind == 'read' then
      append_read_entry(blk, node.entry)
    elseif node.kind == 'read_tree' then
      append_read_tree(blk, node.entries, subheaded)
    elseif node.kind == 'thinking' then
      append_thinking_entry(blk, node.entry, { fold = fold_thoughts, nested = multi, width = width })
    end
  end

  if multi then blk:add_fold(0, #blk.lines - 1, { deferred = true }) end
  return blk
end

return M
