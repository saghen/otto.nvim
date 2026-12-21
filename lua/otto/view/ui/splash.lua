--- Man-page-inspired fresh-session splash rendered as `virt_lines_above` on the row-0 separator.

local commands = require('otto.view.ui.commands')
local config = require('otto.config')
local tools = require('otto.tools')
local util = require('otto.util')

local ns = vim.api.nvim_create_namespace('otto.splash')

local M = {}

--- @param val unknown
--- @return string
local function format_leader(val)
  if type(val) ~= 'string' or val == '' then return '\\' end
  if val == ' ' then return '<Space>' end
  return val
end

--- Expand `<LocalLeader>` and `<Leader>` in `lhs` using the user's configured leader globals.
--- @param lhs string
--- @return string
function M.format_lhs(lhs)
  return (
    lhs:gsub('<[^<>]+>', function(key)
      local lower = key:lower()
      if lower == '<localleader>' then return format_leader(vim.g.maplocalleader) end
      if lower == '<leader>' then return format_leader(vim.g.mapleader) end
      return key
    end)
  )
end

--- Build a deterministic `command_name -> formatted_lhs` lookup from `config.view.keymaps`.
--- @return table<string, string>
local function configured_keys()
  local maps = config.view.keymaps
  if type(maps) ~= 'table' then return {} end

  commands.register_builtins()
  local candidates = {} --- @type table<string, string[]>
  for lhs, value in pairs(maps) do
    if type(lhs) == 'string' then
      local formatted = M.format_lhs(lhs)
      for _, name in pairs(commands.by_mode(value, lhs)) do
        candidates[name] = candidates[name] or {}
        if not vim.tbl_contains(candidates[name], formatted) then table.insert(candidates[name], formatted) end
      end
    end
  end

  local out = {} --- @type table<string, string>
  for name, list in pairs(candidates) do
    table.sort(list, function(a, b) return #a < #b or (#a == #b and a < b) end)
    out[name] = list[1]
  end
  return out
end

--- Format a pair of related keys compactly (e.g. `<M-p>` + `<M-n>` -> `<M-p/n>`).
--- @param first? string
--- @param second? string
--- @return string?
local function format_pair(first, second)
  if first == nil and second == nil then return nil end
  if first == nil then return second end
  if second == nil or first == second then return first end
  local p1, c1 = first:match('^(<.-%-)([^%-<>]+)>$')
  local p2, c2 = second:match('^(<.-%-)([^%-<>]+)>$')
  if p1 and p1 == p2 then return ('%s%s/%s>'):format(p1, c1, c2) end
  return ('%s / %s'):format(first, second)
end

--- @param text string
--- @param width integer
--- @return string
local function pad_right(text, width)
  local w = vim.fn.strdisplaywidth(text)
  if w >= width then return text end
  return text .. (' '):rep(width - w)
end

--- @param rows { key: string, desc: string }[]
--- @return integer key_w
--- @return integer desc_w
local function column_widths(rows)
  local key_w, desc_w = 0, 0
  for _, row in ipairs(rows) do
    key_w = math.max(key_w, vim.fn.strdisplaywidth(row.key))
    desc_w = math.max(desc_w, vim.fn.strdisplaywidth(row.desc))
  end
  return key_w, desc_w
end

--- @param view otto.View
--- @return otto.Chunks[]
function M.build(view)
  local lines = {} --- @type otto.Chunks[]
  local keys = configured_keys()
  local max_width = util.win_text_width(view.bufnr)

  table.insert(lines, {
    { 'otto', 'OttoSplashHeading' },
    { ' — ', 'OttoSplashLabel' },
    { 'hyperextensible coding agent for Neovim', 'OttoSplashText' },
  })

  -- KEYMAPS
  local left, right = {}, {} --- @type { key: string, desc: string }[], { key: string, desc: string }[]
  local function add(col, key, desc)
    if key ~= nil and key ~= '' then table.insert(col, { key = key, desc = desc }) end
  end

  add(left, keys.submit, 'submit / steer')
  add(left, keys.follow_up, 'queue follow-up')
  if keys.newline and keys.open and keys.newline == keys.open then
    add(left, keys.newline, 'newline / open target')
  else
    add(left, keys.newline, 'insert newline')
    add(left, keys.open, 'open target')
  end
  add(left, keys.cycle_effort, 'cycle effort')
  add(left, format_pair(keys.history_older, keys.history_newer), 'recall / take back')
  add(left, format_pair(keys.next_prompt, keys.previous_prompt), 'jump prompts')
  add(left, keys.commands, 'command palette')

  add(right, keys.model, 'switch model')
  add(right, keys.effort, 'select effort')
  add(right, keys.resume, 'resume session')
  add(right, keys.new, 'new session')
  add(right, keys.compact, 'compact context')
  add(right, keys.clear, 'clear session')
  add(right, keys.abort, 'abort turn')
  add(right, keys.history, 'prompt history')

  if #left > 0 or #right > 0 then
    table.insert(lines, {})
    table.insert(lines, { { 'KEYMAPS', 'OttoSplashHeading' } })

    local lk_w, ld_w = column_widths(left)
    local rk_w, rd_w = column_widths(right)
    local left_key_col = math.max(lk_w + 2, 9)
    local left_desc_col = ld_w + 3
    local right_key_col = math.max(rk_w + 2, 4)
    local two_col_width = 2 + left_key_col + left_desc_col + right_key_col + rd_w
    local stacked = #left > 0 and #right > 0 and max_width ~= nil and two_col_width > max_width

    if stacked then
      local key_col = math.max(lk_w, rk_w) + 2
      for _, row in ipairs(vim.list_extend(vim.list_extend({}, left), right)) do
        table.insert(lines, {
          { '  ' .. pad_right(row.key, key_col), 'OttoSplashKey' },
          { row.desc, 'OttoSplashText' },
        })
      end
    else
      local count = math.max(#left, #right)
      for i = 1, count do
        local l, r = left[i], right[i]
        local chunks = { { '  ', 'Normal' } }
        if l then
          table.insert(chunks, { pad_right(l.key, left_key_col), 'OttoSplashKey' })
          if r then
            table.insert(chunks, { pad_right(l.desc, left_desc_col), 'OttoSplashText' })
          else
            table.insert(chunks, { l.desc, 'OttoSplashText' })
          end
        elseif r then
          table.insert(chunks, { (' '):rep(left_key_col + left_desc_col), 'Normal' })
        end
        if r then
          table.insert(chunks, { pad_right(r.key, right_key_col), 'OttoSplashKey' })
          table.insert(chunks, { r.desc, 'OttoSplashText' })
        end
        table.insert(lines, chunks)
      end
    end
  end

  -- COMMANDS
  local cmd_rows = {
    { key = ':Otto [pick|new|resume]', desc = 'manage sessions from any buffer' },
    { key = ":'<,'>Otto send", desc = 'send visual selection to session' },
    { key = ':Otto <command>', desc = 'run action (login, rename, ...)' },
  }
  local cmd_key_w = column_widths(cmd_rows)
  local cmd_col = math.max(cmd_key_w + 2, 25)
  table.insert(lines, {})
  table.insert(lines, { { 'COMMANDS', 'OttoSplashHeading' } })
  for _, row in ipairs(cmd_rows) do
    table.insert(lines, {
      { '  ' .. pad_right(row.key, cmd_col), 'OttoSplashKey' },
      { row.desc, 'OttoSplashText' },
    })
  end

  -- ENVIRONMENT
  local env_rows = {} --- @type { label: string, chunks: otto.Chunks }[]
  local cwd = view.session:cwd()
  if cwd and cwd ~= '' then
    table.insert(env_rows, {
      label = 'cwd',
      chunks = { { vim.fn.fnamemodify(cwd, ':~'), 'OttoSplashText' } },
    })
  end

  local tool_names = view.session:tools()
  if tool_names == nil then tool_names = vim.tbl_map(function(t) return t.name end, tools.list()) end
  if #tool_names > 0 then
    table.insert(env_rows, {
      label = 'tools',
      chunks = { { table.concat(tool_names, ', '), 'OttoSplashText' } },
    })
  end

  local model_ref = view.session:model()
  if not model_ref then
    local hint = {
      { 'none (run ', 'OttoSplashText' },
      { ':Otto login', 'OttoSplashKey' },
    }
    if keys.model then
      table.insert(hint, { ' or ', 'OttoSplashText' })
      table.insert(hint, { keys.model, 'OttoSplashKey' })
    end
    table.insert(hint, { ')', 'OttoSplashText' })
    table.insert(env_rows, { label = 'model', chunks = hint })
  end

  if #env_rows > 0 then
    local label_w = 0
    for _, row in ipairs(env_rows) do
      label_w = math.max(label_w, vim.fn.strdisplaywidth(row.label))
    end
    local label_col = math.max(label_w + 2, 10)
    table.insert(lines, {})
    table.insert(lines, { { 'ENVIRONMENT', 'OttoSplashHeading' } })
    for _, row in ipairs(env_rows) do
      local chunks = { { '  ' .. pad_right(row.label, label_col), 'OttoSplashLabel' } }
      vim.list_extend(chunks, row.chunks)
      table.insert(lines, chunks)
    end
  end

  table.insert(lines, {})
  return lines
end

--- Clear any rendered splash extmarks on `bufnr`.
--- @param bufnr integer
function M.clear(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1) end
end

--- Render the splash above the row-0 separator when the transcript is empty and `config.view.splash` is enabled.
--- @param view otto.View
function M.draw(view)
  local bufnr = view.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then return end
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  if config.view.splash == false or not view.transcript:is_empty() then return end

  local sep_row = view.transcript:separator_row() or 0
  vim.api.nvim_buf_set_extmark(bufnr, ns, sep_row, 0, {
    virt_lines = M.build(view),
    virt_lines_above = true,
  })
end

return M
