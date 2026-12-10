---Process names, and which configured tool a program name or a process runs.
---
---A process's own words are tried in the order the backend gives them; the interpreter's own name is not one of
---them, as it says nothing about which tool runs. The script is tried last, and only when no other word matched.
local errors = require("sidekick-ultra.errors")
local exec = require("sidekick-ultra.exec")
local procname = require("sidekick-ultra.procname")

local M = {}

---What a tool's `is_proc` is asked about; built only in `matches`.
---@class sidekick_ultra.ProcInfo
---@field pid? integer the process id; absent when the backend sees no pid
---@field cmd string one program name, never a path or a command line: the process's name (see `name`), the basename of
---   its argv0, or for a node or python interpreter the name of the script it runs (see procname). An empty name is never
---   tested.

---Where Linux shows its processes. Specs point it at a directory of their own.
M.PROC_DIR = "/proc"

---@param path string
---@return string? text nil when the file cannot be read (the process is gone)
local function read_file(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local text = file:read("a")
  file:close()
  return text
end

---Whether the process whose /proc directory is `dir` has an address space: the first `statm` field, its size in pages,
---is above zero. A process with an empty cmdline and an address space is inside execve.
---@param dir string
---@return boolean
local function in_exec(dir)
  local size = tonumber(((read_file(dir .. "statm") or ""):match("^%d+")))
  return size ~= nil and size > 0
end

---A process's name: the basename of its argv0 (everything up to the last "/" dropped, as nvim does on macOS), or the
---title a program set over it. On macOS and Windows that is what `nvim_get_proc` reads (`ps -o comm=` on macOS gives
---argv0 whole: a long name, `exec -a foo` and a process title, seen live). On Linux `nvim_get_proc` reads the kernel's
---`comm`, which is cut at 15 bytes, so a program named `averyverylongtoolname` would be `averyverylongto` and match no
---tool. There argv0 is read from `/proc/<pid>/cmdline` instead: it is whole, it is what `exec -a` sets and a process
---title overwrites (as on macOS), and any user can read it. `/proc/<pid>/exe` would not do: it names the file that runs
---(the version-named file Claude Code's `claude` link points to, `node` for a titled node process, the real file for
---`exec -a`), and another user's is unreadable. Only argv0 is kept; the rest of the command line is dropped here.
---
---A process inside execve has no argv yet: from the moment the kernel gives it the new address space until the loader
---has put argv on the new stack, its cmdline reads empty (fs/proc/base.c get_mm_cmdline: `!mm->env_end`; seen live in
---every exec, tens of microseconds, under 3 ms). It runs a program the moment the exec ends, so its name is read once
---the exec has ended: the wait ends when cmdline has bytes, or when the process has no address space left (the exec
---failed and it is exiting) or is gone, and at most after exec.DEFAULT_TIMEOUT_MS. The kernel offers no event for an
---exec that an unprivileged reader can wait on, so the condition is polled. Only an empty cmdline with an address
---space waits; a zombie, an exiting process and a kernel thread have none (`statm` reads zero) and answer at once.
---That wait is a vim.wait, which a fast event (a libuv callback) forbids, so a call there is an error on every OS and
---path, not only mid-exec: call it from vim.schedule.
---@param pid integer
---@return string? name nil when the process is not visible to this nvim, or on Linux has no argv0 (a zombie, a kernel
---   thread), which runs no tool
function M.name(pid)
  if vim.in_fast_event() then
    error(
      "sidekick-ultra: proc.name cannot run in a fast event (a libuv callback): it may wait for an exec in progress; call it from vim.schedule",
      2
    )
  end
  if exec.LINUX then
    local dir = ("%s/%d/"):format(M.PROC_DIR, pid)
    local argv = read_file(dir .. "cmdline")
    if argv == "" and in_exec(dir) then
      vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
        argv = read_file(dir .. "cmdline")
        return argv ~= "" or not in_exec(dir)
      end, 1, true)
    end
    local name = (((argv or ""):match("^[^%z]*") or ""):gsub("^.*/", ""))
    return name ~= "" and name or nil
  end
  local ok, info = pcall(vim.api.nvim_get_proc, pid)
  if ok and type(info) == "table" and type(info.name) == "string" then
    -- MUTANT (temporary commit): strip a trailing .exe when SKU_MUTANT_STRIP_EXE is set.
    if vim.env.SKU_MUTANT_STRIP_EXE then
      return (info.name:gsub("%.exe$", ""))
    end
    return info.name
  end
end

---The one place a user's `is_proc` runs: a throw is a `backend_error` naming the tool, not an answer.
---@param tool sidekick_ultra.Tool
---@param pid? integer
---@param cmd string
---@return boolean? matched
---@return sidekick_ultra.Error? err
function M.matches(tool, pid, cmd)
  if cmd == "" then
    return false
  end
  local ok, answer = pcall(tool.is_proc, { pid = pid, cmd = cmd })
  if not ok then
    return nil, errors.new("backend_error", ("is_proc of tool %s failed: %s"):format(tool.name, tostring(answer)))
  end
  return answer == true
end

---The first tool, in name order, that one of `cmds` satisfies.
---@param configured table<string, sidekick_ultra.Tool>
---@param pid? integer
---@param cmds string[]
---@return string? tool_name
---@return sidekick_ultra.Error? err a failing `is_proc`
function M.find(configured, pid, cmds)
  local names = vim.tbl_keys(configured)
  table.sort(names)
  for _, name in ipairs(names) do
    for _, cmd in ipairs(cmds) do
      local matched, err = M.matches(configured[name], pid, cmd)
      if err then
        return nil, err
      end
      if matched then
        return name
      end
    end
  end
end

---One `ps -p <pid>` call. A failing ps reports the pid, the exit code and the first stderr line, never stdout.
---`ps -p <pid>` for a pid that no longer exists exits 1 and prints nothing on either stream (seen on macOS; the macOS
---man page states no exit status for it). That is a process that ended after nvim read its name, which is ordinary for
---short-lived helpers: it is skipped. Any other failure is an error.
---@param argv string[] a `ps` call for `pid`
---@param pid integer
---@return sidekick_ultra.ExecResult? res the answer of a ps that exited 0; nil when the process is gone or ps failed
---@return sidekick_ultra.Error? err
local function ps_of(argv, pid)
  local res, err = exec.run(argv)
  if not res then
    return nil, err
  end
  if res.code == 1 and res.stdout == "" and res.stderr == "" then
    return nil
  end
  if res.code ~= 0 then
    return nil, exec.result_error(argv, res, ("ps exited with %d for pid %d"):format(res.code, pid))
  end
  return res
end

---The name of the script an interpreter process runs, from one `ps` call. The command line is parsed and dropped.
---@param pid integer
---@return string? script "" when the interpreter runs none; nil when the process is gone
---@return sidekick_ultra.Error? err
local function script_of(pid)
  local argv = { "ps", "-ww", "-o", "args=", "-p", tostring(pid) }
  local res, err = ps_of(argv, pid)
  if not res then
    return nil, err
  end
  local script = procname.program(res.stdout)
  if not script then
    return nil, exec.result_error(argv, res, ("ps printed nothing for pid %d"):format(pid))
  end
  return script
end

---The terminal of process `pid`, from one `ps` call: the foreground process group of its terminal (`tpgid`) and the
---terminal as ps names it, without /dev/ (`ttys005` on macOS, `pts/4` on Linux; with none, a tpgid of 0 and `??` on
---macOS, -1 and `?` on Linux, seen live). A process leads its terminal's foreground group when the tpgid is its pid.
---@param pid integer
---@return { tpgid: integer, tty: string }? term nil when the process is gone
---@return sidekick_ultra.Error? err
function M.terminal(pid)
  local argv = { "ps", "-o", "tpgid=", "-o", "tty=", "-p", tostring(pid) }
  local res, err = ps_of(argv, pid)
  if not res then
    return nil, err
  end
  local tpgid, tty = res.stdout:match("^%s*(%-?%d+)%s+(%S+)%s*$")
  if not tpgid then
    return nil, exec.result_error(argv, res, ("ps printed no terminal for pid %d"):format(pid))
  end
  return { tpgid = tonumber(tpgid), tty = tty }
end

---The bins an npm package maps to `script` in its package.json: npm names a tool's shim (`<tool>.cmd` on Windows) or
---bin-link after its bin, while the script that runs can have any name (`dist/index.js`). Only an absolute script path
---inside a `node_modules/<name>` or `node_modules/@scope/<name>` package (the last node_modules of the path) is looked
---up, and only that package.json's `bin` and `name` are read: a string bin is named after the package without its
---scope. An unreadable or invalid package.json, or a script no bin maps, gives none.
---@param script string
---@return string[] names
local function bin_names(script)
  if vim.fn.isabsolutepath(script) == 0 then
    return {}
  end
  local parts = vim.split(script, "[/\\]")
  local at
  for i = #parts, 1, -1 do
    if parts[i] == "node_modules" then
      at = i
      break
    end
  end
  local root = at and parts[at + 1] and (parts[at + 1]:sub(1, 1) == "@" and at + 2 or at + 1)
  if not root or root >= #parts then
    return {}
  end
  local file = io.open(table.concat(parts, "/", 1, root) .. "/package.json", "r")
  if not file then
    return {}
  end
  local text = file:read("a")
  file:close()
  local ok, pkg = pcall(vim.json.decode, text or "")
  if not ok or type(pkg) ~= "table" then
    return {}
  end
  local rel = table.concat(parts, "/", root + 1)
  local function maps(path)
    return type(path) == "string" and (path:gsub("\\", "/"):gsub("^%./", "")) == rel
  end
  local names = {}
  if type(pkg.bin) == "string" and type(pkg.name) == "string" and maps(pkg.bin) then
    table.insert(names, pkg.name:match("[^/]+$"))
  elseif type(pkg.bin) == "table" then
    for name, path in pairs(pkg.bin) do
      if type(name) == "string" and maps(path) then
        table.insert(names, name)
      end
    end
    table.sort(names)
  end
  return names
end

---The configured tool that process `pid`, known by `words`, runs.
---@param configured table<string, sidekick_ultra.Tool>
---@param pid integer
---@param words string[] names of the process, in the order the backend gives them (rex gives argv0 before its `name`,
---   because rex's `name` for Claude Code is its version, the name of the executable its `claude` symlink points to,
---   while its argv0 is "claude")
---@param script? string the path of the script the interpreter runs, when the backend reports one (rex's script,
---   herdr's argv); without one it is read from the command line with one `ps` call, which Windows does not have:
---   there it is not found
---@return string? tool_name
---@return sidekick_ultra.Error? err a failing ps or `is_proc`
function M.tool_of(configured, pid, words, script)
  if next(configured) == nil then
    return nil
  end
  local cmds, interpreter = {}, false
  for _, word in ipairs(words) do
    if procname.is_interpreter(word) then
      interpreter = true
    else
      table.insert(cmds, word)
    end
  end
  local name, err = M.find(configured, pid, cmds)
  if name or err or not interpreter then
    return name, err
  end
  local name_of_script, script_err
  if script then
    return M.find(configured, pid, vim.list_extend({ procname.script_name(script) or "" }, bin_names(script)))
  elseif exec.WINDOWS then
    return nil
  else
    name_of_script, script_err = script_of(pid)
    if not name_of_script then
      return nil, script_err
    end
  end
  return M.find(configured, pid, { name_of_script })
end

return M
