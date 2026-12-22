local h = ...
local async = vim.async
local buffers = require('otto.view.buffers')
local commands = require('otto.view.ui.commands')
local config = require('otto.config')
local diff = require('otto.view.render.diff')
local footer = require('otto.view.ui.footer')
local highlight = require('otto.view.render.highlight')
local history = require('otto.view.ui.history')
local input = require('otto.view.input')
local keymaps = require('otto.view.ui.keymaps')
local layout = require('otto.view.render.layout')
local llm = require('otto.llm')
local meta = require('otto.view.ui.meta')
local render = require('otto.view.render')
local tool_render = require('otto.view.render.tool')
local session = require('otto.session')
local tools = require('otto.tools')
local transcript = require('otto.view.render.transcript')
local ui = require('otto.ui')
local uri = require('otto.view.uri')
local view_mod = require('otto.view')

h.scope('uri format, parse, and subagent paths', function()
  h.check('root format', uri.format('abc123'), 'otto://abc123')
  h.check('subagent format', uri.format('child_1', 'root_1'), 'otto://root_1/child_1')
  local id1, root1 = uri.parse('otto://abc123')
  h.check('root parse id', id1, 'abc123')
  h.check('root parse root_id', root1, nil)
  local id2, root2 = uri.parse('otto://root_1/child_1')
  h.check('subagent parse id', id2, 'child_1')
  h.check('subagent parse root_id', root2, 'root_1')
  h.check('invalid parse', uri.parse('file:///tmp/x'), nil)
end)

h.scope('otto.ui serialized select, input, confirm, OttoRequest, and abort', function()
  local requests = {}
  local group = vim.api.nvim_create_augroup('otto_ui_test', { clear = true })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'OttoRequest',
    callback = function(ev) requests[#requests + 1] = ev.data.kind end,
  })

  local orig_select, orig_input = vim.ui.select, vim.ui.input
  local pending_cb = nil
  local concurrent_count, max_concurrent = 0, 0
  vim.ui.select = function(items, _, cb)
    concurrent_count = concurrent_count + 1
    max_concurrent = math.max(max_concurrent, concurrent_count)
    vim.defer_fn(function()
      concurrent_count = concurrent_count - 1
      cb(items[1], 1)
    end, 15)
  end
  vim.ui.input = function(_, cb)
    pending_cb = cb
    vim.defer_fn(function()
      if pending_cb == cb then cb('typed-value') end
    end, 15)
  end

  local ok, err = pcall(h.run, function()
    local t1 = async.run(function() return ui.select({ 'a', 'b' }, { prompt = 'P1' }) end)
    local t2 = async.run(function() return ui.confirm('Proceed?') end)
    local t3 = async.run(function() return ui.input({ prompt = 'Name: ' }) end)

    local r1 = async.await(t1)
    local r2 = async.await(t2)
    local r3 = async.await(t3)

    h.check('select result', r1, 'a')
    h.check('confirm result', r2, true)
    h.check('input result', r3, 'typed-value')
    h.check('strictly serialized prompts', max_concurrent, 1)
    h.check('OttoRequest kinds', requests, { 'select', 'confirm', 'input' })

    -- Abort cancels prompt cleanly and releases lock for subsequent prompt
    vim.ui.select = function(_, _, _) end -- never resolves
    local t_hang = async.run(function() return ui.select({ 'x' }, { prompt = 'Hang' }) end)
    async.sleep(10)
    t_hang:close()
    local hang_ok, hang_err = async.pawait(t_hang)
    h.check('aborted prompt closed', hang_ok, false)
    h.check('aborted prompt sentinel', hang_err, 'closed')

    vim.ui.select = function(items, _, cb) cb(items[2], 2) end
    local after_abort = ui.select({ 'first', 'second' })
    h.check('lock released after abort', after_abort, 'second')
  end)

  vim.ui.select, vim.ui.input = orig_select, orig_input
  vim.api.nvim_del_augroup_by_id(group)
  if not ok then error(err, 0) end
end)

h.scope(
  'render tools diff parser/merger, path/bash helpers, thinking filter, categorized phases, custom renderers',
  function()
    local before = 'a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n'
    local after = 'a\nB\nc\nd\ne\nf\ng\nh\ni\nJ\n'
    local unified = vim.text.diff(before, after, { ctxlen = 1 })
    local parsed = diff.parse(unified)
    local added, removed = diff.counts(parsed)
    h.check('diff added count', added, 2)
    h.check('diff removed count', removed, 2)
    local has_gap = vim.iter(parsed):any(function(l) return l.sign == nil and l.text == '...' end)
    h.ok('multi-hunk gap inserted', has_gap)

    -- diff.merge: overlapping edits, disjoint edits, and cancelling edits
    local s0 = '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n'
    local s1 = '1\nTWO\n3\n4\n5\n6\n7\n8\n9\n10\n'
    local s2 = '1\nTWO_FINAL\n2.5\n3\n4\n5\n6\n7\n8\n9\n10\n'
    local d1 = diff.parse(vim.text.diff(s0, s1, { ctxlen = 3 }))
    local d2 = diff.parse(vim.text.diff(s1, s2, { ctxlen = 3 }))
    local merged_overlap = diff.merge(d1, d2)
    local mo_add, mo_rem = diff.counts(merged_overlap)
    h.check('overlap merge net added', mo_add, 2)
    h.check('overlap merge net removed', mo_rem, 1)

    local s_cancel = s0
    local d_undo = diff.parse(vim.text.diff(s1, s_cancel, { ctxlen = 3 }))
    h.check('cancelling edits merge to empty diff', #diff.merge(d1, d_undo), 0)

    local s3 = '1\nTWO_FINAL\n2.5\n3\n4\n5\n6\n7\n8\nNINE\n10\n'
    local d3 = diff.parse(vim.text.diff(s2, s3, { ctxlen = 3 }))
    local merged_disjoint = diff.merge(merged_overlap, d3)
    local md_add, md_rem = diff.counts(merged_disjoint)
    h.check('disjoint merge net added', md_add, 3)
    h.check('disjoint merge net removed', md_rem, 2)

    -- diff.apply updates newly written file lines
    local applied = diff.apply({ '1', '2', '3' }, diff.parse(vim.text.diff('1\n2\n3\n', '1\nTWO\n3\n', { ctxlen = 1 })))
    h.check('apply_diff onto new file lines', applied, { '1', 'TWO', '3' })

    -- path_chunks highlights directory and filename separately
    local pchunks = tool_render.path_chunks('lua/otto/config.lua')
    h.check('path_chunks dir hl', pchunks[1], { 'lua/otto/', 'OttoToolArg' })
    h.check('path_chunks file hl', pchunks[2], { 'config.lua', 'OttoPath' })

    -- OttoToolName is bold, OttoThinking and OttoThinkingPreview link to OttoToolArg
    vim.cmd.runtime('plugin/otto.lua')
    h.check('OttoToolName is bold', vim.api.nvim_get_hl(0, { name = 'OttoToolName', link = false }).bold, true)
    h.check('OttoThinking links to OttoToolArg', vim.api.nvim_get_hl(0, { name = 'OttoThinking' }).link, 'OttoToolArg')
    h.check(
      'OttoThinkingPreview links to OttoToolArg',
      vim.api.nvim_get_hl(0, { name = 'OttoThinkingPreview' }).link,
      'OttoToolArg'
    )
    h.check('OttoWinbarLabel links to LineNr', vim.api.nvim_get_hl(0, { name = 'OttoWinbarLabel' }).link, 'LineNr')

    local lay = layout.new({ thinking = 'collapsed' })
    local u_ops = lay:add({ type = 'user', text = 'hi' }, 2)
    h.check('user event_idx carried', u_ops[1].block.event_idx, 2)

    -- Short thinking is hidden mid-turn; large thinking emits and consecutive large thinking joins
    local short_th = lay:add({ type = 'thinking', text = 'quick bridge thought', duration_ms = 500 })
    h.check('short thinking buffered/hidden', #short_th, 0)
    lay:add({
      type = 'tool_call',
      id = 'r0',
      name = 'read',
      args = { path = 'foo.lua', offset = 1, limit = 10 },
      at = 900,
    })
    local r0_ops = lay:add({
      type = 'tool_result',
      id = 'r0',
      status = 'ok',
      output = '1: local a = 1',
      details = { path = 'foo.lua', offset = 1, lines_read = 10, total_lines = 50 },
      at = 950,
    })
    h.check('short thinking discarded on tool call (block op emitted)', r0_ops[1].type, 'block')

    local large_text = '**Checking layout**\n\n'
      .. 'Paragraph one explaining root cause in enough detail to pass the minimum length threshold for a real thinking block.\n\n'
      .. 'Paragraph two evaluating architecture options and deciding on the cleanest fix.'
    local th1 = lay:add({ type = 'thinking', text = large_text, duration_ms = 3200 })
    h.check('large thinking joins active group instead of splitting', th1[1].type, 'block')
    h.check('large thinking replaces active group', th1[1].replace, true)
    h.check('group summary omits thought for', th1[1].block.lines[1], 'read 1 file')
    h.check('group has nested thought fold and deferred outer fold', #th1[1].block.folds, 2)
    h.ok(
      'thought header shows duration and heading preview',
      vim.tbl_contains(th1[1].block.lines, 'thought for 4s · Checking layout')
    )
    local thought_row = vim.fn.index(th1[1].block.lines, 'thought for 4s · Checking layout')
    local thought_word_hl = vim.iter(th1[1].block.highlights):find(function(hl)
      return hl.row == thought_row and hl.col == 0 and hl.end_col == #'thought' and hl.hl_group == 'OttoToolName'
    end)
    h.ok('thought word highlighted with OttoToolName', thought_word_hl ~= nil)
    local preview_hl = vim
      .iter(th1[1].block.highlights)
      :find(function(hl) return hl.hl_group == 'OttoThinkingPreview' end)
    h.ok('thought preview highlighted with OttoThinkingPreview', preview_hl ~= nil)
    local th2 = lay:add({ type = 'thinking', text = 'follow-up thought', duration_ms = 2100 })
    h.check('consecutive thinking replaces tail block', th2[1].type, 'block')
    h.check('consecutive thinking sets replace', th2[1].replace, true)
    h.check('group summary stays clean after consecutive thinking', th2[1].block.lines[1], 'read 1 file')
    h.ok(
      'joined thought header inside group updates duration',
      vim.tbl_contains(th2[1].block.lines, 'thought for 6s · Checking layout')
    )

    -- Additional tools + second thinking stay in the same unified block
    lay:add({ type = 'tool_call', id = 'b0', name = 'bash', args = { command = 'git status' }, at = 960 })
    lay:add({ type = 'tool_result', id = 'b0', status = 'ok', output = 'clean', at = 970 })
    local th3 = lay:add({ type = 'thinking', text = large_text, duration_ms = 4000 })
    h.check('second thinking stays in unified block', th3[1].replace, true)
    h.check('unified summary lists tools without thought for', th3[1].block.lines[1], 'read 1 file, ran 1 command')
    h.check(
      'both thinking blocks included inside group',
      #vim.tbl_filter(function(l) return vim.startswith(l, 'thought') end, th3[1].block.lines),
      2
    )

    -- Thinking threshold: hides < 200 chars (even if >= 3s) and short-duration (< 3s) < 500 chars;
    -- shows >= 200 chars at >= 3s, or >= 500 chars regardless of duration
    local mid_lay = layout.new({ thinking = 'collapsed' })
    mid_lay:add({ type = 'user', text = 'question' }, 1)
    local short_para =
      'The root cause is that the session loop keeps status on thinking while tool call arguments are being streamed in from the model.'
    h.check(
      '< 200-char thinking skipped even when >= 3s',
      #mid_lay:add({ type = 'thinking', text = short_para, duration_ms = 4000 }),
      0
    )
    h.check(
      'short 2-paragraph thinking skipped',
      #mid_lay:add({ type = 'thinking', text = '**Checking layout**\n\nLet me read the file first.', duration_ms = 400 }),
      0
    )
    local medium_text =
      'The root cause is that the session loop keeps status on thinking while tool call arguments are being streamed in from the model, so the footer still displays Thinking even after the assistant starts emitting tool calls.'
    h.check(
      '200-499 char thinking under 3s skipped',
      #mid_lay:add({ type = 'thinking', text = medium_text, duration_ms = 2000 }),
      0
    )
    local long_text = medium_text .. '\n\n' .. medium_text .. '\n\n' .. medium_text
    local sub_th = mid_lay:add({ type = 'thinking', text = long_text, duration_ms = 800 })
    h.check('>= 500-char thinking emits block even under 3s', #sub_th, 1)
    h.check('substantial thinking block kind', sub_th[1].block.kind, 'thinking')
    h.check('thinking after user keeps leading blank line', sub_th[1].block.spaced, true)
    h.ok('sub-second long thought omits "for 0s"', vim.startswith(sub_th[1].block.lines[1], 'thought · '))
    -- Tool after sub-second thinking merges into group cleanly
    mid_lay:add({ type = 'tool_call', id = 'mr1', name = 'read', args = { path = 'a.lua' }, at = 1 })
    local mid_read = mid_lay:add({
      type = 'tool_result',
      id = 'mr1',
      status = 'ok',
      output = '1: x',
      details = { path = 'a.lua', offset = 1, lines_read = 1, total_lines = 1 },
      at = 2,
    })
    h.check('tool after thinking merges into unified group', mid_read[1].replace, true)
    h.check('summary header omits thought clause', mid_read[1].block.lines[1], 'read 1 file')

    -- Expanded thinking mode leaves thoughts inside a tool group unfolded
    local exp_lay = layout.new({ thinking = 'expanded' })
    exp_lay:add({ type = 'tool_call', id = 'er1', name = 'read', args = { path = 'a.lua' }, at = 1 })
    exp_lay:add({
      type = 'tool_result',
      id = 'er1',
      status = 'ok',
      output = '1: x',
      details = { path = 'a.lua', offset = 1, lines_read = 1, total_lines = 1 },
      at = 2,
    })
    local exp_ops = exp_lay:add({ type = 'thinking', text = large_text, duration_ms = 3500 })
    h.check('expanded thinking inside group only has deferred outer fold', #exp_ops[1].block.folds, 1)
    h.check('expanded thinking outer fold is deferred', exp_ops[1].block.folds[1].deferred, true)

    -- Assistant message closes previous tool group before read/edit/write phase checks
    lay:add({ type = 'assistant', text = 'intermediate response' })

    -- read is jump-only, merges same-file ranges, and is NOT absorbed by edit
    lay:add({
      type = 'tool_call',
      id = 'r1',
      name = 'read',
      args = { path = 'lua/foo.lua', offset = 1, limit = 20 },
      at = 1000,
    })
    lay:add({
      type = 'tool_result',
      id = 'r1',
      status = 'ok',
      output = '1: local x = 1',
      details = { path = 'lua/foo.lua', offset = 1, lines_read = 20, total_lines = 100 },
      at = 1050,
    })
    lay:add({
      type = 'tool_call',
      id = 'r2',
      name = 'read',
      args = { path = 'lua/foo.lua', offset = 21, limit = 20 },
      at = 1060,
    })
    local r_ops = lay:add({
      type = 'tool_result',
      id = 'r2',
      status = 'ok',
      output = '21: return x',
      details = { path = 'lua/foo.lua', offset = 21, lines_read = 20, total_lines = 100 },
      at = 1100,
    })
    h.check('read phase block op', r_ops[1].type, 'block')
    h.check('same-type consecutive read replaces phase', r_ops[1].replace, true)
    h.check('same-file read range merged & jump-only', r_ops[1].block.lines, { 'read lua/foo.lua:1-40' })
    h.check('read line range uses OttoToolArg', r_ops[1].block.highlights[4].hl_group, 'OttoToolArg')
    h.check('read jump target lnum', r_ops[1].block.targets[1].lnum, 1)

    -- edit after read joins unified phase, and consecutive same-file edits coalesce without "(X edits)"
    lay:add({ type = 'tool_call', id = 'e1', name = 'edit', args = { path = 'lua/foo.lua' }, at = 1200 })
    local e_ops = lay:add({
      type = 'tool_result',
      id = 'e1',
      status = 'ok',
      output = 'Edited lua/foo.lua',
      details = { path = 'lua/foo.lua', diff = vim.text.diff(s0, s1, { ctxlen = 3 }) },
      at = 1250,
    })
    h.check('edit after read joins unified phase', e_ops[1].replace, true)
    h.check('unified phase emits single block', e_ops[1].type, 'block')
    h.check('unified header after edit + read', e_ops[1].block.lines[1], 'edited 1 file  +1 -1, read 1 file')

    lay:add({ type = 'tool_call', id = 'e2', name = 'edit', args = { path = 'lua/foo.lua' }, at = 1260 })
    local e2_ops = lay:add({
      type = 'tool_result',
      id = 'e2',
      status = 'ok',
      output = 'Edited lua/foo.lua',
      details = { path = 'lua/foo.lua', diff = vim.text.diff(s1, s2, { ctxlen = 3 }) },
      at = 1300,
    })
    h.check('consecutive edit replaces phase', e2_ops[1].replace, true)
    h.check(
      'same-file edits merged into single net diff without count suffix',
      e2_ops[1].block.lines[1],
      'edited 1 file  +2 -1, read 1 file'
    )

    -- write new file joins unified phase summary
    lay:add({
      type = 'tool_call',
      id = 'w1',
      name = 'write',
      args = { path = 'lua/new.lua', content = 'x\ny\n' },
      at = 1400,
    })
    local w_new = lay:add({
      type = 'tool_result',
      id = 'w1',
      status = 'ok',
      output = 'Wrote lua/new.lua',
      details = { path = 'lua/new.lua' },
      at = 1450,
    })
    h.check('consecutive write replaces unified phase', w_new[1].replace, true)
    h.check('multi-file edit + read summary header', w_new[1].block.lines[1], 'edited 2 files  +4 -1, read 1 file')
    h.check('multi-file edit summary hl', w_new[1].block.highlights[1].hl_group, 'OttoToolSummary')
    h.check('read precedes edit in call order', w_new[1].block.lines[2], 'read lua/foo.lua:1-40')
    h.check('edits render flat without extra indent', w_new[1].block.lines[3], 'edit lua/foo.lua  +2 -1')

    -- read after edit joins the same unified phase
    lay:add({
      type = 'tool_call',
      id = 'r3',
      name = 'read',
      args = { path = 'lua/bar.lua' },
      at = 1500,
    })
    local r3_ops = lay:add({
      type = 'tool_result',
      id = 'r3',
      status = 'ok',
      output = 'return true',
      details = { path = 'lua/bar.lua', offset = 1, lines_read = 1, total_lines = 1 },
      at = 1550,
    })
    h.check('read after edit replaces unified phase', r3_ops[1].replace, true)
    h.check('unified phase updated read count', r3_ops[1].block.lines[1], 'edited 2 files  +4 -1, read 2 files')

    -- write overwrite with diff joins the same unified phase (not split into a separate phase)
    lay:add({ type = 'tool_call', id = 'w2', name = 'write', args = { path = 'lua/foo.lua' }, at = 1560 })
    local w2_ops = lay:add({
      type = 'tool_result',
      id = 'w2',
      status = 'ok',
      output = 'Wrote lua/foo.lua',
      details = { path = 'lua/foo.lua', diff = vim.text.diff(s2, s3, { ctxlen = 3 }) },
      at = 1570,
    })
    h.check('write with diff replaces unified phase', w2_ops[1].replace, true)
    h.check('write with diff merged into net stats', w2_ops[1].block.lines[1], 'edited 2 files  +5 -2, read 2 files')

    -- failed built-in read falls back cleanly with header + failure status
    local err_lay = layout.new({ thinking = 'collapsed' })
    err_lay:add({ type = 'tool_call', id = 're_err', name = 'read', args = { path = 'lua/missing.lua' }, at = 1 })
    local re_err_ops = err_lay:add({
      type = 'tool_result',
      id = 're_err',
      status = 'error',
      output = 'ENOENT: no such file',
      at = 2,
    })
    h.ok(
      'failed read uses header + failed status',
      re_err_ops[1].block.lines[1]:find('read lua/missing.lua  failed', 1, true) ~= nil
    )
    h.check('failed read is folded by default', #re_err_ops[1].block.folds, 1)

    render.register_tool('standalone_fail_test', {
      standalone = true,
      result = function()
        return { header = { { 'standalone_fail', 'OttoToolName' } }, sections = { { lines = { 'boom' } } } }
      end,
    })
    err_lay:add({ type = 'tool_call', id = 'sf1', name = 'standalone_fail_test', args = {}, at = 3 })
    local sf_ops = err_lay:add({ type = 'tool_result', id = 'sf1', status = 'error', output = 'boom', at = 4 })
    h.check('standalone failed tool is folded by default', #sf_ops[1].block.folds, 1)
    render.unregister_tool('standalone_fail_test')

    -- Custom tools can return RenderResult.read / RenderResult.created to coalesce into ToolGroup,
    -- and overriding built-in `read` via render.register_tool takes effect
    local custom_lay = layout.new({ thinking = 'collapsed' })
    render.register_tool('custom_read_test', {
      result = function() return { read = { path = 'lua/custom.lua', first = 5, last = 20 } } end,
    })
    render.register_tool('custom_create_test', {
      result = function() return { created = { path = 'lua/new_custom.lua', lines = { 'a', 'b' } } } end,
    })
    custom_lay:add({ type = 'tool_call', id = 'cr1', name = 'custom_read_test', args = {}, at = 1 })
    custom_lay:add({ type = 'tool_result', id = 'cr1', status = 'ok', output = '', at = 2 })
    custom_lay:add({ type = 'tool_call', id = 'cc1', name = 'custom_create_test', args = {}, at = 3 })
    local cc_ops = custom_lay:add({ type = 'tool_result', id = 'cc1', status = 'ok', output = '', at = 4 })
    h.ok(
      'custom read & created coalesce into unified ToolGroup summary',
      cc_ops[1].block.lines[1]:find('wrote 1 file', 1, true) ~= nil
        and cc_ops[1].block.lines[1]:find('read 1 file', 1, true) ~= nil
    )
    render.unregister_tool('custom_read_test')
    render.unregister_tool('custom_create_test')

    local prev_read_renderer = render.get_tool('read')
    render.register_tool('read', {
      standalone = true,
      result = function() return { header = { { 'custom_read_override', 'OttoToolName' } }, sections = {} } end,
    })
    local ov_lay = layout.new({ thinking = 'collapsed' })
    ov_lay:add({ type = 'tool_call', id = 'ov1', name = 'read', args = { path = 'lua/a.lua' }, at = 1 })
    local ov_ops = ov_lay:add({ type = 'tool_result', id = 'ov1', status = 'ok', output = 'x', at = 2 })
    h.check('overriding built-in read renderer works', ov_ops[1].block.lines[1], 'custom_read_override')
    render.register_tool('read', prev_read_renderer)

    -- bash background keeps call open across turn_end, late final result resolves call
    lay:add({
      type = 'tool_call',
      id = 'b1',
      name = 'bash',
      args = { command = 'sleep 5', description = 'run tests' },
      at = 2000,
    })
    local bg_ops = lay:add({
      type = 'tool_result',
      id = 'b1',
      status = 'background',
      output = 'Started background command',
      details = { pid = 999 },
      at = 3000,
    })
    h.ok('bash background joins unified summary', bg_ops[1].block.lines[1]:find('ran 1 command', 1, true) ~= nil)
    h.ok(
      'bash background tag',
      vim.iter(bg_ops[1].block.lines):any(function(l) return l:find('background', 1, true) ~= nil end)
    )
    h.ok('background call retained before turn_end', lay.calls['b1'] ~= nil)
    lay:add({ type = 'turn_end', status = 'done', duration_ms = 2000, at = 4000 })
    h.ok('background call retained across turn_end', lay.calls['b1'] ~= nil)

    local late_ops = lay:add({
      type = 'tool_result',
      id = 'b1',
      status = 'ok',
      output = 'all passed',
      details = { exit_code = 0 },
      at = 25000,
    })
    h.ok('late result resolved command', late_ops[1].block.lines[1]:find('sleep 5', 1, true) ~= nil)
    h.ok('late result cleared call', lay.calls['b1'] == nil)

    -- Read tree threshold: < 8 preserves flat insertion order; >= 8 collapses into a compressed directory tree
    lay:add({ type = 'turn_end', status = 'done', duration_ms = 100, at = 26000 })
    local tree_ops
    for i = 7, 1, -1 do
      local path = ('lua/otto/view/f%d.lua'):format(i)
      lay:add({ type = 'tool_call', id = 'rt' .. i, name = 'read', args = { path = path }, at = 26000 + i })
      tree_ops = lay:add({
        type = 'tool_result',
        id = 'rt' .. i,
        status = 'ok',
        output = 'a',
        details = { path = path, offset = 1, lines_read = 1, total_lines = 1 },
        at = 26010 + i,
      })
    end
    h.check('7 reads summary header', tree_ops[1].block.lines[1], 'read 7 files')
    h.check('7 reads preserve insertion order', tree_ops[1].block.lines[2], 'read lua/otto/view/f7.lua:1')
    lay:add({ type = 'tool_call', id = 'rt8', name = 'read', args = { path = 'lua/otto/view/f8.lua' }, at = 26020 })
    tree_ops = lay:add({
      type = 'tool_result',
      id = 'rt8',
      status = 'ok',
      output = 'a',
      details = { path = 'lua/otto/view/f8.lua', offset = 1, lines_read = 1, total_lines = 1 },
      at = 26021,
    })
    h.check('8 reads summary header', tree_ops[1].block.lines[1], 'read 8 files')
    h.check('8 reads compressed directory header', tree_ops[1].block.lines[2], 'lua/otto/view/')
    h.check('8 reads sorted leaf under directory', tree_ops[1].block.lines[3], '  f1.lua:1')
    h.check('8 reads leaf target path', tree_ops[1].block.targets[1].path, 'lua/otto/view/f1.lua')
    h.check('8 reads leaf target row', tree_ops[1].block.targets[1].row, 2)
    h.check('8 reads outer deferred fold', tree_ops[1].block.folds[1].deferred, true)

    -- Read range formatting: full-file reads show `:N` (jumping to line 1), empty files omit range,
    -- and multiple disjoint ranges + overflow render without spaces after commas
    local range_lay = layout.new({ thinking = 'collapsed' })
    range_lay:add({ type = 'tool_call', id = 'rf1', name = 'read', args = { path = 'lua/whole.lua' }, at = 1 })
    local rf_ops = range_lay:add({
      type = 'tool_result',
      id = 'rf1',
      status = 'ok',
      output = '1: a',
      details = { path = 'lua/whole.lua', offset = 1, lines_read = 226, total_lines = 226 },
      at = 2,
    })
    h.check('full-file read shows total line count', rf_ops[1].block.lines, { 'read lua/whole.lua:226' })
    h.check('full-file read jump target stays line 1', rf_ops[1].block.targets[1].lnum, 1)

    local merged_full_lay = layout.new({ thinking = 'collapsed' })
    merged_full_lay:add({
      type = 'tool_call',
      id = 'mf1',
      name = 'read',
      args = { path = 'lua/chunked.lua', offset = 1, limit = 100 },
      at = 1,
    })
    merged_full_lay:add({
      type = 'tool_result',
      id = 'mf1',
      status = 'ok',
      output = '1: a',
      details = { path = 'lua/chunked.lua', offset = 1, lines_read = 100, total_lines = 226 },
      at = 2,
    })
    merged_full_lay:add({
      type = 'tool_call',
      id = 'mf2',
      name = 'read',
      args = { path = 'lua/chunked.lua', offset = 101, limit = 200 },
      at = 3,
    })
    local mf_ops = merged_full_lay:add({
      type = 'tool_result',
      id = 'mf2',
      status = 'ok',
      output = '101: b',
      details = { path = 'lua/chunked.lua', offset = 101, lines_read = 126, total_lines = 226 },
      at = 4,
    })
    h.check('merged full-file read shows total line count', mf_ops[1].block.lines, { 'read lua/chunked.lua:226' })
    h.check('merged full-file read jump target stays line 1', mf_ops[1].block.targets[1].lnum, 1)

    local empty_lay = layout.new({ thinking = 'collapsed' })
    empty_lay:add({ type = 'tool_call', id = 're1', name = 'read', args = { path = 'lua/empty.lua' }, at = 1 })
    local re_ops = empty_lay:add({
      type = 'tool_result',
      id = 're1',
      status = 'ok',
      output = '(empty file)',
      details = { path = 'lua/empty.lua', offset = 1, lines_read = 0, total_lines = 0 },
      at = 2,
    })
    h.check('empty file read omits range', re_ops[1].block.lines, { 'read lua/empty.lua' })

    local multi_lay = layout.new({ thinking = 'collapsed' })
    local multi_ops
    for i, span in ipairs({ { 1, 10 }, { 30, 11 }, { 60, 11 }, { 100, 5 } }) do
      local id = 'rm' .. i
      multi_lay:add({
        type = 'tool_call',
        id = id,
        name = 'read',
        args = { path = 'lua/multi.lua', offset = span[1], limit = span[2] },
        at = i,
      })
      multi_ops = multi_lay:add({
        type = 'tool_result',
        id = id,
        status = 'ok',
        output = '1: x',
        details = { path = 'lua/multi.lua', offset = span[1], lines_read = span[2], total_lines = 200 },
        at = i + 1,
      })
      if i == 2 then
        h.check('two disjoint ranges without space', multi_ops[1].block.lines, { 'read lua/multi.lua:1-10,30-40' })
      end
    end
    h.check('overflow ranges without space', multi_ops[1].block.lines, { 'read lua/multi.lua:1-10,30-40,60-70,+1' })

    -- Edit tree threshold: 8 files collapse into a compressed directory tree with nested per-file folds
    lay:add({ type = 'turn_end', status = 'done', duration_ms = 100, at = 27000 })
    local etree_ops
    for i = 8, 1, -1 do
      local path = ('lua/otto/edit/e%d.lua'):format(i)
      lay:add({
        type = 'tool_call',
        id = 'et' .. i,
        name = 'write',
        args = { path = path, content = 'x\n' },
        at = 27000 + i,
      })
      etree_ops = lay:add({
        type = 'tool_result',
        id = 'et' .. i,
        status = 'ok',
        output = 'ok',
        details = { path = path },
        at = 27010 + i,
      })
    end
    h.check('8 edits summary header', etree_ops[1].block.lines[1], 'wrote 8 files  +8')
    h.check('8 edits compressed directory header', etree_ops[1].block.lines[2], 'lua/otto/edit/')
    h.check('8 edits sorted leaf under directory', etree_ops[1].block.lines[3], '  e1.lua  +1')
    h.check('8 edits leaf body indented beneath leaf', etree_ops[1].block.lines[4], '    x')
    h.check('8 edits has 8 nested folds + 1 deferred outer fold', #etree_ops[1].block.folds, 9)

    -- Mixed group with nested directory tree + root-level file + subheaded read tree
    local mixed_tree_lay = layout.new({ thinking = 'collapsed' })
    mixed_tree_lay:add({ type = 'tool_call', id = 'mb1', name = 'bash', args = { command = 'echo hi' }, at = 1 })
    mixed_tree_lay:add({ type = 'tool_result', id = 'mb1', status = 'ok', output = 'hi', at = 2 })
    local mixed_paths = {
      'README.md',
      'lua/otto/view/init.lua',
      'lua/otto/view/solo/deep/only.lua',
      'lua/otto/view/ui/footer.lua',
      'lua/otto/view/ui/commands.lua',
      'lua/otto/view/render/a/b/one.lua',
      'lua/otto/view/render/a/b/two.lua',
      'lua/otto/view/render/block.lua',
      'lua/otto/view/render/diff.lua',
    }
    local mixed_ops
    for i, path in ipairs(mixed_paths) do
      local id = 'mr' .. i
      mixed_tree_lay:add({ type = 'tool_call', id = id, name = 'read', args = { path = path }, at = 10 + i })
      mixed_ops = mixed_tree_lay:add({
        type = 'tool_result',
        id = id,
        status = 'ok',
        output = '1: a',
        details = { path = path, offset = 1, lines_read = 1, total_lines = 1 },
        at = 20 + i,
      })
    end
    h.check('mixed group summary header', mixed_ops[1].block.lines[1], 'read 9 files, ran 1 command')
    h.check('mixed group bash precedes read tree', mixed_ops[1].block.lines[2], '$ echo hi')
    h.check('mixed group read tree subheader', mixed_ops[1].block.lines[4], 'read 9 files')
    h.check('mixed group root file under subheader', mixed_ops[1].block.lines[5], '  README.md:1')
    h.check('mixed group compressed shared dir', mixed_ops[1].block.lines[6], '  lua/otto/view/')
    h.check('mixed group dir file before subdirs', mixed_ops[1].block.lines[7], '    init.lua:1')
    h.check('mixed group nested compressed subdir', mixed_ops[1].block.lines[11], '      a/b/')
    h.check('mixed group deep leaf under compressed subdir', mixed_ops[1].block.lines[12], '        one.lua:1')
    h.check('mixed group single-file subdir collapsed inline', mixed_ops[1].block.lines[14], '    solo/deep/only.lua:1')
    local solo_dir_hl = vim.iter(mixed_ops[1].block.highlights):find(function(hl)
      return hl.row == 13 and hl.col == 4 and hl.end_col == 4 + #'solo/deep/' and hl.hl_group == 'OttoToolArg'
    end)
    local solo_file_hl = vim.iter(mixed_ops[1].block.highlights):find(function(hl)
      return hl.row == 13 and hl.col == 4 + #'solo/deep/' and hl.hl_group == 'OttoPath'
    end)
    h.ok('inline single-file subdir highlights dir with OttoToolArg', solo_dir_hl ~= nil)
    h.ok('inline single-file subdir highlights filename with OttoPath', solo_file_hl ~= nil)

    -- Parallel tool calls finishing out of order still render in tool_call order,
    -- and non-consecutive same-file reads stay separate while consecutive ones merge
    local ord_lay = layout.new({ thinking = 'collapsed' })
    ord_lay:add({ type = 'tool_call', id = 'p1', name = 'bash', args = { command = 'echo first' }, at = 1 })
    ord_lay:add({
      type = 'tool_call',
      id = 'p2',
      name = 'read',
      args = { path = 'lua/a.lua', offset = 1, limit = 10 },
      at = 2,
    })
    ord_lay:add({
      type = 'tool_call',
      id = 'p3',
      name = 'read',
      args = { path = 'lua/a.lua', offset = 11, limit = 10 },
      at = 3,
    })
    -- Complete in reverse order: p3, p2, then p1
    ord_lay:add({
      type = 'tool_result',
      id = 'p3',
      status = 'ok',
      output = '11: b',
      details = { path = 'lua/a.lua', offset = 11, lines_read = 10, total_lines = 50 },
      at = 4,
    })
    ord_lay:add({
      type = 'tool_result',
      id = 'p2',
      status = 'ok',
      output = '1: a',
      details = { path = 'lua/a.lua', offset = 1, lines_read = 10, total_lines = 50 },
      at = 5,
    })
    local ord_ops = ord_lay:add({ type = 'tool_result', id = 'p1', status = 'ok', output = 'first', at = 6 })
    h.check('parallel calls summary', ord_ops[1].block.lines[1], 'read 1 file, ran 1 command')
    h.check('first called bash renders before later reads', ord_ops[1].block.lines[2], '$ echo first')
    h.check(
      'consecutive parallel reads merge after bash',
      ord_ops[1].block.lines[#ord_ops[1].block.lines],
      'read lua/a.lua:1-20'
    )
    ord_lay:add({ type = 'thinking', text = large_text, duration_ms = 3500 })
    ord_lay:add({
      type = 'tool_call',
      id = 'p4',
      name = 'read',
      args = { path = 'lua/a.lua', offset = 30, limit = 10 },
      at = 7,
    })
    local ord_ops2 = ord_lay:add({
      type = 'tool_result',
      id = 'p4',
      status = 'ok',
      output = '30: c',
      details = { path = 'lua/a.lua', offset = 30, lines_read = 10, total_lines = 50 },
      at = 8,
    })
    local ord_headers = vim.tbl_filter(
      function(l) return l == '$ echo first' or l:find('^read lua/a%.lua') ~= nil or vim.startswith(l, 'thought for ') end,
      ord_ops2[1].block.lines
    )
    h.check(
      'non-consecutive reads/thinking preserve call order',
      ord_headers,
      { '$ echo first', 'read lua/a.lua:1-20', 'thought for 4s · Checking layout', 'read lua/a.lua:30-39' }
    )

    -- Custom event renderer (RenderResult with on_open target + nil suppression)
    local opened_flag = false
    render.register_custom('subagent_note', function(ev)
      return {
        header = { { 'Subagent: ' .. ev.text } },
        targets = { { row = 0, on_open = function() opened_flag = true end } },
      }
    end)
    render.register_custom('silent_meta', function() return nil end)

    local c_ops = lay:add({ type = 'custom', kind = 'subagent_note', text = 'worker-1' })
    h.check('custom renderer block', c_ops[1].block.lines, { 'Subagent: worker-1' })
    h.ok('custom on_open target', type(c_ops[1].block.targets[1].on_open) == 'function')
    c_ops[1].block.targets[1].on_open()
    h.ok('on_open invoked', opened_flag)
    h.check('silent custom suppressed', #lay:add({ type = 'custom', kind = 'silent_meta', text = 'ignored' }), 0)

    render.unregister_custom('subagent_note')
    render.unregister_custom('silent_meta')
  end
)

h.scope(
  'transcript blocks, phase replacement, read trees, thinking splitting, streaming tail, prompts, and targets',
  function()
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.bo[bufnr].buftype = 'prompt'
    vim.fn.prompt_setprompt(bufnr, '')

    local changes = 0
    local tr = transcript.new(bufnr, function() changes = changes + 1 end)
    local lay = layout.new({ thinking = 'collapsed' })

    local function feed(ev, idx)
      for _, op in ipairs(lay:add(ev, idx)) do
        tr:apply(op)
      end
    end

    feed({ type = 'user', text = 'hello prompt' }, 3)
    local ps = tr:prompts()
    h.check('prompt count', #ps, 1)
    h.check('prompt text', ps[1].text, 'hello prompt')
    h.check('prompt event_idx', ps[1].event_idx, 3)

    -- Stream assistant delta then commit finalized assistant block
    tr:stream_delta('assistant', 'streamed ')
    tr:stream_delta('assistant', 'chunk')
    tr:stream_flush()
    local lines_mid = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    h.ok('streamed text visible in buffer', vim.tbl_contains(lines_mid, 'streamed chunk'))

    feed({ type = 'assistant', text = 'final answer' }, 4)
    local lines_after = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    h.ok('streamed tail replaced by final block', not vim.tbl_contains(lines_after, 'streamed chunk'))
    h.ok('final answer committed', vim.tbl_contains(lines_after, 'final answer'))

    -- Consecutive large thinking blocks join seamlessly with no blank line after assistant text
    -- Live thinking shows immediately when there's a summary, ignores empty/whitespace-only deltas,
    -- and disappears immediately after streaming if too short
    local big_p1 = 'Para 1.\n\n'
      .. 'Paragraph two explaining the root cause and comparing approaches in sufficient detail to exceed the minimum thinking character threshold cleanly.\n\n'
      .. 'Para 3 with the final conclusion and implementation plan.'
    tr:stream_delta('thinking', '   \n**', lay:spaced('thinking'))
    tr:stream_flush()
    h.ok(
      'empty/whitespace thinking delta does not render bare thought line',
      not vim
        .iter(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
        :any(function(l) return vim.startswith(l, 'thought') end)
    )
    tr:stream_clear('thinking')

    -- Non-empty summary renders immediately without waiting for debounce flush
    tr:stream_delta('thinking', 'first line\nsecond live thought', lay:spaced('thinking'))
    local stream_th_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local answer_idx, stream_thought_idx
    for i, l in ipairs(stream_th_lines) do
      if l == 'final answer' then answer_idx = i end
      if vim.startswith(l, 'thought') then stream_thought_idx = i end
    end
    h.check('streaming thinking after text has no blank line', stream_thought_idx, answer_idx + 1)
    h.check(
      'single-line live thinking preview shows immediately with latest line',
      stream_th_lines[stream_thought_idx],
      'thought  second live thought'
    )
    h.ok('live thinking stays single line (no indented tail)', not vim.tbl_contains(stream_th_lines, '  first line'))

    -- Short streamed thinking disappears immediately when finalized under threshold
    tr:stream_clear('thinking')
    feed({ type = 'thinking', text = 'first line\nsecond live thought', duration_ms = 500 })
    h.ok(
      'short streamed thinking hidden immediately after finalizing',
      not vim
        .iter(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
        :any(function(l) return vim.startswith(l, 'thought') end)
    )

    tr:stream_delta('thinking', 'first line\nsecond live thought', lay:spaced('thinking'))
    tr:stream_delta('thinking', '\n\n**Checking layout**\n\ndetails here\n\n**Updating stream**\n\nmore detail')
    tr:stream_flush()
    local heading_th_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    h.check(
      'live thinking preview prefers latest bold heading',
      heading_th_lines[stream_thought_idx],
      'thought  Updating stream'
    )

    tr:stream_clear('thinking')
    tr:stream_delta('thinking', ('x'):rep(150), lay:spaced('thinking'))
    tr:stream_flush()
    local long_th_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    h.ok('long live thinking preview truncated with ellipsis', vim.endswith(long_th_lines[stream_thought_idx], '…'))
    h.ok(
      'long live thinking preview fits default width',
      vim.fn.strdisplaywidth(long_th_lines[stream_thought_idx]) <= 100
    )

    feed({ type = 'thinking', text = big_p1, duration_ms = 3000 })
    feed({ type = 'thinking', text = 'part 2', duration_ms = 2000 })
    local th_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    h.ok('thinking part 1 present', vim.tbl_contains(th_lines, '  Para 1.'))
    h.ok('thinking part 2 appended', vim.tbl_contains(th_lines, '  part 2'))
    local thought_headers = vim.tbl_filter(function(l) return vim.startswith(l, 'thought') end, th_lines)
    h.check('single joined thought header', #thought_headers, 1)
    h.check('joined header updated duration with preview', thought_headers[1], 'thought for 5s · Para 1.')
    local final_ans_idx, final_th_idx
    for i, l in ipairs(th_lines) do
      if l == 'final answer' then final_ans_idx = i end
      if vim.startswith(l, 'thought') then final_th_idx = i end
    end
    h.check('committed thinking after text has no blank line', final_th_idx, final_ans_idx + 1)

    -- Categorized phase with failure pinned, 3 reads -> compressed directory tree (jump-only), short thinking ignored
    feed({
      type = 'tool_call',
      id = 't_r1',
      name = 'read',
      args = { path = 'lua/otto/view/init.lua', offset = 1, limit = 50 },
    })
    feed({
      type = 'tool_result',
      id = 't_r1',
      status = 'ok',
      output = '1: a',
      details = { path = 'lua/otto/view/init.lua', offset = 1, lines_read = 50, total_lines = 200 },
    })
    feed({ type = 'thinking', text = 'short bridge thought under threshold', duration_ms = 500 })
    feed({
      type = 'tool_call',
      id = 't_r2',
      name = 'read',
      args = { path = 'lua/otto/view/ui/footer.lua', offset = 10, limit = 20 },
    })
    feed({
      type = 'tool_result',
      id = 't_r2',
      status = 'ok',
      output = '10: b',
      details = { path = 'lua/otto/view/ui/footer.lua', offset = 10, lines_read = 20, total_lines = 200 },
    })
    feed({
      type = 'tool_call',
      id = 't_r3',
      name = 'read',
      args = { path = 'lua/otto/view/ui/commands.lua', offset = 5, limit = 15 },
    })
    feed({
      type = 'tool_result',
      id = 't_r3',
      status = 'ok',
      output = '5: c',
      details = { path = 'lua/otto/view/ui/commands.lua', offset = 5, lines_read = 15, total_lines = 200 },
    })
    feed({
      type = 'tool_call',
      id = 't_fail',
      name = 'bash',
      args = { command = 'nvim --headless test', description = 'Run tests' },
    })
    feed({ type = 'tool_result', id = 't_fail', status = 'error', output = 'FAIL spec', details = { exit_code = 1 } })

    local phase_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local fail_row, read_row, footer_row, thought_row
    for i, l in ipairs(phase_lines) do
      if l:find('nvim --headless test', 1, true) then fail_row = i - 1 end
      if l == 'read 3 files, 1 failed' then read_row = i - 1 end
      if l:find('footer.lua:10-29', 1, true) then footer_row = i - 1 end
      if l == 'thought for 5s · Para 1.' then thought_row = i - 1 end
    end
    h.ok('unified summary rendered above failure', fail_row ~= nil and read_row ~= nil and read_row < fail_row)
    h.ok('flat read entry rendered footer.lua:10-29', footer_row ~= nil)
    h.ok(
      'thinking, reads, and failure appear in chronological call order',
      thought_row ~= nil and read_row < thought_row and thought_row < footer_row and footer_row < fail_row
    )
    local target = tr:target_at(footer_row)
    h.check('jump target path on read line', target and target.path, 'lua/otto/view/ui/footer.lua')
    h.check('jump target lnum on read line', target and target.lnum, 10)
    local read_deferred = vim.tbl_filter(function(f) return f.top == read_row + 1 end, tr.deferred_folds)
    local read_closed = vim.tbl_filter(function(f) return f.top == read_row + 1 end, tr.folds)
    h.check('unified group stays open in deferred_folds during turn', #read_deferred, 1)
    h.check('unified group not folded yet during turn', #read_closed, 0)
    local nested_in_read = vim.tbl_filter(
      function(f) return f.nested and f.top > read_row + 1 and f.bottom <= read_deferred[1].bottom end,
      tr.folds
    )
    h.check('failure and thinking entries have nested folds', #nested_in_read, 2)
    local fail_folds = vim.tbl_filter(function(f) return f.top == fail_row + 1 end, tr.folds)
    h.check('failure item is folded', #fail_folds, 1)
    h.check('failure fold is nested', fail_folds[1].nested, true)

    -- Turn end "Worked for" sits directly above the separator with no trailing blank line
    feed({ type = 'turn_end', status = 'done', duration_ms = 5000, at = 1700000000000 })
    local end_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local sep_ns = vim.api.nvim_get_namespaces()['otto.separators']
    local sep_marks = vim.api.nvim_buf_get_extmarks(bufnr, sep_ns, 0, -1, {})
    h.check('single separator mark', #sep_marks, 1)
    local sep_row = sep_marks[1][2]
    h.check('separator directly above input', sep_row, input.row(bufnr) - 1)
    h.ok('worked line sits directly above separator', vim.startswith(end_lines[sep_row], 'worked for 5s'))

    -- Group folds remain open after turn_end until a new turn (user prompt) starts
    local still_deferred = vim.tbl_filter(function(f) return f.top == read_row + 1 end, tr.deferred_folds)
    h.check('group fold stays open after turn_end', #still_deferred, 1)

    feed({ type = 'user', text = 'next turn' }, 10)
    local closed_after_next_turn = vim.tbl_filter(function(f) return f.top == read_row + 1 end, tr.folds)
    h.check('deferred_folds cleared on new turn', #tr.deferred_folds, 0)
    h.check('group fold collapsed on new turn', #closed_after_next_turn, 1)

    -- Bash commands appear flat under top-level summary; short single-line commands show directly instead of description
    feed({
      type = 'tool_call',
      id = 'b1',
      name = 'bash',
      args = { command = 'git status', description = 'Check git status' },
    })
    feed({ type = 'tool_result', id = 'b1', status = 'ok', output = 'clean' })
    local long_cmd = 'echo ' .. ('x'):rep(150)
    feed({ type = 'tool_call', id = 'b2', name = 'bash', args = { command = long_cmd, description = 'Run long check' } })
    feed({ type = 'tool_result', id = 'b2', status = 'ok', output = 'done' })
    feed({
      type = 'tool_call',
      id = 'b3',
      name = 'bash',
      args = { command = 'echo a\necho b', description = 'Print two lines' },
    })
    feed({ type = 'tool_result', id = 'b3', status = 'ok', output = 'a\nb' })
    local cmd_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local joined_cmds = table.concat(cmd_lines, '\n')
    h.ok('bash commands summarized at top level', vim.tbl_contains(cmd_lines, 'ran 3 commands'))
    h.ok('short bash command shown directly', vim.tbl_contains(cmd_lines, '$ git status'))
    h.ok('short bash description hidden', joined_cmds:find('Check git status', 1, true) == nil)
    h.check(
      'short bash command not duplicated in body',
      #vim.tbl_filter(function(l) return l:find('git status', 1, true) ~= nil end, cmd_lines),
      1
    )
    h.ok('long bash command uses description', vim.tbl_contains(cmd_lines, '$ Run long check'))
    h.ok('long bash command included in body', vim.tbl_contains(cmd_lines, '  ' .. long_cmd))
    h.ok('multiline bash command uses description', vim.tbl_contains(cmd_lines, '$ Print two lines'))
    h.ok('multiline bash command included in body', vim.tbl_contains(cmd_lines, '  echo a'))

    tr:close()
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
)

h.scope('view lifecycle, footer/winbar registries, live bash output, abort restore', function()
  local stub_id = 'view_test_provider'
  llm.register({
    id = stub_id,
    models = {
      { id = 'stub-m', context_window = 100000, max_output = 4096, efforts = { 'low', 'high' } },
    },
    call = function(_, _, _, _, stream)
      stream:text('ok')
      return nil
    end,
  })
  tools.register_builtins()

  config.setup({
    model = stub_id .. '/stub-m',
    effort = 'low',
    view = {
      keymaps = { ['<c-s>'] = false },
    },
  })
  h.check('config normalized <c-s> to false', config.view.keymaps['<C-S>'], false)

  local attach_count, detach_count = 0, 0
  local group = vim.api.nvim_create_augroup('otto_view_lifecycle_test', { clear = true })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'OttoViewAttach',
    callback = function() attach_count = attach_count + 1 end,
  })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'OttoViewDetach',
    callback = function() detach_count = detach_count + 1 end,
  })

  local ok, err = pcall(h.run, function()
    local sess = session.new({ name = 'demo', persist = false, root_id = 'root_x' })
    local m, eff = sess:model()
    h.check('session.new defaults model from config', m, stub_id .. '/stub-m')
    h.check('session.new defaults effort from config', eff, 'low')
    h.check('session stores root_id', sess.root_id, 'root_x')

    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(bufnr, uri.for_session(sess))
    view_mod.load(bufnr)

    local view = buffers.get(bufnr)
    h.ok('view attached synchronously for live session', view ~= nil)
    h.check('OttoViewAttach fired', attach_count, 1)

    -- Extensible session metadata segment
    meta.register('tasks_test', {
      priority = 45,
      render = function() return { { 'tasks: ', 'OttoWinbarLabel' }, { '2/3', 'Normal' } } end,
    })
    local bar = meta.statusline(view)
    h.ok('meta renders name', bar:find('demo', 1, true) ~= nil)
    h.ok('meta omits icon', bar:find('󰚩', 1, true) == nil)
    h.ok('meta omits verbose labels', bar:find('model: ', 1, true) == nil and bar:find('effort: ', 1, true) == nil)
    h.ok('meta uses dot separator', bar:find(' · ', 1, true) ~= nil)
    h.ok('meta renders model:effort', bar:find(stub_id .. '/stub-m:low', 1, true) ~= nil)
    h.ok('meta renders custom segment', bar:find('tasks: ', 1, true) ~= nil and bar:find('2/3', 1, true) ~= nil)
    local meta_ns = vim.api.nvim_get_namespaces()['otto.separator.meta']
    local empty_meta = vim.api.nvim_buf_get_extmarks(bufnr, meta_ns, 0, -1, { details = true })
    h.check('empty buffer shows separator meta on row 0', empty_meta[1][2], 0)
    h.check('separator meta right_align', empty_meta[1][4].virt_text_pos, 'right_align')
    local unnamed_sess = session.new({ persist = false })
    local unnamed_bar = meta.statusline({ session = unnamed_sess })
    h.ok('meta omits unnamed session id', unnamed_bar:find(unnamed_sess.id, 1, true) == nil)
    h.ok('meta omits icon for unnamed session', unnamed_bar:find('󰚩', 1, true) == nil)
    meta.unregister('tasks_test')

    -- Context renders token count instead of percentage, and model omits :effort when effort is nil
    local function meta_joined(model_ref, effort, tokens)
      local fake_view = {
        session = {
          name = function() return nil end,
          model = function() return model_ref, effort end,
          context_tokens = function() return tokens end,
          cost = function() return nil end,
        },
      }
      return table.concat(vim.tbl_map(function(c) return c[1] end, meta.chunks(fake_view)), '')
    end
    h.check('meta model without effort', meta_joined('p/m', nil, nil), 'p/m')
    h.check('meta model:effort with small token count', meta_joined('p/m', 'high', 512), 'p/m:high · 512')
    h.check('meta token count k with decimal', meta_joined('p/m', 'high', 12345), 'p/m:high · 12.3k')
    h.check('meta token count k whole', meta_joined('p/m', 'high', 12000), 'p/m:high · 12k')
    h.check('meta token count >= 100k', meta_joined('p/m', 'high', 128400), 'p/m:high · 128k')
    h.check('meta token count M', meta_joined('p/m', 'high', 1200000), 'p/m:high · 1.2M')

    -- Extensible footer section + live bash output preview + queue
    footer.register('tasks_footer_test', {
      priority = 15,
      render = function() return { { { '● custom task', 'OttoStatus' } } } end,
    })
    sess:emit({ type = 'tool_call', id = 'tc1', name = 'bash', args = { command = 'echo hi' } })
    sess:emit({ type = 'delta', kind = 'tool_result', id = 'tc1', text = '\27[32mhello\27[0m\nworld\n' })
    sess.queue:set({
      steer = { { type = 'prompt', data = { text = 'steer msg' } } },
      follow_up = { { type = 'compact', data = {} }, { type = 'wake', data = { event_idx = 1 } } },
    })
    view.footer:draw()

    local footer_ns = vim.api.nvim_get_namespaces()['otto.footer']
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, footer_ns, 0, -1, { details = true })
    h.ok('footer virt_lines extmark set', #marks == 1)
    local flat = {}
    for _, vline in ipairs(marks[1][4].virt_lines or {}) do
      local parts = {}
      for _, c in ipairs(vline) do
        parts[#parts + 1] = c[1]
      end
      flat[#flat + 1] = table.concat(parts)
    end
    local joined = table.concat(flat, '\n')
    h.check('running tool header is not indented', flat[1], '$ echo hi')
    h.check('live bash preview indented by 2 spaces', flat[2], '  hello')
    h.ok('footer renders custom section', joined:find('custom task', 1, true) ~= nil)
    h.ok(
      'footer strips ANSI in live bash preview',
      joined:find('hello', 1, true) ~= nil and not joined:find('\27', 1, true)
    )
    h.ok('footer renders queued prompt', joined:find('steer msg', 1, true) ~= nil)
    h.ok('footer renders queued compact', joined:find('[compact]', 1, true) ~= nil)
    h.ok('footer hides internal wake item', joined:find('wake', 1, true) == nil)
    footer.unregister('tasks_footer_test')

    -- Running status after a prompt has a blank line after the prompt and sits directly above the separator
    sess:emit({ type = 'tool_result', id = 'tc1', status = 'ok', output = 'ok' })
    sess.queue:set({ steer = {}, follow_up = {} })
    sess:emit({ type = 'user', text = 'Prompt' })
    sess:emit({ type = 'status', status = 'running' })
    view.footer:draw()
    local sep_ns = vim.api.nvim_get_namespaces()['otto.separators']
    local sep_marks = vim.api.nvim_buf_get_extmarks(bufnr, sep_ns, 0, -1, {})
    local meta_marks = vim.api.nvim_buf_get_extmarks(bufnr, meta_ns, 0, -1, { details = true })
    h.check('separator meta moved onto separator row', meta_marks[1][2], sep_marks[1][2])
    h.check('separator meta priority above overlay', meta_marks[1][4].priority, 5000)
    local meta_text = table.concat(vim.tbl_map(function(c) return c[1] end, meta_marks[1][4].virt_text), '')
    h.check('separator meta format', meta_text, ' demo · ' .. stub_id .. '/stub-m:low ─')
    sess:emit({ type = 'usage', input = 12000, output = 345 })
    local usage_meta_marks = vim.api.nvim_buf_get_extmarks(bufnr, meta_ns, 0, -1, { details = true })
    local usage_meta_text = table.concat(vim.tbl_map(function(c) return c[1] end, usage_meta_marks[1][4].virt_text), '')
    h.check('separator meta with token count', usage_meta_text, ' demo · ' .. stub_id .. '/stub-m:low · 12.3k ─')
    local status_ns = vim.api.nvim_get_namespaces()['otto.separator.status']
    local status_marks = vim.api.nvim_buf_get_extmarks(bufnr, status_ns, 0, -1, { details = true })
    h.check('separator status anchored on separator row', status_marks[1][2], sep_marks[1][2])
    h.check('separator status priority above meta', status_marks[1][4].priority, 5001)
    h.check('OttoStatus links to Normal', vim.api.nvim_get_hl(0, { name = 'OttoStatus', link = true }).link, 'Normal')
    local running_footer_marks = vim.api.nvim_buf_get_extmarks(bufnr, footer_ns, 0, -1, { details = true })
    h.check('one blank line above separator while running', #(running_footer_marks[1][4].virt_lines or {}), 1)
    h.check('blank line above separator is empty', #(running_footer_marks[1][4].virt_lines[1] or {}), 0)

    -- Status timer preserves total elapsed turn duration across thinking <-> running transitions and resets on turn_end
    local function status_text()
      local sm = vim.api.nvim_buf_get_extmarks(bufnr, status_ns, 0, -1, { details = true })
      local vt = sm[1] and sm[1][4].virt_text or {}
      local raw = table.concat(vim.tbl_map(function(c) return c[1] end, vt), '')
      return (raw:gsub('^─ ', ''):gsub(' $', ''))
    end
    h.ok('status line rendered without spinner', status_text():find('^running ') ~= nil)
    sess.turn_started_at = vim.uv.now() - 11500
    sess:emit({ type = 'status', status = 'thinking' })
    h.check('thinking preserves turn elapsed duration', status_text(), 'thinking 12s')
    sess:emit({ type = 'status', status = 'running' })
    h.check('running preserves turn elapsed duration', status_text(), 'running 12s')
    sess.turn_started_at = vim.uv.now() - 24500
    view.footer:draw()
    h.check('session.turn_started_at drives elapsed duration', status_text(), 'running 25s')
    sess:emit({ type = 'status', status = 'compacting' })
    h.check('compacting shows compaction duration instead of turn duration', status_text(), 'compacting 1s')
    sess.status_since = vim.uv.now() - 2500
    view.footer:draw()
    h.check('compacting counts its own duration', status_text(), 'compacting 3s')
    sess:emit({ type = 'status', status = 'thinking' })
    h.check('returning to thinking resumes turn elapsed duration', status_text(), 'thinking 25s')
    sess:emit({ type = 'turn_end', status = 'done', duration_ms = 25000 })
    sess:emit({ type = 'status', status = 'running' })
    h.check('new turn after turn_end resets elapsed duration', status_text(), 'running 1s')
    sess:emit({ type = 'retry', attempt = 1, max = 3, delay_ms = 2000, err = { kind = 'rate_limit' } })
    h.ok(
      'retry state stored on session and rendered',
      sess.retry ~= nil and status_text():find('^retrying %(1/3%)') ~= nil
    )
    sess:emit({ type = 'delta', kind = 'assistant', text = 'hi' })
    h.check('non-tool delta clears session.retry', sess.retry, nil)
    sess:emit({ type = 'status', status = 'idle' })
    h.check('separator status cleared when idle', #vim.api.nvim_buf_get_extmarks(bufnr, status_ns, 0, -1, {}), 0)
    h.check('blank line above separator cleared when idle', #vim.api.nvim_buf_get_extmarks(bufnr, footer_ns, 0, -1, {}), 0)

    -- Background calls render above the separator while waiting is in the separator, and clear on final tool_result
    local bg_at = require('otto.util').epoch_ms() - 94500
    sess:emit({ type = 'tool_call', id = 'bg1', name = 'bash', args = { command = 'sleep 99' }, at = bg_at })
    sess:emit({ type = 'tool_result', id = 'bg1', status = 'background', output = 'Started background command' })
    sess.background_tasks['bg1'] = true --[[@as any]]
    h.check('session:background_calls returns active background call', #sess:background_calls(), 1)
    sess:emit({ type = 'status', status = 'waiting' })
    view.footer:draw()
    h.ok('waiting status present in separator', status_text():find('^waiting ') ~= nil)
    local bg_marks = vim.api.nvim_buf_get_extmarks(bufnr, footer_ns, 0, -1, { details = true })
    local bg_lines = vim.tbl_map(function(vl)
      return table.concat(vim.tbl_map(function(c) return c[1] end, vl), '')
    end, bg_marks[1][4].virt_lines or {})
    h.check('background call rendered above separator', bg_lines[2], '$ sleep 99  background  1m 35s')
    -- Final tool_result clears session:background_calls() immediately even before background_tasks[id] is cleared
    sess:emit({ type = 'tool_result', id = 'bg1', status = 'ok', output = 'done' })
    h.check('session:background_calls cleared on final tool_result', #sess:background_calls(), 0)
    local after_bg_marks = vim.api.nvim_buf_get_extmarks(bufnr, footer_ns, 0, -1, { details = true })
    local after_bg_joined = table.concat(
      vim.tbl_map(function(vl)
        return table.concat(vim.tbl_map(function(c) return c[1] end, vl), '')
      end, after_bg_marks[1] and after_bg_marks[1][4].virt_lines or {}),
      '\n'
    )
    h.ok('background call cleared immediately on final tool_result', after_bg_joined:find('sleep 99', 1, true) == nil)
    sess.background_tasks['bg1'] = nil
    sess:emit({ type = 'status', status = 'idle' })

    -- Queue restored event restores only prompt items into input (ignores compact)
    input.set(bufnr, '')
    sess:emit({
      type = 'queue',
      steer = {},
      follow_up = {},
      restored = {
        { type = 'prompt', data = { text = 'recovered prompt' } },
        { type = 'compact', data = {} },
      },
    })
    h.check('restored only prompt text', input.get(bufnr), 'recovered prompt')

    -- Leading `/` is submitted as a normal prompt (no slash command dispatch)
    local ran_cmd = false
    commands.register({
      name = 'test_slash_cmd',
      description = 'Test slash',
      run = function() ran_cmd = true end,
    })
    -- Seed a dummy line above input as prompt_setcallback expects before clear_submitted
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { '/test_slash_cmd hello world' })
    view:submit('/test_slash_cmd hello world')
    h.await_until(function()
      for _, ev in ipairs(sess.events) do
        if ev.type == 'user' and ev.text == '/test_slash_cmd hello world' then return sess.status == 'idle' end
      end
      return false
    end, 2000)
    h.check('leading slash does not dispatch command', ran_cmd, false)
    local submitted_user = false
    for _, ev in ipairs(sess.events) do
      if ev.type == 'user' and ev.text == '/test_slash_cmd hello world' then submitted_user = true end
    end
    h.ok('leading slash submitted as user prompt', submitted_user)
    commands.unregister('test_slash_cmd')

    -- Live bash ctx.on_output emits delta kind='tool_result'
    local seen_bash_delta = {}
    local unsub = sess:subscribe(function(ev)
      if ev.type == 'delta' and ev.kind == 'tool_result' then seen_bash_delta[#seen_bash_delta + 1] = ev.text end
    end)
    local bash = tools.get('bash')
    local bres = bash:execute({ command = 'printf "line1\\nline2\\n"' }, {
      session = sess,
      call_id = 'b_live',
      cwd = sess:cwd(),
      on_output = function(chunk) sess:emit({ type = 'delta', kind = 'tool_result', id = 'b_live', text = chunk }) end,
    })
    unsub()
    h.check('bash live status ok', bres.status, 'ok')
    h.ok('bash emitted live output deltas', table.concat(seen_bash_delta):find('line1', 1, true) ~= nil)

    -- Detach leaves session alive; close shuts down session and deletes buffer
    view:detach()
    h.check('OttoViewDetach fired', detach_count, 1)
    h.check('view removed from buffers on detach', buffers.get(bufnr), nil)
    h.ok('session stays alive after detach', session.get(sess.id) == sess)

    view_mod.load(bufnr)
    local reattached = buffers.get(bufnr)
    h.ok('reattached to still-live session', reattached ~= nil)
    reattached:close()
    h.check('session closed on view:close', session.get(sess.id), nil)
    h.check('buffer deleted on view:close', vim.api.nvim_buf_is_valid(bufnr), false)
  end)

  vim.api.nvim_del_augroup_by_id(group)
  config.setup()
  if not ok then error(err, 0) end
end)

h.scope('streaming markdown, conceal, table pausing, and ftplugin conceal override', function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].buftype = 'prompt'
  vim.fn.prompt_setprompt(bufnr, '')

  local tr = transcript.new(bufnr, function() end)
  local lay = layout.new({ thinking = 'collapsed' })
  for _, op in ipairs(lay:add({ type = 'user', text = 'show report' }, 1)) do
    tr:apply(op)
  end

  local function step(chunk)
    tr:stream_delta('assistant', chunk)
    tr:stream_flush()
  end

  step('Intro **bo')
  step('ld** and [site](https://ex.com)\n\n')
  local sbuf = tr._live.state.highlighter.scratch_buf
  h.ok('stream scratch buffer created', vim.api.nvim_buf_is_valid(sbuf))

  -- Table pauses until a non-table line arrives, then renders formatted
  step('| Metric | Delta |\n')
  h.ok(
    'table header paused during stream',
    not table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'):find('| Metric', 1, true)
  )
  step('| --- | ---: |\n| Speed | +10% |\n')
  h.ok(
    'table rows stay paused until completion',
    not table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'):find('Speed', 1, true)
  )
  step('\nAfter\n\n')
  local after_table = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n')
  h.ok('rendered table header flushed', after_table:find('Metric  Delta', 1, true) ~= nil)
  h.ok(
    'rendered table row flushed',
    after_table:find('Speed', 1, true) ~= nil and after_table:find('+10%', 1, true) ~= nil
  )
  h.ok('raw pipe syntax not leaked', after_table:find('| Metric', 1, true) == nil)
  h.ok('trailing prose flushed', after_table:find('After', 1, true) ~= nil)

  -- False-alarm pipe line pauses briefly then flushes when next line is not a delimiter
  step('| lone pipe\n')
  h.ok(
    'lone pipe pauses pending delimiter check',
    not table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'):find('| lone pipe', 1, true)
  )
  step('plain line\n\n')
  h.ok(
    'lone pipe flushes once non-delimiter arrives',
    table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'):find('| lone pipe', 1, true) ~= nil
  )

  -- Split-token fenced code block with pipe does not pause and gets injected lua highlights + conceal_lines
  step('``')
  step('`lua\nlocal x = 1\n| pipe\n```\n')
  h.ok(
    'pipe inside fenced code block does not pause',
    table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n'):find('| pipe', 1, true) ~= nil
  )

  local stream_ns = vim.api.nvim_get_namespaces()['otto.stream']
  local table_ns = vim.api.nvim_get_namespaces()['otto.stream.tables']
  local smarks = vim.api.nvim_buf_get_extmarks(bufnr, stream_ns, 0, -1, { details = true })
  local tmarks = vim.api.nvim_buf_get_extmarks(bufnr, table_ns, 0, -1, { details = true })
  local has_conceal, has_conceal_lines, has_lua_inj = false, false, false
  for _, m in ipairs(smarks) do
    if m[4].conceal ~= nil then has_conceal = true end
    if m[4].conceal_lines ~= nil then has_conceal_lines = true end
    if m[4].hl_group and m[4].hl_group:find('%.lua$') then has_lua_inj = true end
  end
  local has_tbl_hdr, has_tbl_rule, has_tbl_pos = false, false, false
  for _, m in ipairs(tmarks) do
    if m[4].hl_group == 'OttoTableHeader' then has_tbl_hdr = true end
    if m[4].hl_group == 'OttoTableRule' then has_tbl_rule = true end
    if m[4].hl_group == 'OttoTablePositive' then has_tbl_pos = true end
  end
  h.ok('streaming markdown emits conceal extmarks', has_conceal)
  h.ok('streaming markdown emits conceal_lines for code fences', has_conceal_lines)
  h.ok('streaming markdown highlights injected lua', has_lua_inj)
  h.ok('streaming table applies OttoTableHeader', has_tbl_hdr)
  h.ok('streaming table applies OttoTableRule', has_tbl_rule)
  h.ok('streaming table applies OttoTablePositive', has_tbl_pos)

  -- Prompt input does not conceal while editing
  vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { '**raw input**' })
  highlight.input(bufnr)
  local input_ns = vim.api.nvim_get_namespaces()['otto.input.highlights']
  local input_conceals = vim.tbl_filter(
    function(m) return m[4].conceal ~= nil or m[4].conceal_lines ~= nil end,
    vim.api.nvim_buf_get_extmarks(bufnr, input_ns, 0, -1, { details = true })
  )
  h.check('prompt input emits zero conceal extmarks', #input_conceals, 0)

  -- stream_clear releases scratch buffer and clears both stream namespaces
  tr:stream_clear()
  h.check('scratch buffer deleted on stream_clear', vim.api.nvim_buf_is_valid(sbuf), false)
  h.check('stream_ns cleared', #vim.api.nvim_buf_get_extmarks(bufnr, stream_ns, 0, -1, {}), 0)
  h.check('stream_table_ns cleared', #vim.api.nvim_buf_get_extmarks(bufnr, table_ns, 0, -1, {}), 0)

  tr:close()
  vim.api.nvim_buf_delete(bufnr, { force = true })

  -- Conceal-compensated table alignment: identical column & rule screen alignment at both cl=0 and cl=2
  local abuf = vim.api.nvim_create_buf(false, true)
  vim.bo[abuf].buftype = 'prompt'
  vim.fn.prompt_setprompt(abuf, '')
  vim.api.nvim_win_set_buf(0, abuf)
  vim.wo[0].wrap = false
  vim.wo[0].number = false
  vim.wo[0].relativenumber = false
  vim.wo[0].signcolumn = 'no'
  vim.wo[0].statuscolumn = ''
  vim.wo[0].foldcolumn = '0'
  vim.wo[0].concealcursor = 'n'

  local atr = transcript.new(abuf, function() end)
  local alay = layout.new({ thinking = 'collapsed' })
  local md_table = table.concat({
    '| Feature | Status | Delta | Notes |',
    '| --- | --- | ---: | --- |',
    '| **Streaming** | `ok` | **+10%** | [site](https://ex.com) |',
    '| Plain text | pass | -5% | Simple row |',
  }, '\n')

  local function read_screen_rows(count)
    local rows = {}
    local cols = vim.o.columns
    for r = 1, count do
      local chars = {}
      for c = 1, cols do
        chars[c] = vim.fn.screenstring(r, c)
      end
      rows[r] = vim.trim(table.concat(chars))
    end
    return rows
  end

  local expected_cl0 = {
    'Feature         Status        Delta  Notes',
    '──────────────  ────────  ─────────  ──────────────────────',
    '**Streaming**   `ok`       **+10%**  [site](https://ex.com)',
    'Plain text      pass            -5%  Simple row',
  }
  local expected_cl2 = {
    'Feature     Status  Delta  Notes',
    '──────────  ──────  ─────  ──────────',
    'Streaming   ok       +10%  site',
    'Plain text  pass      -5%  Simple row',
  }

  -- Verify live streaming table alignment at both cl=0 and cl=2
  atr:stream_delta('assistant', md_table .. '\n\n')
  atr:stream_flush()
  vim.wo[0].conceallevel = 0
  vim.cmd('redraw!')
  h.check('streaming table aligned at cl=0', read_screen_rows(4), expected_cl0)
  vim.wo[0].conceallevel = 2
  vim.cmd('redraw!')
  h.check('streaming table aligned at cl=2', read_screen_rows(4), expected_cl2)

  -- Verify finalized block table alignment at both cl=0 and cl=2
  for _, op in ipairs(alay:add({ type = 'assistant', text = md_table }, 1)) do
    atr:apply(op)
  end
  vim.wo[0].conceallevel = 0
  vim.cmd('redraw!')
  vim.cmd('redraw!')
  h.check('finalized table aligned at cl=0', read_screen_rows(4), expected_cl0)
  vim.wo[0].conceallevel = 2
  vim.cmd('redraw!')
  h.check('finalized table aligned at cl=2', read_screen_rows(4), expected_cl2)

  atr:close()
  vim.api.nvim_buf_delete(abuf, { force = true })

  -- ftplugin defaults conceallevel = 2 and respects after/ftplugin/otto.lua overrides
  local tmp_rtp = vim.fn.tempname()
  vim.fn.mkdir(tmp_rtp .. '/after/ftplugin', 'p')
  local orig_rtp = vim.o.rtp
  local ok_ft, err_ft = pcall(function()
    vim.cmd('filetype plugin on')
    vim.opt.rtp:append(tmp_rtp .. '/after')

    local b1 = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(0, b1)
    vim.bo[b1].filetype = 'otto'
    vim.api.nvim_exec_autocmds('BufWinEnter', { buffer = b1 })
    h.check('ftplugin enables conceallevel=2 by default', vim.wo.conceallevel, 2)
    vim.api.nvim_buf_delete(b1, { force = true })

    vim.fn.writefile({ 'vim.opt_local.conceallevel = 0' }, tmp_rtp .. '/after/ftplugin/otto.lua')
    local b2 = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(0, b2)
    vim.bo[b2].filetype = 'otto'
    vim.api.nvim_exec_autocmds('BufWinEnter', { buffer = b2 })
    h.check('after/ftplugin/otto.lua overrides conceallevel=0', vim.wo.conceallevel, 0)
    vim.api.nvim_buf_delete(b2, { force = true })
  end)
  vim.o.rtp = orig_rtp
  vim.fn.delete(tmp_rtp, 'rf')
  if not ok_ft then error(err_ft, 0) end
end)

h.scope('fresh session separator and splash screen', function()
  local splash = require('otto.view.ui.splash')
  local orig_localleader = vim.g.maplocalleader
  local orig_leader = vim.g.mapleader
  local orig_splash = config.view.splash

  local ok, err = pcall(function()
    -- Leader formatting
    vim.g.maplocalleader = nil
    h.check('default localleader formats as backslash', splash.format_lhs('<LocalLeader>m'), '\\m')
    vim.g.maplocalleader = ' '
    h.check('space localleader formats as <Space>', splash.format_lhs('<LocalLeader>m'), '<Space>m')
    vim.g.maplocalleader = ','
    h.check('custom localleader formats literally', splash.format_lhs('<LocalLeader><LocalLeader>'), ',,')

    -- Fresh session has separator on row 0, input on row 1, cursor on line 2, and splash above row 0
    local sess = session.new({ persist = false, cwd = vim.fn.getcwd() })
    view_mod.open(sess)
    local view = buffers.find_session(sess.id)
    h.ok('fresh view opened', view ~= nil)

    local bufnr = view.bufnr
    local sep_ns = vim.api.nvim_get_namespaces()['otto.separators']
    local splash_ns = vim.api.nvim_get_namespaces()['otto.splash']
    local sep_marks = vim.api.nvim_buf_get_extmarks(bufnr, sep_ns, 0, -1, {})
    h.check('fresh session has separator', #sep_marks, 1)
    h.check('fresh separator on row 0', sep_marks[1][2], 0)
    h.check('fresh input row is 1', input.row(bufnr), 1)
    h.check('cursor placed on input line 2', vim.api.nvim_win_get_cursor(0)[1], 2)

    local splash_marks = vim.api.nvim_buf_get_extmarks(bufnr, splash_ns, 0, -1, { details = true })
    h.check('splash rendered on fresh session', #splash_marks, 1)
    h.check('splash anchored on separator row 0', splash_marks[1][2], 0)
    h.check('splash uses virt_lines_above', splash_marks[1][4].virt_lines_above, true)

    local text = table.concat(
      vim.tbl_map(function(line)
        return table.concat(vim.tbl_map(function(c) return c[1] end, line), '')
      end, splash_marks[1][4].virt_lines),
      '\n'
    )
    h.ok('splash omits NAME header', text:find('NAME', 1, true) == nil)
    h.ok('splash starts with otto subtitle', vim.startswith(text, 'otto — hyperextensible coding agent for Neovim'))
    h.ok('splash includes KEYMAPS section', text:find('KEYMAPS', 1, true) ~= nil)
    h.ok('splash includes COMMANDS section', text:find('COMMANDS', 1, true) ~= nil)
    h.ok('splash includes ENVIRONMENT section', text:find('ENVIRONMENT', 1, true) ~= nil)
    h.ok('splash expands maplocalleader', text:find(',m', 1, true) ~= nil and text:find(',,', 1, true) ~= nil)

    -- Disabling splash clears splash while keeping separator
    config.view.splash = false
    view:refresh()
    h.check('splash hidden when disabled', #vim.api.nvim_buf_get_extmarks(bufnr, splash_ns, 0, -1, {}), 0)
    h.check('separator kept when splash disabled', #vim.api.nvim_buf_get_extmarks(bufnr, sep_ns, 0, -1, {}), 1)

    -- Re-enable splash, then emit first event and verify splash clears automatically
    config.view.splash = true
    view:refresh()
    h.check('splash restored while empty', #vim.api.nvim_buf_get_extmarks(bufnr, splash_ns, 0, -1, {}), 1)

    sess:emit({ type = 'user', text = 'hello' })
    h.check('splash cleared on first transcript block', #vim.api.nvim_buf_get_extmarks(bufnr, splash_ns, 0, -1, {}), 0)
    local sep_after = vim.api.nvim_buf_get_extmarks(bufnr, sep_ns, 0, -1, {})
    h.ok('separator moved below first block', sep_after[1][2] > 0)

    view:close()
  end)

  vim.g.maplocalleader = orig_localleader
  vim.g.mapleader = orig_leader
  config.view.splash = orig_splash
  if not ok then error(err, 0) end
end)

h.scope('clear command and abort/clear default keymaps', function()
  h.check('<LocalLeader>A maps to abort', config.view.keymaps['<LocalLeader>A'], 'abort')
  h.check('<LocalLeader>C maps to clear', config.view.keymaps['<LocalLeader>C'], 'clear')

  local sess = session.new({
    persist = false,
    cwd = vim.fn.getcwd(),
    name = 'work',
    system = { 'be concise' },
    tools = { 'read', 'bash' },
  })
  view_mod.open(sess)
  local view = buffers.find_session(sess.id)
  sess:emit({ type = 'user', text = 'old message' })

  commands.run(view, 'clear')
  h.wait_until(function()
    local cur = buffers.current()
    return cur ~= nil and cur.session.id ~= sess.id
  end)

  local cleared = buffers.current()
  h.ok('clear opened a new session view', cleared ~= nil and cleared.session.id ~= sess.id)
  h.check('clear preserves cwd', cleared.session:cwd(), sess:cwd())
  h.check('clear preserves name', cleared.session:name(), 'work')
  h.check('clear preserves system', cleared.session:system(), { 'be concise' })
  h.check('clear preserves tools', cleared.session:tools(), { 'read', 'bash' })
  h.check('cleared transcript is empty', cleared.transcript:is_empty(), true)

  cleared:close()
  view:close()
end)
