--- `:Otto` command, highlight links, `otto://*` `BufReadCmd`, scroll tracking, and `VimLeavePre` cleanup.

if vim.g.loaded_otto then return end
vim.g.loaded_otto = true

local group = vim.api.nvim_create_augroup('otto', {})

local LINKS = {
  OttoPrompt = 'QuickFixLine',
  OttoSeparator = 'NonText',
  OttoThinking = 'OttoToolArg',
  OttoThinkingPreview = 'OttoToolArg',
  OttoToolName = { bold = true },
  OttoToolArg = 'String',
  OttoToolDetail = 'NonText',
  OttoToolFailed = 'DiagnosticError',
  OttoToolSummary = 'Normal',
  OttoPath = 'Normal',
  OttoLineNumber = 'LineNr',
  OttoTableHeader = '@markup.strong',
  OttoTableRule = 'NonText',
  OttoTableNumber = 'Number',
  OttoTablePositive = 'Added',
  OttoTableNegative = 'Removed',
  OttoTableEmpty = 'Comment',
  OttoStatus = 'Normal',
  OttoStatusTime = 'NonText',
  OttoStatusDone = 'NonText',
  OttoQueued = 'NonText',
  OttoWinbarIcon = 'Function',
  OttoWinbarLabel = 'LineNr',
  OttoWinbarSeparator = 'NonText',
  OttoContextWarn = 'DiagnosticWarn',
  OttoContextError = 'DiagnosticError',
  OttoSplashHeading = { bold = true },
  OttoSplashKey = 'Function',
  OttoSplashLabel = 'NonText',
  OttoSplashText = 'NonText',
}

local function apply_links()
  for name, target in pairs(LINKS) do
    local opts = type(target) == 'string' and { link = target } or vim.deepcopy(target)
    opts.default = true
    vim.api.nvim_set_hl(0, name, opts)
  end
end
apply_links()
vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = apply_links })

vim.api.nvim_create_autocmd('BufReadCmd', {
  group = group,
  pattern = 'otto://*',
  callback = function(ev) require('otto.view').load(ev.buf) end,
})

vim.api.nvim_create_autocmd({ 'WinResized', 'WinScrolled' }, {
  group = group,
  callback = function()
    local buffers = package.loaded['otto.view.buffers']
    if not buffers then return end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if buffers.get(vim.api.nvim_win_get_buf(win)) ~= nil then require('otto.view.ui.scroll').scrolled(win) end
    end
  end,
})

vim.api.nvim_create_autocmd('VimLeavePre', {
  group = group,
  callback = function()
    local buffers = package.loaded['otto.view.buffers']
    if buffers and #buffers.bufnrs() > 0 then require('otto.view.ui.history').save_drafts(buffers.bufnrs()) end
    local sessions = package.loaded['otto.session']
    if sessions then
      for _, sess in ipairs(sessions.list()) do
        sess:close()
      end
    end
  end,
})

--- Synchronously list persisted session IDs for `:Otto resume` tab completion.
--- @return string[]
local function complete_session_ids()
  local ids, seen = {}, {}
  local sessions = package.loaded['otto.session']
  if sessions then
    for _, sess in ipairs(sessions.list()) do
      if not seen[sess.id] then
        seen[sess.id] = true
        table.insert(ids, sess.id)
      end
    end
  end
  local store = require('otto.store')
  local root = store.root()
  if vim.uv.fs_stat(root) then
    for name, kind in vim.fs.dir(root) do
      if kind == 'directory' and not seen[name] and vim.uv.fs_stat(store.path(name)) then
        seen[name] = true
        table.insert(ids, name)
      end
    end
  end
  table.sort(ids, function(a, b) return a > b end)
  return ids
end

--- @type table<string, fun(arg?: string, cmd: vim.api.keyset.create_user_command.command_args)>
local subcommands = {
  pick = function() require('otto.view.ui.pick').sessions() end,
  new = function(arg) require('otto').new(arg) end,
  send = function(_, cmd) require('otto').send(cmd.line1, cmd.line2) end,
  resume = function(id)
    if id == nil then return require('otto.view.ui.pick').sessions({ saved = true }) end
    local uri = require('otto.view.uri')
    require('otto').open(vim.startswith(id, 'otto://') and id or uri.format(id))
  end,
}

vim.api.nvim_create_user_command('Otto', function(cmd)
  local name = cmd.fargs[1] or 'pick'
  local arg = table.concat(cmd.fargs, ' ', 2)
  arg = arg ~= '' and arg or nil

  local subcommand = subcommands[name]
  if subcommand ~= nil then return subcommand(arg, cmd) end

  local buffers = require('otto.view.buffers')
  local view = buffers.current()
  local commands = view and require('otto.view.ui.commands') or nil
  if commands and commands.get(name) ~= nil then
    local keys = commands.run(view, name, arg)
    if keys and keys ~= '' then vim.api.nvim_feedkeys(vim.keycode(keys), 'n', false) end
    return
  end

  require('otto.util').notify('unknown subcommand: ' .. name)
end, {
  nargs = '*',
  range = true,
  complete = function(lead, line)
    local words = vim.split(line, '%s+')
    if #words <= 2 then
      local names = vim.tbl_keys(subcommands)
      local buffers = package.loaded['otto.view.buffers']
      local view = buffers and buffers.current() or nil
      if view ~= nil then
        local commands = require('otto.view.ui.commands')
        for _, command in ipairs(commands.available(view)) do
          if subcommands[command.name] == nil and command.palette ~= false then table.insert(names, command.name) end
        end
      end
      table.sort(names)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, names)
    end
    if words[2] ~= 'resume' then return {} end
    local ids = complete_session_ids()
    return lead == '' and ids or vim.fn.matchfuzzy(ids, lead)
  end,
})
