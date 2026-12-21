--- Session buffer URIs: `otto://<id>` for root sessions and `otto://<root_id>/<child_id>` for subagents.

local M = {}

--- @param id string
--- @param root_id? string
--- @return string
function M.format(id, root_id)
  if root_id ~= nil then return ('otto://%s/%s'):format(root_id, id) end
  return 'otto://' .. id
end

--- @param sess otto.Session
--- @return string
function M.for_session(sess) return M.format(sess.id, sess.root_id) end

--- Parse an `otto://` URI into `(id, root_id)`.
--- @param str string
--- @return string? id
--- @return string? root_id
function M.parse(str)
  local root_id, child_id = str:match('^otto://([^/]+)/(.+)$')
  if root_id ~= nil then return child_id, root_id end
  local id = str:match('^otto://([^/]+)$')
  return id, nil
end

--- @param str string
--- @return string? id
function M.id(str) return (M.parse(str)) end

return M
