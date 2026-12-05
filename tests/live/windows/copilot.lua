-- Windows diagnosis of copilot under herdr (diag branch only, never merged).
-- nvim --headless -u NONE -i NONE -l copilot.lua <repo> <out> <herdr dir> <label> [pane]
-- Without a pane it starts copilot as :SidekickUltra start does; with one it discovers the copilot that pane's shell
-- ran. Then it sends as a send does, retrying while copilot starts, and logs what herdr and nvim see in front.
local repo, out, herdr_dir, label, pane = arg[1], arg[2], arg[3], arg[4], arg[5]
-- The runner's herdr is not on the PATH a pane inherits; a user's installed herdr is.
vim.env.PATH = herdr_dir .. ";" .. vim.env.PATH
vim.opt.rtp:prepend(repo)
local file = assert(io.open(out, "a"))
-- Every value by position, so a nil before an error does not hide the error.
local function log(name, ...)
  local n, vals = select("#", ...), {}
  for i = 1, n do
    vals[i] = vim.inspect((select(i, ...)))
  end
  file:write(("%s %s: [%s]\n"):format(label, name, table.concat(vals, " | ")))
  file:flush()
end
local function step(name, fn)
  local res = { pcall(fn) }
  log(name, unpack(res))
  return unpack(res, 2)
end

require("sidekick-ultra").setup({
  keys = false,
  herdr = { enabled = true },
  rex = { enabled = false },
  tmux = { enabled = false },
  zellij = { enabled = false },
})
local herdr = require("sidekick-ultra.backends.herdr")
local registry = require("sidekick-ultra.registry")
local tool = require("sidekick-ultra.tools").get("copilot")

log("env", vim.env.HERDR_PANE_ID, vim.env.TERM_PROGRAM, vim.version().minor)
log("exepath", vim.fn.exepath("copilot"), vim.fn.exepath("herdr"), vim.fn.exepath("node"))
log("PATH", vim.env.PATH)
step("herdr.available", function()
  return herdr.available()
end)
step("pane list", function()
  local res = vim.system({ "herdr", "pane", "list" }, { text = true }):wait(20000)
  return res.code, res.stdout, res.stderr
end)
step("start_backend", function()
  local backend, err = registry.start_backend()
  return backend and backend.name, err
end)

local function front(pane_id)
  local res = vim.system({ "herdr", "pane", "process-info", "--pane", pane_id }, { text = true }):wait(20000)
  local ok, decoded = pcall(vim.json.decode, res.stdout or "")
  local info = ok and type(decoded) == "table" and decoded.result and decoded.result.process_info or {}
  local procs = {}
  for _, p in ipairs(info.foreground_processes or {}) do
    local children = vim.F.npcall(vim.api.nvim_get_proc_children, p.pid) or {}
    table.insert(procs, {
      pid = p.pid,
      argv = p.argv,
      name = p.name,
      fg_group = info.foreground_process_group_id,
      shell_pid = info.shell_pid,
      children = vim.tbl_map(function(c)
        return (vim.F.npcall(vim.api.nvim_get_proc, c) or {}).name or c
      end, children),
    })
  end
  return procs
end

local function try_send(session)
  for i = 1, 8 do
    local ok, err = herdr.send(session, "sku-hello", tool)
    log("send " .. i, ok ~= nil, err and err.msg)
    if ok then
      break
    end
    log("front " .. i, front(session.pane_id))
    vim.wait(5000)
  end
end

if pane then
  step("herdr.list", function()
    return herdr.list(require("sidekick-ultra.tools").all())
  end)
  local sessions = registry.discover() or {}
  log(
    "discover",
    vim.tbl_map(function(s)
      return s.id .. "=" .. s.tool
    end, sessions)
  )
  for _, s in ipairs(sessions) do
    if s.pane_id == pane then
      try_send(s)
    end
  end
else
  local session = step("registry.start(copilot)", function()
    return registry.start(tool)
  end)
  if type(session) == "table" then
    try_send(session)
  end
end
file:write(label .. " DONE\n")
file:close()
