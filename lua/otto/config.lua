--- Runtime configuration for otto harness and view.

--- Command name, `false` to disable, or mode -> command map (e.g. `{ n = 'open', i = 'newline' }`).
--- @alias otto.Keymap string | false | table<string, string | false>

--- @class otto.config.Compact
--- @field model? string
--- @field max_tokens? integer
--- @field keep_tokens integer
--- @field reserve_tokens? integer

--- @class otto.config.View
--- @field thinking 'collapsed' | 'expanded' | 'hidden'
--- @field splash boolean
--- @field keymaps table<string, otto.Keymap> | false

--- @class otto.Config
--- @field model? string
--- @field effort? string
--- @field providers table<string, table>
--- @field compact otto.config.Compact
--- @field view otto.config.View

local DEFAULT_KEYMAPS = {
  ['<CR>'] = { n = 'open', i = 'newline' },
  ['<C-s>'] = 'submit',
  ['<M-CR>'] = 'follow_up',
  ['<C-w>'] = 'delete_word',
  [']]'] = 'next_prompt',
  ['[['] = 'previous_prompt',
  ['<M-p>'] = 'history_older',
  ['<M-n>'] = 'history_newer',
  ['<M-r>'] = 'history',
  ['<S-Tab>'] = 'cycle_effort',
  ['<localleader><localleader>'] = 'commands',
  ['<localleader>m'] = 'model',
  ['<localleader>e'] = 'effort',
  ['<localleader>c'] = 'compact',
  ['<localleader>C'] = 'clear',
  ['<localleader>A'] = 'abort',
  ['<localleader>n'] = 'new',
  ['<localleader>s'] = 'resume',
  ['<localleader>r'] = 'rename',
  ['<localleader>h'] = 'history',
  ['<localleader>H'] = 'history_all',
  ['<localleader>p'] = 'prompts',
}

--- Normalize key notation (e.g. `<c-s>` -> `<C-S>`) while preserving `<Leader>` / `<LocalLeader>`.
--- @param lhs string
--- @return string
local function normalize_lhs(lhs)
  return (
    lhs:gsub('<[^<>]+>', function(key)
      local lower = key:lower()
      if lower == '<leader>' then return '<Leader>' end
      if lower == '<localleader>' then return '<LocalLeader>' end
      return vim.fn.keytrans(vim.keycode(key))
    end)
  )
end

--- @param maps table<string, otto.Keymap>
--- @return table<string, otto.Keymap>
local function normalize_keymaps(maps)
  local normalized = {}
  for lhs, value in pairs(maps) do
    normalized[type(lhs) == 'string' and normalize_lhs(lhs) or lhs] = value
  end
  return normalized
end

--- @type otto.Config
local DEFAULTS = {
  model = nil,
  effort = nil,
  providers = {},
  compact = {
    model = nil,
    max_tokens = nil,
    keep_tokens = 20000,
    reserve_tokens = nil,
  },
  view = {
    thinking = 'collapsed',
    splash = true,
    keymaps = normalize_keymaps(DEFAULT_KEYMAPS),
  },
}

local M = vim.deepcopy(DEFAULTS)

--- Reset or apply configuration overrides.
--- @param opts? table
function M.setup(opts)
  opts = opts and vim.deepcopy(opts) or {}
  if type(opts.view) == 'table' and type(opts.view.keymaps) == 'table' then
    opts.view.keymaps = normalize_keymaps(opts.view.keymaps)
  end
  local merged = vim.tbl_deep_extend('force', vim.deepcopy(DEFAULTS), opts)
  if type(opts.view) == 'table' and opts.view.keymaps == false then merged.view.keymaps = false end
  for k in pairs(M) do
    if k ~= 'setup' then M[k] = nil end
  end
  for k, v in pairs(merged) do
    M[k] = v
  end
end

return M
