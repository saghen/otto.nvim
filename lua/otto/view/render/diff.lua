--- Pure unified diff parser, hunk composer/applier, formatter, and stat helpers.

local M = {}

--- Parse a unified diff string (from `vim.text.diff`) into `otto.DiffLine[]`.
--- @param unified string
--- @return otto.DiffLine[]
function M.parse(unified)
  local diff = {} --- @type otto.DiffLine[]
  local old, new --- @type integer?, integer?
  local old_rem, new_rem = 0, 0
  local trimmed = unified:gsub('\n$', '')
  if trimmed == '' then return diff end
  for _, line in ipairs(vim.split(trimmed, '\n', { plain = true })) do
    local old_start, old_cnt, new_start, new_cnt = line:match('^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@')
    if old_start ~= nil then
      if #diff > 0 then table.insert(diff, { text = '...' }) end
      old, new = tonumber(old_start), tonumber(new_start)
      old_rem = old_cnt ~= '' and tonumber(old_cnt) or 1
      new_rem = new_cnt ~= '' and tonumber(new_cnt) or 1
    elseif old ~= nil and (old_rem > 0 or new_rem > 0) and not vim.startswith(line, '\\') then
      local sign = line == '' and ' ' or line:sub(1, 1)
      if sign == ' ' or sign == '+' or sign == '-' then
        table.insert(diff, {
          sign = sign,
          lnum = sign == '-' and old or new,
          old_lnum = sign ~= '+' and old or nil,
          new_lnum = sign ~= '-' and new or nil,
          text = line:sub(2),
        })
        if sign ~= '+' then
          old = old + 1
          old_rem = old_rem - 1
        end
        if sign ~= '-' then
          new = new + 1
          new_rem = new_rem - 1
        end
      end
    end
  end
  return diff
end

--- @class otto.DiffHunk
--- @field lines otto.DiffLine[]
--- @field old_start integer
--- @field old_end integer
--- @field new_start integer
--- @field new_end integer
--- @field delta integer

--- Split `otto.DiffLine[]` into hunks with exact old/new line spans.
--- @param diff otto.DiffLine[]
--- @return otto.DiffHunk[]?
local function split_hunks(diff)
  local hunks = {} --- @type otto.DiffHunk[]
  local cur = {} --- @type otto.DiffLine[]

  local function flush()
    if #cur == 0 then return true end
    local old_s, old_e, new_s, new_e
    local old_n, new_n = 0, 0
    for _, line in ipairs(cur) do
      if line.sign ~= '+' then
        if line.old_lnum == nil then return false end
        old_s = old_s or line.old_lnum
        old_e = line.old_lnum
        old_n = old_n + 1
      end
      if line.sign ~= '-' then
        if line.new_lnum == nil then return false end
        new_s = new_s or line.new_lnum
        new_e = line.new_lnum
        new_n = new_n + 1
      end
    end
    -- Anchor pure insertion / pure deletion to the opposite coordinate if needed.
    if old_s == nil then
      old_s = new_s or 1
      old_e = old_s - 1
    end
    if new_s == nil then
      new_s = old_s or 1
      new_e = new_s - 1
    end
    table.insert(hunks, {
      lines = cur,
      old_start = old_s,
      old_end = old_e,
      new_start = new_s,
      new_end = new_e,
      delta = new_n - old_n,
    })
    cur = {}
    return true
  end

  for _, line in ipairs(diff) do
    if line.sign == nil then
      if not flush() then return nil end
    else
      table.insert(cur, line)
    end
  end
  if not flush() then return nil end
  return hunks
end

--- Shift `old_lnum`/`new_lnum`/`lnum` on every non-gap diff line, returning a new list.
--- @param lines otto.DiffLine[]
--- @param old_shift integer
--- @param new_shift integer
--- @return otto.DiffLine[]
local function shift_lines(lines, old_shift, new_shift)
  local out = {} --- @type otto.DiffLine[]
  for _, line in ipairs(lines) do
    if line.sign == nil then
      table.insert(out, { text = line.text })
    else
      local o = line.old_lnum and (line.old_lnum + old_shift) or nil
      local n = line.new_lnum and (line.new_lnum + new_shift) or nil
      table.insert(out, {
        sign = line.sign,
        lnum = line.sign == '-' and o or n,
        old_lnum = o,
        new_lnum = n,
        text = line.text,
      })
    end
  end
  return out
end

--- Reconstruct either the A side (`new_start`/`new_end`, skip `'+'`) or C side (`old_start`/`old_end`, skip `'-'`)
--- across `[win_lo, win_hi]` in B coordinates.
--- @param hunks otto.DiffHunk[]
--- @param b_map table<integer, string>
--- @param win_lo integer
--- @param win_hi integer
--- @param start_key 'old_start' | 'new_start'
--- @param end_key 'old_end' | 'new_end'
--- @param skip_sign '+' | '-'
--- @return string
local function reconstruct_side(hunks, b_map, win_lo, win_hi, start_key, end_key, skip_sign)
  local lines = {} --- @type string[]
  local idx, pos = 1, win_lo
  while pos <= win_hi or idx <= #hunks do
    local hunk = hunks[idx]
    if hunk ~= nil and pos >= hunk[start_key] then
      for _, line in ipairs(hunk.lines) do
        if line.sign ~= skip_sign then table.insert(lines, line.text) end
      end
      pos = math.max(pos, hunk[end_key] + 1)
      idx = idx + 1
    elseif pos <= win_hi then
      table.insert(lines, b_map[pos] or '')
      pos = pos + 1
    else
      break
    end
  end
  return #lines > 0 and (table.concat(lines, '\n') .. '\n') or ''
end

--- Append `hunk_lines` to `out`, inserting a `...` gap when `out` is non-empty.
--- @param out otto.DiffLine[]
--- @param hunk_lines otto.DiffLine[]
local function append_hunk(out, hunk_lines)
  if #hunk_lines == 0 then return end
  if #out > 0 then table.insert(out, { text = '...' }) end
  for _, line in ipairs(hunk_lines) do
    table.insert(out, line)
  end
end

--- Compose two consecutive diffs `diff1` (A -> B) and `diff2` (B -> C) into the net diff (A -> C).
--- @param diff1 otto.DiffLine[]
--- @param diff2 otto.DiffLine[]
--- @return otto.DiffLine[]
function M.merge(diff1, diff2)
  if #diff1 == 0 then return vim.deepcopy(diff2) end
  if #diff2 == 0 then return vim.deepcopy(diff1) end

  local hunks1, hunks2 = split_hunks(diff1), split_hunks(diff2)
  if not hunks1 or not hunks2 then
    local fallback = vim.deepcopy(diff1)
    append_hunk(fallback, vim.deepcopy(diff2))
    return fallback
  end

  local out = {} --- @type otto.DiffLine[]
  local i, j = 1, 1
  local a_to_b_shift, b_to_c_shift = 0, 0

  local function overlaps(b_lo, b_hi, lo, hi) return b_lo <= hi + 1 and lo <= b_hi + 1 end

  while i <= #hunks1 or j <= #hunks2 do
    local hunk1, hunk2 = hunks1[i], hunks2[j]
    if hunk2 == nil or (hunk1 ~= nil and hunk1.new_end + 1 < hunk2.old_start) then
      append_hunk(out, shift_lines(hunk1.lines, 0, b_to_c_shift))
      a_to_b_shift = a_to_b_shift + hunk1.delta
      i = i + 1
    elseif hunk1 == nil or hunk2.old_end + 1 < hunk1.new_start then
      append_hunk(out, shift_lines(hunk2.lines, -a_to_b_shift, 0))
      b_to_c_shift = b_to_c_shift + hunk2.delta
      j = j + 1
    else
      -- Gather all connected hunks overlapping in B coordinates
      local cluster1, cluster2 = { hunk1 }, { hunk2 }
      local win_lo = math.min(hunk1.new_start, hunk2.old_start)
      local win_hi = math.max(hunk1.new_end, hunk2.old_end)
      i, j = i + 1, j + 1
      local grew = true
      while grew do
        grew = false
        while i <= #hunks1 and overlaps(hunks1[i].new_start, hunks1[i].new_end, win_lo, win_hi) do
          table.insert(cluster1, hunks1[i])
          win_lo = math.min(win_lo, hunks1[i].new_start)
          win_hi = math.max(win_hi, hunks1[i].new_end)
          i = i + 1
          grew = true
        end
        while j <= #hunks2 and overlaps(hunks2[j].old_start, hunks2[j].old_end, win_lo, win_hi) do
          table.insert(cluster2, hunks2[j])
          win_lo = math.min(win_lo, hunks2[j].old_start)
          win_hi = math.max(win_hi, hunks2[j].old_end)
          j = j + 1
          grew = true
        end
      end

      -- Reconstruct B lines in [win_lo, win_hi]
      local b_map = {} --- @type table<integer, string>
      for _, hunk in ipairs(cluster1) do
        for _, line in ipairs(hunk.lines) do
          if line.sign ~= '-' and line.new_lnum then b_map[line.new_lnum] = line.text end
        end
      end
      for _, hunk in ipairs(cluster2) do
        for _, line in ipairs(hunk.lines) do
          if line.sign ~= '+' and line.old_lnum then b_map[line.old_lnum] = line.text end
        end
      end

      local a_str = reconstruct_side(cluster1, b_map, win_lo, win_hi, 'new_start', 'new_end', '+')
      local c_str = reconstruct_side(cluster2, b_map, win_lo, win_hi, 'old_start', 'old_end', '-')
      local net_unified = vim.text.diff(a_str, c_str, { ctxlen = 3 })
      if net_unified ~= '' then
        append_hunk(out, shift_lines(M.parse(net_unified), win_lo - a_to_b_shift - 1, win_lo + b_to_c_shift - 1))
      end

      for _, hunk in ipairs(cluster1) do
        a_to_b_shift = a_to_b_shift + hunk.delta
      end
      for _, hunk in ipairs(cluster2) do
        b_to_c_shift = b_to_c_shift + hunk.delta
      end
    end
  end

  return out
end

--- Apply `diff` hunks onto `lines` (used when a newly written file is subsequently edited).
--- @param lines string[]
--- @param diff otto.DiffLine[]
--- @return string[]
function M.apply(lines, diff)
  local hunks = split_hunks(diff)
  if not hunks or #hunks == 0 then return vim.deepcopy(lines) end
  local out = {} --- @type string[]
  local cursor = 1
  for _, hunk in ipairs(hunks) do
    while cursor < hunk.old_start and cursor <= #lines do
      table.insert(out, lines[cursor])
      cursor = cursor + 1
    end
    for _, line in ipairs(hunk.lines) do
      if line.sign ~= '-' then table.insert(out, line.text) end
    end
    cursor = math.max(cursor, hunk.old_end + 1)
  end
  while cursor <= #lines do
    table.insert(out, lines[cursor])
    cursor = cursor + 1
  end
  return out
end

--- Format `otto.DiffLine[]` as aligned lines (`+12 code`) and return the first changed line number.
--- @param diff otto.DiffLine[]
--- @return string[]
--- @return integer? first_changed
function M.format(diff)
  local width = 1
  for _, line in ipairs(diff) do
    if line.lnum ~= nil then width = math.max(width, #tostring(line.lnum)) end
  end
  local first
  local lines = vim.tbl_map(function(line)
    if line.sign == nil then return (' '):rep(width + 2) .. line.text end
    if first == nil and line.sign ~= ' ' then first = line.lnum end
    return ('%s%' .. width .. 'd %s'):format(line.sign, line.lnum, line.text)
  end, diff)
  return lines, first
end

--- @param diff otto.DiffLine[]
--- @return integer added
--- @return integer removed
function M.counts(diff)
  local added, removed = 0, 0
  for _, line in ipairs(diff) do
    if line.sign == '+' then
      added = added + 1
    elseif line.sign == '-' then
      removed = removed + 1
    end
  end
  return added, removed
end

--- Build highlighted `+added -removed` diff stat chunks.
--- @param added integer
--- @param removed integer
--- @param created? boolean
--- @return otto.Chunks
function M.stat_chunks(added, removed, created)
  if created and removed == 0 then return { { ('  +%d'):format(added), 'Added' } } end
  if added == 0 and removed == 0 then return { { '  no changes', 'OttoToolDetail' } } end
  return {
    { ('  +%d'):format(added), 'Added' },
    { (' -%d'):format(removed), 'Removed' },
  }
end

--- Append `+added -removed` diff stats onto `header`, returning a copy.
--- @param header otto.Chunks
--- @param diff otto.DiffLine[]
--- @return otto.Chunks
function M.append_stats(header, diff)
  local added, removed = M.counts(diff)
  return vim.list_extend(vim.deepcopy(header), M.stat_chunks(added, removed))
end

return M
