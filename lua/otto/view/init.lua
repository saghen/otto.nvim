--- `otto.View` class and prompt-buffer lifecycle (`new`, `open`, `load`, `unload`, `append`, `detach`, `close`).

local buffers = require('otto.view.buffers')
local commands = require('otto.view.ui.commands')
local config = require('otto.config')
local footer = require('otto.view.ui.footer')
local history = require('otto.view.ui.history')
local input = require('otto.view.input')
local keymaps = require('otto.view.ui.keymaps')
local layout = require('otto.view.render.layout')
local meta = require('otto.view.ui.meta')
local sessions = require('otto.session')
local splash = require('otto.view.ui.splash')
local transcript = require('otto.view.render.transcript')
local uri = require('otto.view.uri')
local util = require('otto.util')

--- @class otto.View
--- @field bufnr integer
--- @field session otto.Session
--- @field layout otto.Layout
--- @field transcript otto.Transcript
--- @field footer otto.Footer
--- @field unsubscribe fun()
--- @field follow_up? boolean
--- @field recall? otto.Recall
local View = {}
View.__index = View

local M = {}

local function fire_autocmd(pattern, view)
  vim.api.nvim_exec_autocmds('User', {
    pattern = pattern,
    modeline = false,
    data = { session_id = view.session.id, bufnr = view.bufnr },
  })
end

--- Update separator metadata, splash, and statusline for this view.
function View:refresh()
  if not vim.api.nvim_buf_is_valid(self.bufnr) then return end
  self.transcript:set_separator_meta(meta.chunks(self))
  splash.draw(self)
  vim.cmd.redrawstatus({ bang = true })
end

--- Handle a live or replayed `otto.session.Event`.
--- @param ev otto.session.Event
--- @param event_idx? integer
--- @param replaying? boolean
function View:on_event(ev, event_idx, replaying)
  if not vim.api.nvim_buf_is_valid(self.bufnr) then return end

  if ev.type == 'delta' then
    if ev.kind == 'assistant' or (ev.kind == 'thinking' and self.layout.thinking_mode ~= 'hidden') then
      self.transcript:stream_delta(ev.kind, ev.text, self.layout:spaced(ev.kind))
    end
    self.footer:on_event(ev)
    return
  end

  if ev.type == 'status' then
    if ev.status == 'idle' then
      self.transcript:stream_clear()
      if not replaying then vim.cmd.checktime() end
    elseif ev.status == 'running' then
      self.transcript:stream_clear('thinking')
    end
    self.footer:on_event(ev)
    self:refresh()
    return
  end

  if ev.type == 'queue' then
    if not replaying and ev.restored and #ev.restored > 0 then
      local texts = {}
      for _, item in ipairs(ev.restored) do
        if item.type == 'prompt' and type(item.data) == 'table' and type(item.data.text) == 'string' then
          table.insert(texts, item.data.text)
        end
      end
      commands.take_back(self, texts)
    end
    self.footer:on_event(ev)
    return
  end

  if ev.type == 'retry' then
    self.footer:on_event(ev)
    return
  end

  if ev.type == 'state' or ev.type == 'usage' then
    if not replaying then self:refresh() end
    return
  end

  if ev.type == 'thinking' then self.transcript:stream_clear('thinking') end
  self.layout.width = util.win_text_width(self.bufnr)
  for _, op in ipairs(self.layout:add(ev, event_idx)) do
    self.transcript:apply(op)
  end
  if not replaying then self.footer:on_event(ev) end
end

--- Submit prompt input: records history, clears prompt lines, and enqueues prompt.
--- @param text string
function View:submit(text)
  local sess = self.session
  local follow_up = self.follow_up
  self.follow_up = nil

  history.add(text, uri.for_session(sess))
  history.reset(self)
  self.transcript:clear_submitted(text)

  local message = vim.trim(text)
  if message == '' then return end

  sess:prompt(message, { mode = follow_up and 'follow_up' or 'steer' })
end

--- Detach view from buffer without closing the underlying `otto.Session`.
function View:detach()
  if buffers.get(self.bufnr) ~= self then return end
  fire_autocmd('OttoViewDetach', self)
  if self.unsubscribe then self.unsubscribe() end
  splash.clear(self.bufnr)
  self.footer:close()
  self.transcript:close()
  buffers.set(self.bufnr, nil)
end

--- Detach view, close the underlying `otto.Session`, and delete the buffer.
function View:close()
  local bufnr = self.bufnr
  self:detach()
  self.session:close()
  if vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_delete(bufnr, { force = true }) end
end

--- Attach a live `otto.Session` to `bufnr`.
--- @param bufnr integer
--- @param sess otto.Session
--- @return otto.View
local function attach(bufnr, sess)
  local existing = buffers.get(bufnr)
  if existing then existing:detach() end

  local view = setmetatable({ bufnr = bufnr, session = sess }, View)
  view.layout = layout.new({ thinking = config.view.thinking })
  view.transcript = transcript.new(bufnr, function()
    splash.draw(view)
    if view.footer then view.footer:draw() end
  end)
  view.footer = footer.new(view)
  view.footer:draw()

  history.restore_draft(bufnr)
  buffers.set(bufnr, view)

  for i, ev in ipairs(sess.events) do
    view:on_event(ev, i, true)
  end

  view.unsubscribe = sess:subscribe(function(ev)
    if vim.in_fast_event() then
      local idx = #sess.events
      vim.schedule(function()
        if buffers.get(bufnr) == view then view:on_event(ev, idx, false) end
      end)
    else
      view:on_event(ev, #sess.events, false)
    end
  end)

  view:refresh()
  view.footer:update()

  if view.transcript:is_empty() then
    local input_lnum = input.row(bufnr) + 1
    for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
      if vim.api.nvim_win_get_cursor(win)[1] < input_lnum then vim.api.nvim_win_set_cursor(win, { input_lnum, 0 }) end
    end
  end

  vim.fn.prompt_setcallback(bufnr, function(text) view:submit(text) end)
  keymaps.attach(view)
  fire_autocmd('OttoViewAttach', view)
  return view
end

--- Configure prompt buffer options and attach `otto.View` (sync if live, async `session.open` if persisted).
--- @param bufnr integer
function M.load(bufnr)
  local session_uri = vim.api.nvim_buf_get_name(bufnr)
  local id, root_id = uri.parse(session_uri)
  if id == nil then return util.notify('invalid session URI: ' .. session_uri) end

  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    vim.wo[win][0].foldmethod = 'manual'
  end
  vim.bo[bufnr].buftype = 'prompt'
  vim.bo[bufnr].bufhidden = 'hide'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].filetype = 'otto'
  vim.fn.prompt_setprompt(bufnr, '')

  local live = sessions.get(id)
  if live ~= nil then
    attach(bufnr, live)
    return
  end

  util.run_task(function()
    local sess = sessions.open(id, root_id)
    util.exit_fast_event()
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    if vim.api.nvim_buf_get_name(bufnr) ~= session_uri then return end
    if buffers.get(bufnr) ~= nil then return end
    attach(bufnr, sess)
  end)
end

--- Create a new session via `session.new(opts)` and open its buffer.
--- @param opts? otto.session.Opts
--- @param on_open? fun(view: otto.View)
function M.new(opts, on_open)
  util.run_task(function()
    local sess = sessions.new(opts)
    util.exit_fast_event()
    M.open(sess)
    if on_open then
      local view = buffers.find_session(sess.id)
      if view then on_open(view) end
    end
  end)
end

--- Open a buffer for an `otto.Session` or `otto://` URI.
--- @param target otto.Session | string
function M.open(target)
  if type(target) == 'table' then
    local existing = buffers.find_session(target.id)
    if existing and vim.api.nvim_buf_is_valid(existing.bufnr) then
      vim.cmd.buffer(existing.bufnr)
      return
    end
    vim.cmd.edit(vim.fn.fnameescape(uri.for_session(target)))
    return
  end
  vim.cmd.edit(vim.fn.fnameescape(target))
end

--- Detach view on `BufUnload` (leaving the underlying `otto.Session` alive).
--- @param bufnr integer
function M.unload(bufnr)
  local view = buffers.get(bufnr)
  if view ~= nil then view:detach() end
end

--- Append `text` into the target or most recently used session buffer's input and enter insert mode.
--- @param text string
--- @param session_bufnr? integer
function M.append(text, session_bufnr)
  local function insert_and_focus(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    vim.cmd.buffer(bufnr)
    local line = vim.api.nvim_buf_get_lines(bufnr, -2, -1, false)[1] or ''
    local space = (line == '' or line:match('%s$')) and '' or ' '
    vim.api.nvim_buf_set_text(bufnr, -1, #line, -1, #line, { space .. text .. ' ' })
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(bufnr), 0 })
    vim.cmd.startinsert({ bang = true })
  end

  local recent = session_bufnr and buffers.get(session_bufnr) or buffers.recent()[1]
  if recent ~= nil then return insert_and_focus(recent.bufnr) end
  M.new(nil, function(view) insert_and_focus(view.bufnr) end)
end

--- Statuscolumn callback for `ftplugin/otto.lua`.
--- @return string
function M.statuscolumn()
  local current = buffers.get(vim.api.nvim_win_get_buf(vim.g.statusline_winid))
  return current and current.transcript:is_prompt(vim.v.lnum - 1) and '%#OttoPrompt#  ' or '  '
end

--- Statusline helper rendering session metadata for the current window's view.
--- @return string
function M.statusline()
  local current = buffers.get(vim.api.nvim_win_get_buf(vim.g.statusline_winid))
  return current and meta.statusline(current) or ''
end

return M
