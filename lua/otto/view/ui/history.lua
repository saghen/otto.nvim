--- Cross-session prompt history (`history.jsonl`) and unsent draft persistence (`drafts.json`).

local input = require('otto.view.input')
local pick = require('otto.view.ui.pick')
local scroll = require('otto.view.ui.scroll')
local util = require('otto.util')

local DRAFT_DAYS = 30

--- @class otto.HistoryEntry
--- @field text string
--- @field cwd string
--- @field at integer Epoch seconds
--- @field session string Session URI (`otto://<id>`)

--- @class otto.Recall
--- @field entries otto.HistoryEntry[] Newest first (draft at index 0)
--- @field index integer
--- @field edits table<otto.HistoryEntry, string>

local M = {}

local entries = {} --- @type otto.HistoryEntry[]
local offset = 0
local warned = false

--- @param name string
--- @return string
local function state_path(name) return vim.fs.joinpath(vim.fn.stdpath('state'), 'otto', name) end

--- @param err any
local function warn(err)
  if not warned then util.notify('history: ' .. tostring(err), vim.log.levels.WARN) end
  warned = true
end

--- Incrementally read any lines appended to `history.jsonl` since `offset`.
local function read_appended()
  local path = state_path('history.jsonl')
  local stat = vim.uv.fs_stat(path)
  if not stat then
    entries, offset = {}, 0
    return
  end
  if stat.size < offset then
    entries, offset = {}, 0
  end
  if stat.size == offset then return end

  local fd = vim.uv.fs_open(path, 'r', 420)
  if not fd then return end
  local chunk = vim.uv.fs_read(fd, stat.size - offset, offset)
  vim.uv.fs_close(fd)
  if not chunk or chunk == '' then return end

  local last_nl = chunk:match('.*()\n')
  if not last_nl then return end
  offset = offset + last_nl
  for _, line in ipairs(vim.split(chunk:sub(1, last_nl - 1), '\n', { plain = true })) do
    if line ~= '' then
      local entry = util.json_decode(line)
      if type(entry) == 'table' and type(entry.text) == 'string' then table.insert(entries, entry) end
    end
  end
end

--- Record a submitted prompt (entries starting with whitespace are skipped, like shells).
--- @param text string
--- @param session_uri string
function M.add(text, session_uri)
  if text:match('^%s') or vim.trim(text) == '' then return end
  local path = state_path('history.jsonl')
  util.mkdirp(vim.fs.dirname(path))
  local file, err = io.open(path, 'a')
  if file == nil then return warn(err) end
  file:write(
    vim.json.encode({ text = vim.trim(text), cwd = vim.fn.getcwd(), at = os.time(), session = session_uri }) .. '\n'
  )
  file:close()
end

--- List deduplicated prompt history newest-first (optionally filtered by `cwd`).
--- @param cwd? string
--- @return otto.HistoryEntry[]
function M.list(cwd)
  read_appended()
  local list, seen = {}, {}
  for i = #entries, 1, -1 do
    local entry = entries[i]
    if (cwd == nil or entry.cwd == cwd) and not seen[entry.text] then
      seen[entry.text] = true
      table.insert(list, entry)
    end
  end
  return list
end

--- @param bufnr integer
--- @param text string
local function set_input(bufnr, text)
  vim.bo[bufnr].undolevels = vim.bo[bufnr].undolevels
  input.set(bufnr, text)
  if vim.api.nvim_get_current_buf() ~= bufnr then return end
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(bufnr), #(text:match('[^\n]*$') or '') })
  scroll.follow(bufnr)
end

--- @param view otto.View
local function leave(view)
  local recall = view.recall
  local entry = recall.entries[recall.index]
  local text = input.get(view.bufnr)
  recall.edits[entry] = text ~= entry.text and text or nil
end

--- @param view otto.View
--- @return otto.Recall
local function recall_of(view)
  local recall = view.recall or { index = 0, edits = {}, entries = {} }
  if recall.index == 0 then
    local draft = recall.entries[0] or { text = '' }
    recall.entries = M.list(vim.fn.getcwd())
    recall.entries[0] = draft
  end
  view.recall = recall
  return recall
end

--- Step through prompt history (`count > 0` for older, `< 0` for newer).
--- @param view otto.View
--- @param count integer
function M.step(view, count)
  local recall = recall_of(view)
  local index = math.max(math.min(recall.index + count, #recall.entries), 0)
  if index == recall.index then return end
  leave(view)
  recall.index = index
  local entry = recall.entries[index]
  set_input(view.bufnr, recall.edits[entry] or entry.text)
end

--- Recall `entry` into input while preserving the prior draft for `<M-n>`.
--- @param view otto.View
--- @param entry otto.HistoryEntry | { text: string }
function M.recall(view, entry)
  local recall = recall_of(view)
  leave(view)
  recall.index = 0
  for i, other in ipairs(recall.entries) do
    if other == entry then recall.index = i end
  end
  if recall.index == 0 then
    table.insert(recall.entries, 1, entry)
    recall.index = 1
  end
  recall.edits[entry] = nil
  set_input(view.bufnr, entry.text)
end

--- Open a fuzzy history picker with live input preview.
--- @param view otto.View
--- @param opts? { all?: boolean }
function M.pick(view, opts)
  local all = opts ~= nil and opts.all == true
  local bufnr = view.bufnr
  local original = input.get(bufnr)
  local function show(text)
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    local undolevels = vim.bo[bufnr].undolevels
    vim.bo[bufnr].undolevels = -1
    local ok, err = pcall(input.set, bufnr, text)
    vim.bo[bufnr].undolevels = undolevels
    if not ok then error(err, 0) end
  end

  pick.select({
    prompt = 'History: ',
    items = M.list(not all and vim.fn.getcwd() or nil),
    format = function(entry)
      local lines = vim.split(entry.text, '\n', { plain = true })
      local chunks = { { lines[1] } }
      if #lines > 1 then table.insert(chunks, { ('  +%d lines'):format(#lines - 1), 'Comment' }) end
      local notes = { { util.format_age(os.time() - entry.at), 'Comment' } }
      if all then table.insert(notes, 1, { util.short_path(entry.cwd) .. '  ', 'OttoPath' }) end
      return chunks, notes
    end,
    text = function(entry) return entry.text end,
    preview = function(entry) show(entry and entry.text or original) end,
    on_accept = function(entry)
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      show(original)
      M.recall(view, entry)
    end,
  })
end

--- @return table<string, { text: string, at: integer }>
local function read_drafts()
  local content = util.read_file(state_path('drafts.json'))
  if not content then return {} end
  return util.json_decode(content) or {}
end

--- Persist unsent prompt drafts for `bufnrs` (pruning drafts older than `DRAFT_DAYS`).
--- @param bufnrs integer[]
function M.save_drafts(bufnrs)
  local drafts = read_drafts()
  local now = os.time()
  for name, draft in pairs(drafts) do
    if type(draft) ~= 'table' or now - (draft.at or 0) > DRAFT_DAYS * 86400 then drafts[name] = nil end
  end
  for _, bufnr in ipairs(bufnrs) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      local text = input.get(bufnr)
      drafts[vim.api.nvim_buf_get_name(bufnr)] = vim.trim(text) ~= '' and { text = text, at = now } or nil
    end
  end
  local ok, err = pcall(util.write_atomic, state_path('drafts.json'), vim.json.encode(drafts))
  if not ok then warn(err) end
end

--- Restore any saved unsent draft for `bufnr` if its input is currently empty.
--- @param bufnr integer
function M.restore_draft(bufnr)
  local drafts = read_drafts()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if drafts[name] == nil then return end
  if input.get(bufnr) == '' then set_input(bufnr, drafts[name].text) end
  drafts[name] = nil
  local ok, err = pcall(util.write_atomic, state_path('drafts.json'), vim.json.encode(drafts))
  if not ok then warn(err) end
end

--- Clear history recall state after submission.
--- @param view otto.View
function M.reset(view) view.recall = nil end

return M
