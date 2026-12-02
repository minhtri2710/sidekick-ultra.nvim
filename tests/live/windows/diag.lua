-- Windows diagnosis driver: nvim --headless -u NONE -i NONE -l diag.lua <cfg.json> <phase>
-- Every step is logged as STEP (returned) or THROW (raised), with what it returned. Nothing stops a phase.
local cfg = vim.json.decode(table.concat(vim.fn.readfile(arg[1]), "\n"))
local phase = arg[2]
vim.opt.rtp:prepend(cfg.repo)
local out = cfg.out .. "/" .. phase .. ".txt"

local function log(line)
  local file = assert(io.open(out, "a"))
  file:write(line .. "\n")
  file:close()
end

local function step(name, fn)
  local ok, a, b = pcall(fn)
  log(
    ("%s %s: %s%s"):format(ok and "STEP" or "THROW", name, vim.inspect(a), b ~= nil and (" | " .. vim.inspect(b)) or "")
  )
  return ok and a or nil, ok and b or nil
end

local function run(argv)
  local res = vim.system(argv, { text = true }):wait(20000)
  return { code = res.code, stdout = res.stdout, stderr = res.stderr }
end

local function find(sessions, id)
  for _, s in ipairs(sessions or {}) do
    if s.id == id then
      return s
    end
  end
end

local backend_name = phase:match("^(%a+)")
local function setup()
  require("sidekick-ultra").setup({
    keys = false,
    herdr = { enabled = backend_name == "herdr" },
    rex = { enabled = backend_name == "rex" },
    tmux = { enabled = false },
    zellij = { enabled = false },
  })
end

log("== phase " .. phase)
step("platform", function()
  return {
    uname = vim.uv.os_uname(),
    version = tostring(vim.version()),
    win32 = vim.fn.has("win32"),
    shell = vim.o.shell,
  }
end)

if phase == "probe" then
  local tmp = cfg.work .. (vim.fn.has("win32") == 1 and "\\" or "/") .. "a.lua"
  vim.fn.writefile({ "return 1" }, tmp)
  vim.cmd.edit(vim.fn.fnameescape(tmp))
  local buf = vim.api.nvim_get_current_buf()
  step("buffer name and cwd", function()
    return { name = vim.api.nvim_buf_get_name(buf), getcwd = vim.fn.getcwd(), work = cfg.work }
  end)
  local location = require("sidekick-ultra.location")
  local path = step("location.path(buf, work)", function()
    return location.path(buf, cfg.work)
  end)
  step("location.path(buf, getcwd)", function()
    return location.path(buf, vim.fn.getcwd())
  end)
  for _, style in ipairs({ "plain", "claude", "escaped" }) do
    step("location.text " .. style, function()
      return location.text(location.line(path or "?", 3, 5), style)
    end)
  end
  step("vim.fs.basename of a Windows argv0", function()
    return vim.fs.basename([[C:\Program Files\nodejs\node.exe]])
  end)
  local procname = require("sidekick-ultra.procname")
  step("procname.is_interpreter", function()
    return { node = procname.is_interpreter("node"), node_exe = procname.is_interpreter("node.exe") }
  end)
  local proc = require("sidekick-ultra.proc")
  step("proc.name(nvim pid)", function()
    return proc.name(vim.fn.getpid())
  end)
  step("proc.ucomm(nvim pid) (ps)", function()
    return proc.ucomm(vim.fn.getpid())
  end)
  local exec = require("sidekick-ultra.exec")
  step("exec.env_prefix + run", function()
    local argv = vim.list_extend(exec.env_prefix({ SKU_A = "1" }), { "cmd", "/c", "echo", "ok" })
    return { argv = argv, result = { exec.run(argv) } }
  end)
  log("DONE")
  return
end

setup()
local backend = require("sidekick-ultra.backends." .. backend_name)
local registry = require("sidekick-ultra.registry")
local tools = require("sidekick-ultra.tools")

step("available", function()
  return { backend.available() }
end)
step("inside", function()
  return {
    inside = backend.inside(),
    TERM_PROGRAM = vim.env.TERM_PROGRAM,
    HERDR_PANE_ID = vim.env.HERDR_PANE_ID,
    REX_SESSION = vim.env.REX_SESSION,
    REX_BLOCK = vim.env.REX_BLOCK,
  }
end)
step("tools installed", function()
  return { claude = tools.installed(tools.get("claude")), codex = tools.installed(tools.get("codex")) }
end)

if phase == "rex-in" then
  step("nvim PATH has the stub dir", function()
    return { path = vim.env.PATH, claude = vim.fn.exepath("claude") }
  end)
  step("nvim environ keys like PATH", function()
    local keys = {}
    for k, v in pairs(vim.fn.environ()) do
      if k:lower() == "path" then
        keys[k] = #v
      end
    end
    return keys
  end)
  step("split from nvim with env = environ(): the new block's PATH", function()
    local bin = select(2, backend.available())
    local inspected =
      vim.json.decode(run({ bin, "--autostart=false", "block", "inspect", vim.env.REX_BLOCK, "--json" }).stdout)
    local argv = { bin, "--autostart=false", "split", "-s", inspected.session_id, "-b", vim.env.REX_BLOCK }
    vim.list_extend(argv, { "--focus=false", "--json", "--", "cmd", "/k", "echo PATH=%PATH%" })
    local res = vim.system(argv, { text = true, env = vim.fn.environ(), clear_env = true }):wait(20000)
    local bid = vim.json.decode(res.stdout).block_ids[1]
    vim.wait(3000)
    return run({ bin, "--autostart=false", "capture", "-s", inspected.session_id, "-b", bid, "--trim" }).stdout
  end)
  step("split from nvim: the new block's PATH", function()
    local bin = select(2, backend.available())
    local inspected =
      vim.json.decode(run({ bin, "--autostart=false", "block", "inspect", vim.env.REX_BLOCK, "--json" }).stdout)
    local sid = inspected.session_id
    local function split(extra)
      local argv = { bin, "--autostart=false", "split", "-s", sid, "-b", vim.env.REX_BLOCK, "--focus=false", "--json" }
      vim.list_extend(argv, extra)
      local res = run(argv)
      local bid = vim.json.decode(res.stdout).block_ids[1]
      vim.wait(3000)
      return run({ bin, "--autostart=false", "capture", "-s", sid, "-b", bid, "--trim" }).stdout
    end
    return {
      plain = split({ "--", "cmd", "/k", "echo PATH=%PATH%" }),
      cwd = split({ "-c", cfg.work, "--", "cmd", "/k", "echo PATH=%PATH%" }),
    }
  end)
end

if phase:match("%-in$") then
  step("start backend", function()
    local chosen, err = registry.start_backend()
    return { chosen and chosen.name, err }
  end)
  local session = step("registry.start(claude)", function()
    return registry.start(tools.get("claude"))
  end)
  if session then
    step("send to started", function()
      return { backend.send(session, "hello-started", tools.get(session.tool)) }
    end)
  end
  log("DONE")
  return
end

if backend_name == "herdr" then
  step("raw pane list", function()
    return run({ "herdr", "pane", "list" })
  end)
  for _, pane in ipairs({ cfg.herdr.claude, cfg.herdr.codex }) do
    step("raw process-info " .. pane, function()
      local res = run({ "herdr", "pane", "process-info", "--pane", pane })
      local ok, decoded = pcall(vim.json.decode, res.stdout)
      local info = ok and decoded.result and decoded.result.process_info
      local procs = {}
      for _, p in ipairs(info and info.foreground_processes or {}) do
        table.insert(
          procs,
          { pid = p.pid, argv0 = p.argv0, name = p.name, nvim_get_proc = vim.F.npcall(vim.api.nvim_get_proc, p.pid) }
        )
      end
      return {
        raw = res,
        shell_pid = info and info.shell_pid,
        fg_group = info and info.foreground_process_group_id,
        procs = procs,
      }
    end)
  end
end
if backend_name == "rex" then
  step("raw ls", function()
    return run({ "rex", "--autostart=false", "ls", "--json" })
  end)
end

local sessions = step("registry.discover", function()
  return registry.discover()
end)
local ids = backend_name == "herdr" and { "herdr:" .. cfg.herdr.claude, "herdr:" .. cfg.herdr.codex }
  or vim.tbl_map(function(s)
    return s.id
  end, sessions or {})
for _, id in ipairs(ids) do
  local session = find(sessions, id)
  log("-- session " .. id .. (session and "" or " NOT DISCOVERED"))
  if session then
    step("attach " .. id, function()
      return registry.attach(session)
    end)
    step("send " .. id, function()
      return { backend.send(session, "hello-win", tools.get(session.tool)) }
    end)
    step("submit " .. id, function()
      return { backend.submit(session) }
    end)
    vim.wait(1500)
    if backend_name == "herdr" then
      step("screen " .. id, function()
        return run({ "herdr", "pane", "read", session.pane_id, "--source", "recent", "--lines", "20" }).stdout
      end)
    else
      step("screen " .. id, function()
        return run({ "rex", "--autostart=false", "capture", "-s", session.session_id, "-b", session.block_id, "--trim" }).stdout
      end)
    end
  end
end
log("DONE")
