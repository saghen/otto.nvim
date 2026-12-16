-- the quickfix list of edits

local t = ...
local changes = require('otto.ui.changes')

t.describe('quickfix_edits', function()
  local diff = { { sign = ' ', lnum = 4, text = 'a' }, { sign = '+', lnum = 5, text = 'b' } }
  local events = {
    { type = 'tool_call', id = 'e', tool = 'edit', args = { path = 'a.lua' }, at = 0 },
    { type = 'tool_result', id = 'e', ok = true, diff = diff, at = 0 },
    { type = 'tool_call', id = 'b', tool = 'bash', args = { command = 'make fmt' }, at = 0 },
    { type = 'tool_result', id = 'b', ok = true, at = 0 },
  }
  t.check('entries', changes.quickfix_edits(events), { { filename = 'a.lua', lnum = 5, text = 'edit a.lua  +1 -0' } })
  local orphan = { { type = 'tool_result', id = 'z', ok = true, diff = diff, at = 0 } }
  t.check('result without call', changes.quickfix_edits(orphan), {})
end)
