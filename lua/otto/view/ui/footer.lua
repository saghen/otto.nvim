--- Extensible `virt_lines` footer above the input separator (running calls, live bash preview, status, retries, queue).

local highlight = require('otto.view.render.highlight')
local input = require('otto.view.input')
local scroll = require('otto.view.ui.scroll')
local tool = require('otto.view.render.tool')
local util = require('otto.util')

local ns = vim.api.nvim_create_namespace('otto.footer')
local SLOW_TOOL_MS = 3000
local LIVE_OUTPUT_LINES = 6
local LIVE_OUTPUT_MAX_CHARS = 4096
local LIVE_DRAW_DEBOUNCE_MS = 60

local STATUS_LABELS = {
  thinking = 'thinking',
  running = 'running',
  compacting = 'compacting',
  waiting = 'waiting',
}

--- @class otto.FooterSection
--- @field priority? integer Ascending render order (default 50)
--- @field spaced? boolean Blank line before section when prior lines exist (default true)
--- @field render fun(view: otto.View, now: integer): otto.Chunks[]?

--- @class otto.Footer
--- @field view otto.View
--- @field bufnr integer
--- @field session otto.Session
--- @field layout otto.Layout
--- @field call_started_at table<string, integer>
--- @field status_since? integer
--- @field turn_since? integer
--- @field retry? { attempt: integer, max: integer, delay_ms: integer, kind?: string }
--- @field live_output table<string, string>
--- @field private _timer? uv.uv_timer_t
--- @field private _output_timer? uv.uv_timer_t
local Footer = {}
Footer.__index = Footer

local M = {}

local sections = {} --- @type table<string, { name: string, priority: integer, spaced: boolean, render: fun(view: otto.View, now: integer): otto.Chunks[]? }>
local builtins_registered = false

--- Register (or replace) a footer section.
--- @param name string
--- @param spec otto.FooterSection
function M.register(name, spec)
  sections[name] = {
    name = name,
    priority = spec.priority or 50,
    spaced = spec.spaced ~= false,
    render = spec.render,
  }
end

--- Unregister a footer section.
--- @param name string
function M.unregister(name) sections[name] = nil end

--- Strip ANSI escape sequences and resolve carriage-return (`\r`) line overwrites.
--- @param raw string
--- @return string[]
local function sanitize_output_lines(raw)
  local stripped = raw:gsub('\27%[[%d;?]*[ -/]*[@-~]', ''):gsub('\27%][^\7\27]*[\7\27]\\?', '')
  local out = {}
  for _, line in ipairs(vim.split(stripped, '\n', { plain = true })) do
    local last_cr = line:match('.*\r(.*)$')
    local resolved = util.trim_end(last_cr or line)
    if resolved ~= '' then table.insert(out, resolved) end
  end
  if #out > LIVE_OUTPUT_LINES then return vim.list_slice(out, #out - LIVE_OUTPUT_LINES + 1, #out) end
  return out
end

--- Convert `otto.Chunks` (with optional inline `filetype` treesitter highlighting) into virtual-line chunks.
--- @param chunks otto.Chunks
--- @return otto.Chunks
local function chunks_to_virt_line(chunks)
  local line = {}
  for _, chunk in ipairs(chunks) do
    if chunk.filetype ~= nil then
      vim.list_extend(line, highlight.chunks(chunk[1], chunk.filetype))
    else
      table.insert(line, { chunk[1], chunk[2] })
    end
  end
  return line
end

--- Format one `otto.session.QueueItem` into display lines.
--- @param item otto.session.QueueItem
--- @param follow_up boolean
--- @return otto.Chunks[]
local function format_queue_item(item, follow_up)
  if item.type == 'wake' then return {} end
  local lines = {}
  local tag = follow_up and '  follow-up' or ''
  if item.type == 'prompt' then
    local text = type(item.data) == 'table' and type(item.data.text) == 'string' and item.data.text or ''
    for i, line in ipairs(vim.split(text, '\n', { plain = true })) do
      table.insert(lines, { { line, 'OttoQueued' }, i == 1 and tag ~= '' and { tag, 'OttoQueued' } or nil })
    end
  elseif item.type == 'compact' then
    local inst = type(item.data) == 'table' and type(item.data.instructions) == 'string' and item.data.instructions
    local label = inst and inst ~= '' and ('[compact: %s]'):format(inst) or '[compact]'
    table.insert(lines, { { label, 'OttoQueued' }, tag ~= '' and { tag, 'OttoQueued' } or nil })
  else
    local label = type(item.data) == 'table' and type(item.data.label) == 'string' and item.data.label
      or ('[%s]'):format(tostring(item.type))
    table.insert(lines, { { label, 'OttoQueued' }, tag ~= '' and { tag, 'OttoQueued' } or nil })
  end
  return lines
end

--- Register built-in footer sections (`running_calls`, `status`, `background_calls`, `queue`).
function M.register_builtins()
  if builtins_registered then return end
  builtins_registered = true

  M.register('running_calls', {
    priority = 10,
    spaced = false,
    render = function(view, now)
      local footer = view.footer
      local lines = {} --- @type otto.Chunks[]

      local started = {}
      for _, running in ipairs(view.session:running_calls()) do
        started[running.id] = footer.call_started_at[running.id] or now
        local line = chunks_to_virt_line(tool.header(running))
        local elapsed = now - started[running.id]
        if elapsed >= SLOW_TOOL_MS then
          table.insert(line, { '  ' .. util.format_duration_ms(elapsed), 'OttoStatusTime' })
        end
        table.insert(lines, line)
        local live = footer.live_output[running.id]
        if live and live ~= '' then
          for _, preview_line in ipairs(sanitize_output_lines(live)) do
            table.insert(lines, { { '  ' .. preview_line, 'OttoToolDetail' } })
          end
        end
      end
      footer.call_started_at = started

      if #lines > 0 and view.layout:spaced('tool') then table.insert(lines, 1, {}) end
      return lines
    end,
  })

  M.register('background_calls', {
    priority = 25,
    render = function(view)
      local tasks = view.session.background_tasks
      if tasks == nil or next(tasks) == nil then return {} end
      local calls = {}
      for id in pairs(tasks) do
        local call = view.layout.calls[id]
        if call ~= nil then table.insert(calls, call) end
      end
      if #calls == 0 then return {} end
      table.sort(calls, function(a, b) return (a.seq or 0) < (b.seq or 0) end)

      local epoch_now = util.epoch_ms()
      local lines = {} --- @type otto.Chunks[]
      for _, call in ipairs(calls) do
        local line = chunks_to_virt_line(tool.header(call))
        table.insert(line, { '  background', 'OttoToolDetail' })
        if type(call.at) == 'number' then
          table.insert(line, { '  ' .. util.format_duration_ms(epoch_now - call.at), 'OttoStatusTime' })
        end
        table.insert(lines, line)
      end
      return lines
    end,
  })

  M.register('queue', {
    priority = 30,
    render = function(view)
      local q = view.session.queue
      local lines = {} --- @type otto.Chunks[]
      for _, item in ipairs(q.steer) do
        vim.list_extend(lines, format_queue_item(item, false))
      end
      for _, item in ipairs(q.follow_up) do
        vim.list_extend(lines, format_queue_item(item, true))
      end
      return lines
    end,
  })
end

--- @param view otto.View
--- @return otto.Footer
function M.new(view)
  M.register_builtins()
  local status = view.session.status
  local now = vim.uv.now()
  local is_turn_status = status == 'thinking' or status == 'running'
  return setmetatable({
    view = view,
    bufnr = view.bufnr,
    session = view.session,
    layout = view.layout,
    call_started_at = {},
    status_since = status ~= 'idle' and now or nil,
    turn_since = is_turn_status and (view.session.turn_started_at or now) or nil,
    retry = nil,
    live_output = {},
  }, Footer)
end

--- @return boolean
function Footer:_is_active()
  return self.session.status ~= 'idle'
    or self.retry ~= nil
    or #self.session:running_calls() > 0
    or (self.session.background_tasks ~= nil and next(self.session.background_tasks) ~= nil)
end

--- @param timer? uv.uv_timer_t
local function close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- @param now integer
--- @return otto.Chunks?
function Footer:_status_chunks(now)
  if self.retry ~= nil then
    local r = self.retry
    local delay = util.format_duration_ms(r.delay_ms or 0)
    local detail = (' (%d/%d) in %s%s'):format(r.attempt, r.max, delay, r.kind and (' · ' .. r.kind) or '')
    return { { 'retrying', 'OttoStatus' }, { detail, 'OttoStatusTime' } }
  end
  local status = self.session.status
  local label = STATUS_LABELS[status]
  if label == nil then return nil end
  local is_turn_status = status == 'thinking' or status == 'running'
  local since = is_turn_status and (self.session.turn_started_at or self.turn_since) or self.status_since or now
  local elapsed = util.format_duration_ms(now - since)
  return { { label, 'OttoStatus' }, { ' ' .. elapsed, 'OttoStatusTime' } }
end

function Footer:_sync_timer()
  local active = self:_is_active()
  if active and self._timer == nil then
    local timer = vim.uv.new_timer()
    if timer then
      self._timer = timer
      timer:start(
        1000,
        1000,
        vim.schedule_wrap(function()
          if vim.api.nvim_buf_is_loaded(self.bufnr) then self:draw() end
        end)
      )
    end
  elseif not active then
    close_timer(self._timer)
    self._timer = nil
  end
end

function Footer:_schedule_draw()
  if self._output_timer ~= nil then return end
  local timer = vim.uv.new_timer()
  if not timer then return self:draw() end
  self._output_timer = timer
  timer:start(
    LIVE_DRAW_DEBOUNCE_MS,
    0,
    vim.schedule_wrap(function()
      close_timer(self._output_timer)
      self._output_timer = nil
      if vim.api.nvim_buf_is_loaded(self.bufnr) then self:draw() end
    end)
  )
end

--- Handle an incoming `otto.session.Event` affecting footer state.
--- @param ev table
function Footer:on_event(ev)
  if ev.type == 'status' then
    local now = vim.uv.now()
    if ev.status == 'idle' then
      self.status_since = nil
      self.turn_since = nil
      self.retry = nil
      self.live_output = {}
    elseif ev.status == 'waiting' then
      self.status_since = now
      self.turn_since = nil
    elseif ev.status == 'compacting' then
      self.status_since = now
    else
      self.status_since = now
      if self.turn_since == nil then self.turn_since = self.session.turn_started_at or now end
    end
    self:update()
  elseif ev.type == 'retry' then
    self.retry = {
      attempt = ev.attempt,
      max = ev.max,
      delay_ms = ev.delay_ms,
      kind = type(ev.err) == 'table' and ev.err.kind or nil,
    }
    self:update()
  elseif ev.type == 'delta' and ev.kind == 'tool_result' then
    local buf = (self.live_output[ev.id] or '') .. ev.text
    if #buf > LIVE_OUTPUT_MAX_CHARS then buf = buf:sub(-LIVE_OUTPUT_MAX_CHARS) end
    self.live_output[ev.id] = buf
    self:_schedule_draw()
  elseif ev.type == 'delta' then
    if self.retry ~= nil then
      self.retry = nil
      self:update()
    end
  elseif ev.type == 'tool_call' then
    self.retry = nil
    self:update()
  elseif ev.type == 'tool_result' then
    self.live_output[ev.id] = nil
    self:update()
  elseif ev.type == 'queue' then
    self:draw()
  elseif ev.type == 'turn_end' then
    self.turn_since = nil
    if self.retry ~= nil then
      self.retry = nil
      self:update()
    end
  elseif ev.type == 'error' or ev.type == 'assistant' then
    if self.retry ~= nil then
      self.retry = nil
      self:update()
    end
  end
end

--- Redraw all registered footer sections above the separator.
function Footer:draw()
  local bufnr = self.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  local row = input.row(bufnr)
  local sep_row = math.max(row - 1, 0)
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)

  local ordered = vim.tbl_values(sections)
  table.sort(
    ordered,
    function(a, b) return a.priority < b.priority or (a.priority == b.priority and a.name < b.name) end
  )

  local now = vim.uv.now()
  local status_chunks = self:_status_chunks(now)
  self.view.transcript:set_separator_status(status_chunks)
  local lines = {} --- @type otto.Chunks[]
  for _, sec in ipairs(ordered) do
    local ok, rendered = pcall(sec.render, self.view, now)
    if ok and type(rendered) == 'table' and #rendered > 0 then
      if sec.spaced and (#lines > 0 or sep_row > 0) then table.insert(lines, {}) end
      vim.list_extend(lines, rendered)
    end
  end

  if status_chunks ~= nil and (sep_row > 0 or #lines > 0) then table.insert(lines, {}) end

  if #lines > 0 then
    if sep_row == 0 and #lines[1] == 0 then table.remove(lines, 1) end
    vim.api.nvim_buf_set_extmark(bufnr, ns, sep_row, 0, { virt_lines = lines, virt_lines_above = true })
  end
  scroll.follow(bufnr)
end

--- Sync timer state and redraw immediately.
function Footer:update()
  self:_sync_timer()
  self:draw()
end

--- Stop timers and clear footer extmarks.
function Footer:close()
  close_timer(self._timer)
  close_timer(self._output_timer)
  self._timer, self._output_timer = nil, nil
  self.view.transcript:set_separator_status(nil)
  if vim.api.nvim_buf_is_valid(self.bufnr) then vim.api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1) end
end

return M
