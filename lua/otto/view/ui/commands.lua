--- Extensible command registry, built-in session/auth/editing commands, `<Plug>` maps, and fuzzy palette.

local auth = require('otto.auth')
local history = require('otto.view.ui.history')
local input = require('otto.view.input')
local keymaps = require('otto.view.ui.keymaps')
local llm = require('otto.llm')
local pick = require('otto.view.ui.pick')
local prompts = require('otto.view.ui.prompts')
local ui = require('otto.ui')
local util = require('otto.util')

--- @class otto.Command One of `run` or `keys`
--- @field name string
--- @field description? string
--- @field modes? string[]
--- @field run? async fun(view: otto.View, arg?: string)
--- @field keys? fun(view: otto.View): string?
--- @field palette? false
--- @field available? fun(view: otto.View): boolean

local M = {}

local registry = {} --- @type table<string, otto.Command>
local order = {} --- @type string[]
local builtins_registered = false

--- @param name string
--- @return string
function M.plug(name) return ('<Plug>(otto-%s)'):format(name) end

--- Register (or replace) a command and define its `<Plug>(otto-<name>)` mapping.
--- @param cmd otto.Command
function M.register(cmd)
  if registry[cmd.name] == nil then table.insert(order, cmd.name) end
  registry[cmd.name] = cmd
  keymaps.define_plug(cmd)
end

--- Unregister a command by name.
--- @param name string
function M.unregister(name)
  if registry[name] == nil then return end
  registry[name] = nil
  for i, existing in ipairs(order) do
    if existing == name then
      table.remove(order, i)
      break
    end
  end
end

--- @param name string
--- @return otto.Command?
function M.get(name)
  M.register_builtins()
  return registry[name]
end

--- @return otto.Command[]
function M.list()
  M.register_builtins()
  local out = {}
  for _, name in ipairs(order) do
    if registry[name] ~= nil then table.insert(out, registry[name]) end
  end
  return out
end

--- @param view otto.View
--- @return otto.Command[]
function M.available(view)
  return vim.tbl_filter(function(cmd) return cmd.available == nil or cmd.available(view) end, M.list())
end

--- Open a file target in the previous window (or current window if none).
--- @param target otto.Target
function M.open_target(target)
  if target.on_open ~= nil then return target.on_open end
  if target.path == nil then return end
  local previous = vim.fn.win_getid(vim.fn.winnr('#'))
  if previous ~= 0 and previous ~= vim.api.nvim_get_current_win() then vim.api.nvim_set_current_win(previous) end
  vim.cmd.edit(vim.fn.fnameescape(target.path))
  if target.lnum ~= nil then
    vim.api.nvim_win_set_cursor(0, { math.max(math.min(target.lnum, vim.api.nvim_buf_line_count(0)), 1), 0 })
    vim.cmd('normal! zz')
  end
end

--- Prepend restored queued prompt texts back into the view's input box.
--- @param view otto.View
--- @param texts string[]
function M.take_back(view, texts)
  if #texts == 0 or not vim.api.nvim_buf_is_valid(view.bufnr) then return end
  local out = vim.list_extend({}, texts)
  local typed = input.get(view.bufnr)
  if typed ~= '' then table.insert(out, typed) end
  input.set(view.bufnr, table.concat(out, '\n'))
end

--- Pop the newest queued `prompt` item (follow_up first, then steer) and return its text.
--- @param sess otto.Session
--- @return string?
local function pop_queued_prompt(sess)
  for _, key in ipairs({ 'follow_up', 'steer' }) do
    local list = sess.queue[key]
    for i = #list, 1, -1 do
      if list[i].type == 'prompt' then
        local text = type(list[i].data) == 'table' and list[i].data.text or ''
        local updated = vim.deepcopy(list)
        table.remove(updated, i)
        sess:set_queue({ [key] = updated })
        return text
      end
    end
  end
  return nil
end

--- @param view otto.View
--- @param backward boolean
local function jump_to_prompt(view, backward)
  local row = view.transcript:find_prompt(vim.fn.line('.') - 1, backward)
  if row ~= nil then vim.api.nvim_win_set_cursor(0, { row + 1, 0 }) end
end

--- @async
--- @param provider otto.Provider
local function run_login(provider)
  local use_oauth = provider.oauth ~= nil
  if provider.oauth and provider.env then
    local choice = ui.select({ 'OAuth', 'API key' }, { prompt = ('Authenticate %s via: '):format(provider.id) })
    if not choice then return end
    use_oauth = choice == 'OAuth'
  end

  if use_oauth then
    local step = provider.oauth:start()
    util.exit_fast_event()
    pcall(vim.ui.open, step.url)
    if step.kind == 'paste' then
      util.notify('Open in browser: ' .. step.url, vim.log.levels.INFO)
      if step.notice then util.notify(step.notice, vim.log.levels.INFO) end
      local code = ui.input({ prompt = step.prompt or ('Paste auth code/URL (%s): '):format(provider.id) })
      if not code or vim.trim(code) == '' then return end
      local cred = step.finish(vim.trim(code))
      auth.set(provider.id, cred)
    else
      local msg = step.code and ('Open %s and enter code: %s'):format(step.url, step.code) or ('Open: ' .. step.url)
      util.notify(msg, vim.log.levels.INFO)
      if step.notice then util.notify(step.notice, vim.log.levels.INFO) end
      local cred = step.finish()
      auth.set(provider.id, cred)
    end
    util.exit_fast_event()
    util.notify('logged in to ' .. provider.id, vim.log.levels.INFO)
    return
  end

  local key = ui.input({ prompt = ('API key (%s): '):format(provider.id), secret = true })
  if not key or vim.trim(key) == '' then return end
  auth.set(provider.id, { type = 'api_key', token = vim.trim(key) })
  util.notify('saved API key for ' .. provider.id, vim.log.levels.INFO)
end

--- Register all built-in commands (idempotent).
function M.register_builtins()
  if builtins_registered then return end
  builtins_registered = true

  local builtins = {
    {
      name = 'model',
      description = 'Select model',
      run = function(view, arg)
        if arg and arg ~= '' then return view.session:set_model(arg) end
        local models = llm.list_models()
        util.exit_fast_event()
        if #models == 0 then return util.notify('no models available', vim.log.levels.WARN) end
        local cur_model, cur_effort = view.session:model()
        pick.select({
          prompt = 'Model: ',
          items = models,
          fuzzy = true,
          text = function(m) return m.provider_id .. '/' .. m.id end,
          format = function(m)
            local ref = m.provider_id .. '/' .. m.id
            local is_cur = ref == cur_model
            local notes = is_cur and cur_effort and { { cur_effort, 'Comment' } } or nil
            return { { is_cur and '● ' or '  ', 'OttoStatus' }, { ref } }, notes
          end,
          on_accept = function(m)
            util.run_task(function() view.session:set_model(m.provider_id .. '/' .. m.id) end)
          end,
        })
      end,
    },
    {
      name = 'effort',
      description = 'Select thinking effort level',
      run = function(view, arg)
        local model_ref, cur_effort = view.session:model()
        if not model_ref then return util.notify('no model selected', vim.log.levels.WARN) end
        local _, model = llm.resolve_model(model_ref)
        local efforts = model.efforts or {}
        if #efforts == 0 then
          return util.notify('current model does not support effort levels', vim.log.levels.INFO)
        end
        if arg and arg ~= '' then return view.session:set_model(model_ref, arg) end
        util.exit_fast_event()
        pick.select({
          prompt = 'Effort: ',
          items = efforts,
          format = function(level) return { { level == cur_effort and '● ' or '  ', 'OttoStatus' }, { level } } end,
          on_accept = function(level)
            util.run_task(function() view.session:set_model(model_ref, level) end)
          end,
        })
      end,
    },
    {
      name = 'cycle_effort',
      description = 'Cycle thinking effort level',
      run = function(view)
        local model_ref, cur_effort = view.session:model()
        if not model_ref then return util.notify('no model selected', vim.log.levels.WARN) end
        local _, model = llm.resolve_model(model_ref)
        local efforts = model.efforts or {}
        if #efforts == 0 then
          return util.notify('current model does not support effort levels', vim.log.levels.INFO)
        end
        local idx = 0
        for i, level in ipairs(efforts) do
          if level == cur_effort then
            idx = i
            break
          end
        end
        view.session:set_model(model_ref, efforts[(idx % #efforts) + 1])
      end,
    },
    {
      name = 'compact',
      description = 'Compact conversation context',
      run = function(view, arg)
        local instructions = arg
        if instructions == nil then
          instructions = ui.input({ prompt = 'Compact instructions (optional): ' })
          if instructions == nil then return end
        end
        instructions = vim.trim(instructions)
        view.session:compact({ instructions = instructions ~= '' and instructions or nil })
      end,
    },
    {
      name = 'clear',
      description = 'Start a fresh session with the same settings',
      run = function(view)
        local sess = view.session
        local cwd = sess:cwd()
        local model, effort = sess:model()
        local system, tool_names = sess:system(), sess:tools()
        require('otto').new({
          cwd = cwd ~= '' and cwd or nil,
          name = sess:name(),
          model = model,
          effort = effort,
          system = system ~= nil and vim.deepcopy(system) or nil,
          tools = tool_names ~= nil and vim.deepcopy(tool_names) or nil,
        })
      end,
    },
    {
      name = 'rename',
      description = 'Rename session',
      run = function(view, arg)
        local name = arg
        if name == nil then
          name = ui.input({ prompt = 'Session name: ', default = view.session:name() or '' })
          if name == nil then return end
        end
        name = vim.trim(name)
        view.session:rename(name ~= '' and name or nil)
      end,
    },
    {
      name = 'new',
      description = 'Start a new session',
      run = function(_, arg) require('otto').new(arg) end,
    },
    {
      name = 'resume',
      description = 'Switch to a live or saved session',
      run = function() pick.sessions({ saved = true }) end,
    },
    {
      name = 'close',
      description = 'Close session and delete buffer',
      run = function(view) view:close() end,
    },
    {
      name = 'abort',
      description = 'Abort active turn (or background tasks when idle)',
      run = function(view) view.session:abort() end,
    },
    {
      name = 'login',
      description = 'Authenticate with a provider',
      run = function(_, arg)
        local eligible = vim.tbl_filter(function(p) return p.oauth ~= nil or p.env ~= nil end, llm.list())
        if #eligible == 0 then return util.notify('no providers support login', vim.log.levels.WARN) end
        local target
        if arg and arg ~= '' then
          target = llm.get(arg)
          if not target then return util.notify('unknown provider: ' .. arg) end
        else
          target = ui.select(eligible, {
            prompt = 'Login provider: ',
            format_item = function(p) return p.name and ('%s (%s)'):format(p.id, p.name) or p.id end,
          })
          if not target then return end
        end
        run_login(target)
      end,
    },
    {
      name = 'logout',
      description = 'Remove stored credentials for a provider',
      run = function(_, arg)
        local providers_list = llm.list()
        local target_id = arg
        if not target_id or target_id == '' then
          local picked = ui.select(providers_list, {
            prompt = 'Logout provider: ',
            format_item = function(p) return p.name and ('%s (%s)'):format(p.id, p.name) or p.id end,
          })
          if not picked then return end
          target_id = picked.id
        end
        auth.delete(target_id)
        util.notify('logged out of ' .. target_id, vim.log.levels.INFO)
      end,
    },
    {
      name = 'prompts',
      description = 'Jump to a prompt in the session',
      run = function(view) prompts.pick(view) end,
    },
    {
      name = 'history',
      description = 'Pick a prompt from history of this folder',
      modes = { 'n', 'i' },
      run = function(view) history.pick(view) end,
    },
    {
      name = 'history_all',
      description = 'Pick a prompt from history of every folder',
      run = function(view) history.pick(view, { all = true }) end,
    },
    {
      name = 'open',
      description = 'Open target under cursor, or submit',
      keys = function(view)
        local target = view.transcript:target_at(vim.fn.line('.') - 1)
        if target == nil then return 'A<CR><Esc>' end
        vim.schedule(function()
          if target.on_open ~= nil then
            target.on_open(view)
          else
            M.open_target(target)
          end
        end)
        return ''
      end,
    },
    {
      name = 'submit',
      description = 'Submit prompt (steers while active)',
      modes = { 'n', 'i' },
      keys = function() return vim.fn.mode() == 'i' and '<CR>' or 'A<CR><Esc>' end,
    },
    {
      name = 'follow_up',
      description = 'Submit prompt as follow-up',
      modes = { 'i' },
      keys = function(view)
        view.follow_up = true
        return '<CR>'
      end,
    },
    {
      name = 'newline',
      description = 'Insert newline in prompt',
      modes = { 'i' },
      keys = function() return '<S-CR>' end,
    },
    {
      name = 'delete_word',
      description = 'Delete previous word in prompt',
      modes = { 'i' },
      keys = function() return '<C-S-w>' end,
    },
    {
      name = 'next_prompt',
      description = 'Jump to next prompt',
      palette = false,
      run = function(view) jump_to_prompt(view, false) end,
    },
    {
      name = 'previous_prompt',
      description = 'Jump to previous prompt',
      palette = false,
      run = function(view) jump_to_prompt(view, true) end,
    },
    {
      name = 'history_older',
      description = 'Take back newest queued prompt, or recall older prompt',
      modes = { 'n', 'i' },
      palette = false,
      run = function(view)
        local count = vim.v.count1
        local text = pop_queued_prompt(view.session)
        if text ~= nil then return M.take_back(view, { text }) end
        history.step(view, count)
      end,
    },
    {
      name = 'history_newer',
      description = 'Recall newer prompt in history',
      modes = { 'n', 'i' },
      palette = false,
      run = function(view) history.step(view, -vim.v.count1) end,
    },
    {
      name = 'commands',
      description = 'Open command palette',
      modes = { 'n', 'i' },
      palette = false,
      run = function(view) M.palette(view) end,
    },
  }

  for _, cmd in ipairs(builtins) do
    M.register(cmd)
  end
end

--- Resolve a config keymap entry into a `mode -> command_name` map.
--- @param value otto.Keymap
--- @param lhs? string
--- @return table<string, string>
function M.by_mode(value, lhs)
  if type(value) == 'string' then
    local command = M.get(value)
    local localleader = lhs ~= nil and lhs:lower():find('<localleader>', 1, true) ~= nil
    local by_mode = {}
    for _, mode in ipairs(command and command.modes or { 'n' }) do
      if not (localleader and mode == 'i') then by_mode[mode] = value end
    end
    return by_mode
  end
  local by_mode = {}
  for mode, name in pairs(type(value) == 'table' and value or {}) do
    if name then by_mode[mode] = name end
  end
  return by_mode
end

--- Run a command by name (async `run` in detached task, or returns `expr` keys string).
--- @param view otto.View
--- @param name string
--- @param arg? string
--- @return string?
function M.run(view, name, arg)
  local command = M.get(name)
  if command == nil then
    util.notify('unknown command: ' .. name)
    return nil
  end
  if command.available ~= nil and not command.available(view) then return nil end
  if command.keys ~= nil then return command.keys(view) or '' end
  if command.run ~= nil then util.run_task(function() command.run(view, arg) end) end
  return nil
end

--- Open the fuzzy command palette for `view`.
--- @param view otto.View
function M.palette(view)
  local items = vim.tbl_filter(function(cmd) return cmd.palette ~= false and cmd.keys == nil end, M.available(view))
  pick.select({
    prompt = 'Command: ',
    items = items,
    fuzzy = true,
    text = function(cmd) return cmd.name .. ' ' .. (cmd.description or '') end,
    format = function(cmd)
      return { { cmd.name, 'OttoToolName' } }, cmd.description and { { cmd.description, 'Comment' } } or nil
    end,
    on_accept = function(cmd) M.run(view, cmd.name) end,
  })
end

return M
