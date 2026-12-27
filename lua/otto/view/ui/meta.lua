--- Extensible session metadata renderer (`otto.view.ui.meta`), shown on the input separator and available for statuslines.

local compact = require('otto.core.compact')
local llm = require('otto.llm')

--- @class otto.MetaSegment
--- @field priority? integer Ascending render order (default 50)
--- @field render fun(view: otto.View): otto.Chunks?

local M = {}

local segments = {} --- @type table<string, { name: string, priority: integer, render: fun(view: otto.View): otto.Chunks? }>
local builtins_registered = false

--- Register (or replace) a metadata segment.
--- @param name string
--- @param spec otto.MetaSegment
function M.register(name, spec)
  segments[name] = {
    name = name,
    priority = spec.priority or 50,
    render = spec.render,
  }
end

--- Unregister a metadata segment.
--- @param name string
function M.unregister(name) segments[name] = nil end

--- @param text string
--- @param hl_group? string
--- @return string
local function escape_chunk(text, hl_group)
  local escaped = (text:gsub('%%', '%%%%'))
  if hl_group then return ('%%#%s#%s'):format(hl_group, escaped) end
  return escaped
end

local SEPARATOR_CHUNK = { ' · ', 'OttoWinbarSeparator' }

--- Format a token count compactly (`512`, `1.2k`, `12.3k`, `128k`, `1.2M`).
--- @param tokens integer
--- @return string
local function format_tokens(tokens)
  if tokens >= 999500 then return (('%.1fM'):format(tokens / 1000000):gsub('%.0M$', 'M')) end
  if tokens >= 100000 then return ('%dk'):format(math.floor(tokens / 1000 + 0.5)) end
  if tokens >= 1000 then return (('%.1fk'):format(tokens / 1000):gsub('%.0k$', 'k')) end
  return tostring(tokens)
end

--- Register built-in metadata segments (`name`, `model`, `context`, `cost`).
function M.register_builtins()
  if builtins_registered then return end
  builtins_registered = true

  M.register('name', {
    priority = 10,
    render = function(view)
      local name = view.session:name()
      if not name or name == '' then return nil end
      return { { name, 'OttoWinbarLabel' } }
    end,
  })

  M.register('model', {
    priority = 20,
    render = function(view)
      local model_ref, effort = view.session:model()
      if not model_ref then return nil end
      local label = effort and effort ~= '' and ('%s:%s'):format(model_ref, effort) or model_ref
      return { { label, 'OttoWinbarLabel' } }
    end,
  })

  M.register('context', {
    priority = 40,
    render = function(view)
      local tokens = view.session:context_tokens()
      if not tokens or tokens <= 0 then return nil end
      local window = compact.threshold(llm.cached_model((view.session:model())))
      local hl = 'OttoWinbarLabel'
      if window and window > 0 then
        local ratio = tokens / window
        if ratio >= 0.9 then
          hl = 'OttoContextError'
        elseif ratio >= 0.75 then
          hl = 'OttoContextWarn'
        end
      end
      return { { format_tokens(tokens), hl } }
    end,
  })

  M.register('cost', {
    priority = 50,
    render = function(view)
      local cost = view.session:cost()
      if not cost or cost < 0.005 then return nil end
      return { { ('$%.2f'):format(cost), 'OttoWinbarLabel' } }
    end,
  })
end

--- Render registered segments as `otto.Chunks` for virtual text (e.g. input separator).
--- @param view otto.View
--- @return otto.Chunks
function M.chunks(view)
  M.register_builtins()
  local ordered = vim.tbl_values(segments)
  table.sort(
    ordered,
    function(a, b) return a.priority < b.priority or (a.priority == b.priority and a.name < b.name) end
  )

  local out = {} --- @type otto.Chunks
  for _, seg in ipairs(ordered) do
    local ok, chunks = pcall(seg.render, view)
    if ok and type(chunks) == 'table' and #chunks > 0 then
      if #out > 0 then table.insert(out, SEPARATOR_CHUNK) end
      vim.list_extend(out, chunks)
    end
  end
  return out
end

--- Render the statusline-formatted string for `view`.
--- @param view otto.View
--- @return string
function M.statusline(view)
  local chunks = M.chunks(view)
  if #chunks == 0 then return '' end
  local rendered = {} --- @type string[]
  for _, chunk in ipairs(chunks) do
    table.insert(rendered, escape_chunk(chunk[1], chunk[2]))
  end
  return '  ' .. table.concat(rendered)
end

return M
