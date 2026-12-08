---README lines, for specs that pin a user-facing list to the code it documents.
local M = {}

---@return string[]
local function read()
  local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2)))))
  return vim.fn.readfile(root .. "/README.md")
end

---Every README line that matches the Lua pattern `pattern`.
---@param pattern string
---@return string[]
function M.lines(pattern)
  return vim.tbl_filter(function(l)
    return l:match(pattern) ~= nil
  end, read())
end

---The backticked names on the one README line that matches `pattern`, sorted.
---@param pattern string
---@return string[]
function M.names(pattern)
  local found = M.lines(pattern)
  assert(#found == 1, ("README has %d lines matching %s, want 1"):format(#found, pattern))
  local names = {}
  for name in found[1]:gmatch("`([%w_]+)`") do
    table.insert(names, name)
  end
  table.sort(names)
  return names
end

return M
