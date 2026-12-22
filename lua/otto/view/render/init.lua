--- Tool & custom-event renderer registry (`otto.view.render`).

local tools = require('otto.tools')

--- @class otto.Chunk
--- @field [1] string
--- @field [2]? string
--- @field filetype? string

--- @alias otto.Chunks otto.Chunk[]

--- @class otto.Section
--- @field lines string[]
--- @field filetype? string
--- @field locations? boolean
--- @field path? string
--- @field lnum? integer
--- @field truncated? integer

--- @class otto.DiffLine
--- @field sign? ' ' | '+' | '-'
--- @field lnum? integer
--- @field old_lnum? integer
--- @field new_lnum? integer
--- @field text string

--- @class otto.RenderCtx
--- @field width? integer
--- @field section fun(lines: string[], filetype?: string): otto.Section
--- @field parse_diff fun(unified: string): otto.DiffLine[]
--- @field format_duration fun(seconds: integer): string

--- @class otto.ReadResult
--- @field path string
--- @field first? integer
--- @field last? integer
--- @field total_lines? integer

--- @class otto.CreatedResult
--- @field path string
--- @field lines string[]

--- @class otto.RenderResult
--- @field header? otto.Chunks
--- @field sections? otto.Section[]
--- @field read? otto.ReadResult
--- @field created? otto.CreatedResult
--- @field diff? string | otto.DiffLine[]
--- @field diff_path? string
--- @field standalone? boolean
--- @field targets? otto.BlockTarget[]
--- @field fold? boolean

--- @class otto.ToolRenderer
--- @field summary? string
--- @field standalone? boolean
--- @field group? 'command'
--- @field header? fun(call: otto.PendingCall): otto.Chunks
--- @field result? fun(call: otto.PendingCall, ev: table, ctx: otto.RenderCtx): otto.RenderResult?

--- @alias otto.CustomRenderer fun(ev: table, ctx: otto.RenderCtx): otto.RenderResult?

local M = {}

local tool_renderers = {} --- @type table<string, otto.ToolRenderer>
local custom_renderers = {} --- @type table<string, otto.CustomRenderer>

--- Register (or override) a tool renderer by tool name.
--- @param name string
--- @param spec otto.ToolRenderer
function M.register_tool(name, spec) tool_renderers[name] = spec end

--- Remove a registered tool renderer override.
--- @param name string
function M.unregister_tool(name) tool_renderers[name] = nil end

--- Look up a tool renderer: explicit override -> `otto.Tool.render` -> nil.
--- @param name string
--- @return otto.ToolRenderer?
function M.get_tool(name)
  if tool_renderers[name] ~= nil then return tool_renderers[name] end
  local tool = tools.get(name)
  return tool and tool.render or nil
end

--- Register a custom event renderer keyed by `ev.kind`.
--- @param kind string
--- @param fn otto.CustomRenderer
function M.register_custom(kind, fn) custom_renderers[kind] = fn end

--- Unregister a custom event renderer.
--- @param kind string
function M.unregister_custom(kind) custom_renderers[kind] = nil end

--- @param kind string
--- @return otto.CustomRenderer?
function M.get_custom(kind) return custom_renderers[kind] end

return M
