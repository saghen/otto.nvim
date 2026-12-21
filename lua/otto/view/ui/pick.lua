--- Fuzzy pickers (uses `minibuffer` when initialized, else `vim.ui.select`) and session switcher.

local buffers = require('otto.view.buffers')
local sessions = require('otto.session')
local store = require('otto.store')
local uri = require('otto.view.uri')
local util = require('otto.util')

--- @class otto.PickOpts<T>
--- @field prompt string
--- @field items T[]
--- @field format fun(item: T): otto.Chunks, otto.Chunks?
--- @field text? fun(item: T): string
--- @field preview? fun(item?: T)
--- @field fuzzy? boolean
--- @field on_accept fun(item: T)

local M = {}

--- Truncate `chunks` to display `width`, padding with spaces so right-aligned notes line up.
--- @param chunks otto.Chunks
--- @param width integer
--- @return otto.Chunks
local function fit(chunks, width)
  local out, remaining = {}, width
  for _, chunk in ipairs(chunks) do
    if remaining <= 0 then break end
    local text = chunk[1]
    local w = vim.api.nvim_strwidth(text)
    if w <= remaining then
      table.insert(out, { text, chunk[2] })
      remaining = remaining - w
    else
      local truncated = vim.fn.strcharpart(text, 0, math.max(remaining - 1, 0)) .. '…'
      table.insert(out, { truncated, chunk[2] })
      remaining = math.max(remaining - vim.api.nvim_strwidth(truncated), 0)
    end
  end
  if remaining > 0 then table.insert(out, { (' '):rep(remaining) }) end
  return out
end

--- Orderless space-separated word filter (`!word` excludes, uppercase = case-sensitive).
--- @param items any[]
--- @param texts table<any, string>
--- @param query string
--- @return any[]
local function filter(items, texts, query)
  local words = vim.split(query, '%s+', { trimempty = true })
  return vim.tbl_filter(function(item)
    for _, word in ipairs(words) do
      local exclude = word:sub(1, 1) == '!'
      if exclude then word = word:sub(2) end
      local item_text = word:find('%u') and texts[item] or texts[item]:lower()
      if word ~= '' and (item_text:find(word, 1, true) ~= nil) == exclude then return false end
    end
    return true
  end, items)
end

--- Fuzzy filter via `matchfuzzy` with orderless fallback on formatted lines.
--- @param items any[]
--- @param texts table<any, string>
--- @param lines? table<any, string>
--- @param query string
--- @return any[]
local function fuzzy(items, texts, lines, query)
  if query == '' then return items end
  local entries = {}
  for index, item in ipairs(items) do
    entries[index] = { text = texts[item], index = index }
  end
  local matched, seen = {}, {}
  for _, entry in ipairs(vim.fn.matchfuzzy(entries, query, { key = 'text' })) do
    local item = items[entry.index]
    table.insert(matched, item)
    seen[item] = true
  end
  for _, item in ipairs(lines and filter(items, lines, query) or {}) do
    if not seen[item] then table.insert(matched, item) end
  end
  return matched
end

local function safely(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then util.notify(tostring(err)) end
end

--- @param picker otto.PickOpts<any>
local function fallback(picker)
  local function format_item(item)
    local chunks, notes = picker.format(item)
    return util.join(chunks) .. (notes and '  ' .. util.join(notes) or '')
  end
  vim.ui.select(picker.items, { prompt = picker.prompt, format_item = format_item }, function(item)
    if item ~= nil then safely(picker.on_accept, item) end
  end)
end

--- Open a fuzzy picker (`minibuffer` when initialized, otherwise `vim.ui.select`).
--- @generic T
--- @param picker otto.PickOpts<T>
function M.select(picker)
  local ok, minibuffer = pcall(require, 'minibuffer')
  local has_state, state = pcall(require, 'minibuffer.internal.state')
  if not ok or not has_state or not state.initialized then return fallback(picker) end

  local texts, lines = {}, {}
  for _, item in ipairs(picker.items) do
    lines[item] = util.join((picker.format(item)))
    texts[item] = picker.text and picker.text(item) or lines[item]
  end
  local previewed
  local function preview(item)
    if picker.preview == nil or item == previewed then return end
    previewed = item
    safely(picker.preview, item)
  end

  minibuffer.select({
    prompt = picker.prompt,
    max_height = 15,
    fetch_fn = function(_, callback) callback(picker.items) end,
    filter_fn = function(ctx)
      if not picker.fuzzy then return filter(ctx.items, texts, ctx.input) end
      return fuzzy(ctx.items, texts, picker.text and lines, ctx.input)
    end,
    format_fn = function(item)
      local chunks, notes = picker.format(item)
      notes = notes or {}
      local width = vim.o.columns - 4 - vim.api.nvim_strwidth(util.join(notes))
      local line = vim.list_extend(fit(chunks, width), { { '  ' } })
      return vim.tbl_map(function(chunk) return { text = chunk[1], hl = chunk[2] } end, vim.list_extend(line, notes))
    end,
    on_change = function(_, item) preview(item) end,
    on_accept = function(selection) safely(picker.on_accept, selection[1].item) end,
    on_close = function() preview(nil) end,
  })
end

--- Pick a live session (default) or include saved sessions for the current cwd (`opts.saved = true`).
--- @param opts? { saved?: boolean }
function M.sessions(opts)
  local with_saved = opts ~= nil and opts.saved == true

  local function present(saved_list)
    local current = vim.api.nvim_get_current_buf()
    local visible = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      visible[vim.api.nvim_win_get_buf(win)] = true
    end
    local function rank(bufnr)
      if with_saved then return 0 end
      return bufnr == current and 2 or visible[bufnr] and 1 or 0
    end

    local list, by_id = {}, {}
    local infos = vim.tbl_filter(
      function(buf) return buffers.get(buf.bufnr) ~= nil end,
      vim.fn.getbufinfo({ bufloaded = 1 })
    )
    table.sort(infos, function(a, b)
      local ra, rb = rank(a.bufnr), rank(b.bufnr)
      if ra ~= rb then return ra < rb end
      return a.lastused > b.lastused
    end)

    for _, buf in ipairs(infos) do
      local view = buffers.get(buf.bufnr)
      local sess = view.session
      local item = {
        id = sess.id,
        uri = uri.for_session(sess),
        title = sess:name(),
        view = view,
        session = sess,
      }
      table.insert(list, item)
      by_id[sess.id] = item
    end

    for _, sess in ipairs(sessions.list()) do
      if by_id[sess.id] == nil then
        local item = {
          id = sess.id,
          uri = uri.for_session(sess),
          title = sess:name(),
          session = sess,
        }
        table.insert(list, item)
        by_id[sess.id] = item
      end
    end

    for _, meta in ipairs(saved_list or {}) do
      local item = by_id[meta.id]
      if item == nil then
        item = {
          id = meta.id,
          uri = uri.format(meta.id),
          title = meta.name or (meta.prompt and meta.prompt:match('[^\n]*')) or nil,
          saved = meta,
        }
        table.insert(list, item)
        by_id[meta.id] = item
      else
        item.title = item.title or meta.name or (meta.prompt and meta.prompt:match('[^\n]*')) or nil
        item.saved = meta
      end
    end

    if #list == 0 then return util.notify('no sessions', vim.log.levels.INFO) end

    local now_sec = os.time()
    M.select({
      prompt = with_saved and 'Resume session: ' or 'Session: ',
      items = list,
      format = function(item)
        local chunks = { { '󰚩 ', 'OttoWinbarIcon' }, { item.title or item.id } }
        local notes = {}
        local sess = item.session
        if sess then
          if sess.status ~= 'idle' then
            table.insert(notes, { sess.status, 'OttoStatus' })
          elseif item.view == nil then
            table.insert(notes, { 'live', 'OttoStatus' })
          elseif with_saved then
            table.insert(notes, { 'open', 'OttoStatus' })
          end
        end
        if item.saved then
          local age = util.format_age(now_sec - math.floor((item.saved.updated_at or 0) / 1000))
          table.insert(notes, { (' %3d msgs %4s'):format(item.saved.message_count or 0, age) })
        end
        table.insert(notes, { '  ' .. item.id:sub(-8), 'Comment' })
        return chunks, notes
      end,
      on_accept = function(item)
        if item.view and vim.api.nvim_buf_is_valid(item.view.bufnr) then
          vim.cmd.buffer(item.view.bufnr)
        else
          vim.cmd.edit(vim.fn.fnameescape(item.uri))
        end
      end,
    })
  end

  if not with_saved then return present(nil) end
  util.run_task(function()
    local saved = store.list({ cwd = vim.fs.normalize(vim.fn.getcwd()) })
    util.exit_fast_event()
    present(saved)
  end)
end

return M
