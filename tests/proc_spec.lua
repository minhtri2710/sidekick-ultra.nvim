local exec = require("sidekick-ultra.exec")
local helper = require("tests.helpers.backend")
local proc = require("sidekick-ultra.proc")

local expect = MiniTest.expect
-- The host's own flag, read before any before_each sets exec.WINDOWS for a row.
local HOST_WINDOWS = exec.WINDOWS

---A tool whose `is_proc` records every ProcInfo it is asked about and says yes to `cmd` only.
---@param seen table[]
---@param cmd? string
---@return sidekick_ultra.Tool
local function tool(seen, cmd)
  return {
    name = cmd or "none",
    is_proc = function(info)
      table.insert(seen, info)
      return info.cmd == cmd
    end,
  }
end

---@param seen table[]
---@return string[]
local function cmds(seen)
  return vim.tbl_map(function(info)
    return info.cmd
  end, seen)
end

describe("proc", function()
  local orig_run, ps_calls, ps_route, windows, linux

  ---@param route table|string the answer of `ps`: a result table, or its stdout
  local function ps(route)
    ps_route = route
  end

  before_each(function()
    -- The ps rows read a stubbed ps on every platform; a row sets exec.WINDOWS to take Windows's path.
    windows, exec.WINDOWS = exec.WINDOWS, false
    linux = exec.LINUX
    orig_run, ps_calls, ps_route = exec.run, {}, nil
    exec.run = function(argv, opts)
      expect.equality(argv[1], "ps")
      table.insert(ps_calls, { argv = argv, opts = opts })
      return type(ps_route) == "string" and { code = 0, stdout = ps_route, stderr = "" } or ps_route
    end
  end)

  after_each(function()
    exec.run, exec.WINDOWS, exec.LINUX = orig_run, windows, linux
  end)

  describe("name", function()
    it("off Linux, is the name nvim reads for a process, and nil for one it cannot see", function()
      exec.LINUX = false
      local pid = vim.uv.os_getpid()
      expect.equality(proc.name(pid), vim.api.nvim_get_proc(pid).name)
      expect.equality(proc.name(2000000000), nil)
    end)

    -- Linux's own name for a process (what nvim_get_proc reads there) is cut at 15 bytes; argv0 is whole.
    it("on Linux, is argv0's basename from /proc/<pid>/cmdline: whole, as exec -a or a process title set it", function()
      exec.LINUX = true
      local orig_dir = proc.PROC_DIR
      proc.PROC_DIR = vim.fn.tempname()
      MiniTest.finally(function()
        vim.fn.delete(proc.PROC_DIR, "rf")
        proc.PROC_DIR = orig_dir
      end)
      local base = 2000000000
      for i, cmdline in ipairs({
        "/opt/bin/averyverylongtoolname\0--flag\0value\0",
        "foo\0/x/loop.sh\0",
        "titled tool\0\0\0\0",
        "nvim",
        "",
      }) do
        vim.fn.mkdir(("%s/%d"):format(proc.PROC_DIR, base + i), "p")
        local file = assert(io.open(("%s/%d/cmdline"):format(proc.PROC_DIR, base + i), "wb"))
        file:write(cmdline)
        file:close()
      end
      expect.equality(
        vim.tbl_map(proc.name, { base + 1, base + 2, base + 3, base + 4, base + 5, base + 6 }),
        { "averyverylongtoolname", "foo", "titled tool", "nvim" }
      )
    end)

    -- Inside execve a process has its new address space before its argv: cmdline reads empty while statm's size is
    -- above 0 (seen live in every exec). A zombie, an exiting process and a kernel thread have no address space: statm
    -- is all zeros. The kernel gives no event for an exec, so `name` waits on the files; vim.wait is replaced, so the
    -- exec ends (or the process exits) exactly when the wait first asks, and records whether the condition then ended
    -- it: a condition that misses the end would make the real wait run to its bound and block nvim.
    it("on Linux, is the program's name once an exec in progress ends; nil at once without an address space", function()
      exec.LINUX = true
      local orig_dir, orig_wait = proc.PROC_DIR, vim.wait
      proc.PROC_DIR = vim.fn.tempname()
      MiniTest.finally(function()
        vim.wait = orig_wait
        vim.fn.delete(proc.PROC_DIR, "rf")
        proc.PROC_DIR = orig_dir
      end)
      local pid = 2000000000
      local function put(file, text)
        vim.fn.mkdir(("%s/%d"):format(proc.PROC_DIR, pid), "p")
        local handle = assert(io.open(("%s/%d/%s"):format(proc.PROC_DIR, pid, file), "wb"))
        handle:write(text)
        handle:close()
      end
      local waits, ends = {}, nil
      vim.wait = function(ms, cond, _, fast_only)
        ends()
        local ended = cond()
        table.insert(waits, { ms, fast_only, ended })
        return ended
      end
      local IN_EXEC, NO_MM = "1 0 0 0 0 1 0\n", "0 0 0 0 0 0 0\n"

      put("cmdline", "")
      put("statm", IN_EXEC)
      ends = function()
        put("cmdline", "/x/bin/plainstub\0/x/loop.sh\0")
        put("statm", "1390 735 678 367 0 444 0\n")
      end
      expect.equality({ proc.name(pid), waits }, { "plainstub", { { exec.DEFAULT_TIMEOUT_MS, true, true } } })

      -- The exec failed: the process exits without a program, and the wait ends with no name.
      put("cmdline", "")
      put("statm", IN_EXEC)
      waits = {}
      ends = function()
        put("statm", NO_MM)
      end
      expect.equality({ proc.name(pid), waits }, { nil, { { exec.DEFAULT_TIMEOUT_MS, true, true } } })

      -- A zombie or a kernel thread: no wait.
      waits = {}
      expect.equality({ proc.name(pid), waits }, { nil, {} })
    end)

    -- proc.name can wait for an exec in progress (vim.wait), which a fast event forbids, so it refuses every call there,
    -- on every path: a wrong caller fails each time, not only when it lands mid-exec. A real uv timer is the fast event.
    it("refuses to run in a fast event (a libuv callback), and answers outside one", function()
      local orig_dir = proc.PROC_DIR
      proc.PROC_DIR = vim.fn.tempname()
      local timer = assert(vim.uv.new_timer())
      MiniTest.finally(function()
        timer:stop()
        timer:close()
        vim.fn.delete(proc.PROC_DIR, "rf")
        proc.PROC_DIR = orig_dir
      end)
      local in_exec, named = 2000000001, 2000000002
      local function put(pid, file, text)
        vim.fn.mkdir(("%s/%d"):format(proc.PROC_DIR, pid), "p")
        local handle = assert(io.open(("%s/%d/%s"):format(proc.PROC_DIR, pid, file), "wb"))
        handle:write(text)
        handle:close()
      end
      put(in_exec, "cmdline", "")
      put(in_exec, "statm", "1 0 0 0 0 1 0\n")
      put(named, "cmdline", "/x/bin/plainstub\0--flag\0")
      local own = vim.uv.os_getpid()
      -- { exec.LINUX, pid }: mid-exec and named through PROC_DIR, then the host path off Linux with nvim's own pid.
      local calls = { { true, in_exec }, { true, named }, { false, own } }

      local outside = {}
      for i = 2, 3 do
        exec.LINUX = calls[i][1]
        table.insert(outside, proc.name(calls[i][2]))
      end
      expect.equality(outside, { "plainstub", vim.api.nvim_get_proc(own).name })

      local results
      timer:start(0, 0, function()
        local got = {}
        for _, call in ipairs(calls) do
          exec.LINUX = call[1]
          local ok, err = pcall(proc.name, call[2])
          table.insert(got, { ok = ok, err = tostring(err) })
        end
        results = got
      end)
      expect.equality(
        vim.wait(1000, function()
          return results ~= nil
        end),
        true
      )
      -- Each case with its error text, so a failure shows what every call did.
      local function refused(res)
        return {
          ok = res.ok,
          refused = res.err:find("proc.name", 1, true) ~= nil and res.err:find("fast event", 1, true) ~= nil,
          err = res.err,
        }
      end
      expect.equality(
        vim.tbl_map(refused, results),
        vim.tbl_map(function(res)
          return { ok = false, refused = true, err = res.err }
        end, results)
      )
    end)

    -- A real process, on the host's own path: on Linux that is /proc, elsewhere nvim_get_proc. The program is this nvim
    -- under another name, which nvim does not care about (sleep can be a multicall binary that does). On Unix it is a
    -- symlink. On Windows a symlink needs a privilege, so it is a copy of nvim.exe with the DLLs beside it that it loads,
    -- and nvim_get_proc names it by its file, extension included. It reads its stdin and writes its stdout through
    -- pipes from this suite. stop() kills it and waits for its exit, then the finally deletes its directory.
    local function long_name(args)
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      local program = dir .. "/averyverylongtoolname" .. (HOST_WINDOWS and ".exe" or "")
      if HOST_WINDOWS then
        local bin = vim.fs.dirname(vim.v.progpath)
        for _, dll in ipairs(vim.fn.globpath(bin, "*.dll", true, true)) do
          expect.equality(vim.uv.fs_copyfile(dll, dir .. "/" .. vim.fs.basename(dll)), true)
        end
        expect.equality(vim.uv.fs_copyfile(vim.v.progpath, program), true)
      else
        expect.equality(vim.uv.fs_symlink(vim.v.progpath, program), true)
      end
      local p = { dir = dir, name = vim.fs.basename(program), exited = false, kill_errors = {}, replies = "" }
      p.stdin = assert(vim.uv.new_pipe())
      p.stdout = assert(vim.uv.new_pipe())
      p.handle, p.pid = vim.uv.spawn(program, { args = args, stdio = { p.stdin, p.stdout, nil } }, function(_, signal)
        p.exited, p.signal = true, signal
      end)
      p.stdout:read_start(function(_, data)
        p.replies = p.replies .. (data or "")
      end)
      -- Wait for the exit before deleting: Windows keeps a running exe and its DLLs locked, so a delete right after kill
      -- fails there (seen on windows-latest, run 48443988722).
      -- Every signal it sends must reach the program: a signal to a pid that was already reaped can hit whatever
      -- process has that pid now. Failed kills are kept for the row's end, not raised here, as stop() runs in finally.
      function p.stop()
        if p.handle and not p.handle:is_closing() then
          if not p.exited then
            local _, err = p.handle:kill("sigkill")
            table.insert(p.kill_errors, err)
            vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
              return p.exited
            end, 10)
          end
          p.handle:close()
        end
      end
      MiniTest.finally(function()
        for _, pipe in ipairs({ p.stdin, p.stdout }) do
          if not pipe:is_closing() then
            pipe:close()
          end
        end
        p.stop()
        vim.fn.delete(dir, "rf")
      end)
      expect.equality(type(p.pid), "number")
      return p
    end

    -- The program serves RPC on its stdin (--embed) and ends when that closes: when the suite dies before its finally
    -- runs (the 300 s alarm of scripts/test, a killed lane), the OS closes the pipe and the program goes too. Its reply
    -- to a request on that pipe shows it serves the pipe: without one, it reads end of file and ends on its own.
    it("is the whole name of a running program whose name is longer than 15 bytes", function()
      local p = long_name({ "--embed", "--headless", "--clean", "-n", "-i", "NONE" })
      expect.equality(proc.name(p.pid --[[@as integer]]), p.name)
      -- A msgpack-rpc request on its stdin: [type 0, msgid 1, method, args]; the reply is [type 1, msgid 1, error, result].
      -- The request has the program send a notification [type 2, method, args] before its reply, as Neovim may on its
      -- own: the reply is not the only message on its stdout.
      p.stdin:write(vim.mpack.encode({ 0, 1, "nvim_exec_lua", { "vim.rpcnotify(0, 'early') return 40 + 2", {} } }))
      -- Its stdout is a stream of messages, read one at a time: an Unpacker returns the next whole message and the
      -- position after it, or nil while the rest has not arrived.
      local messages
      vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
        messages = {}
        local unpack, pos = vim.mpack.Unpacker(), 1
        while pos <= #p.replies do
          local message, next_pos = unpack(p.replies, pos)
          if message == nil then
            break
          end
          table.insert(messages, message)
          pos = next_pos
        end
        return #messages == 2 or p.exited
      end, 10)
      expect.equality(messages, { { 2, "early", {} }, { 1, 1, vim.NIL, 42 } })
      expect.equality(p.exited, false)
      -- Closing its stdin, as the OS does when this suite dies, ends the program with no signal. The bound only turns a
      -- program that stays into a failure.
      p.stdin:close()
      expect.equality(
        vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
          return p.exited
        end, 10),
        true
      )
      -- The row leaves no files behind on any OS: the program has exited, then its directory goes.
      p.stop()
      expect.equality(p.exited, true)
      expect.equality(p.kill_errors, {})
      expect.equality(vim.fn.delete(p.dir, "rf"), 0)
      expect.equality(vim.uv.fs_stat(p.dir), nil)
    end)

    -- stop() is what ends a program that stays: this one ignores its stdin closing and would quit by itself only after
    -- 10 s, so a suite that dies in this row leaves it at most that long. SIGKILL is its signal 9 on every OS (libuv
    -- reports the signal it sent on Windows too), and the 10 s are well past stop()'s bound.
    it("stops a long-name program that stays after its stdin closes", function()
      local p = long_name({ "--headless", "--clean", "-n", "-i", "NONE", "-c", "sleep 10", "-c", "qa!" })
      p.stdin:close()
      p.stop()
      expect.equality(p.exited, true)
      expect.equality(p.signal, 9)
      expect.equality(p.kill_errors, {})
      expect.equality(vim.fn.delete(p.dir, "rf"), 0)
    end)
  end)

  describe("matches", function()
    it("calls is_proc with { pid, cmd }, and with no pid when the backend has none", function()
      local seen = {}
      local t = tool(seen, "claude")
      expect.equality(proc.matches(t, 7, "claude"), true)
      expect.equality(proc.matches(t, nil, "codex"), false)
      expect.equality(seen, { { pid = 7, cmd = "claude" }, { cmd = "codex" } })
    end)

    it("turns a throwing is_proc into a backend_error naming the tool, not an answer", function()
      local throwing = {
        name = "mine",
        is_proc = function()
          error("boom")
        end,
      }
      local matched, err = proc.matches(throwing, 7, "mine")
      expect.equality({ matched, err.id }, { nil, "backend_error" })
      expect.equality(err.msg:find("mine", 1, true) ~= nil and err.msg:find("boom", 1, true) ~= nil, true)
    end)

    it("never tests an empty name", function()
      local seen = {}
      local always = {
        is_proc = function()
          return true
        end,
      }
      expect.equality(proc.matches(always, 7, ""), false)
      expect.equality(proc.matches(tool(seen), 7, ""), false)
      expect.equality(seen, {})
    end)
  end)

  describe("find", function()
    it("tries the tools in name order, each against every word, so the first tool by name wins", function()
      local seen = {}
      local tools = { b = tool(seen, "x"), a = tool(seen, "y") }
      expect.equality(proc.find(tools, 1, { "x", "y" }), "a")
      expect.equality(cmds(seen), { "x", "y" })
    end)

    it("is nil when nothing matches", function()
      expect.equality(proc.find({ a = tool({}, "x") }, 1, { "y" }), nil)
    end)

    it("stops at a throwing is_proc with its error, in find and in tool_of", function()
      local throwing = {
        name = "mine",
        is_proc = function()
          error("boom")
        end,
      }
      local name, err = proc.find({ a = throwing }, 1, { "x" })
      expect.equality({ name, err.id }, { nil, "backend_error" })
      name, err = proc.tool_of({ a = throwing }, 1, { "x" })
      expect.equality({ name, err.id }, { nil, "backend_error" })
      name, err = proc.tool_of({ a = throwing }, 1, { "node" }, "/x/bin/pi")
      expect.equality({ name, err.id }, { nil, "backend_error" })
      ps("node /x/bin/pi\n")
      name, err = proc.tool_of({ a = throwing }, 1, { "node" })
      expect.equality({ name, err.id }, { nil, "backend_error" })
    end)
  end)

  describe("tool_of", function()
    ---A package installed as node_modules/<name> under a fresh directory, its package.json `json` (a table is
    ---encoded, a string written as is; nil writes none). Returns the absolute path of `script` in it.
    ---@param name string
    ---@param json table|string|nil
    ---@param script string
    ---@return string path
    local function package(name, json, script)
      local top = vim.fn.tempname()
      MiniTest.finally(function()
        vim.fn.delete(top, "rf")
      end)
      local root = vim.fs.joinpath(top, "node_modules", name)
      vim.fn.mkdir(vim.fs.dirname(vim.fs.joinpath(root, script)), "p")
      if json then
        local text = type(json) == "table" and vim.json.encode(json) or json
        vim.fn.writefile({ text }, vim.fs.joinpath(root, "package.json"))
      end
      return vim.fs.joinpath(root, script)
    end

    -- On Windows the npm shim <tool>.cmd runs the bin's own script, which can have any name (`dist/index.js`); npm
    -- named the shim after the bin that package.json maps to that script.
    it("names a script in an npm package by the bin its package.json maps to it", function()
      local tools = { gemini = tool({}, "gemini"), qwen = tool({}, "qwen") }
      for _, row in ipairs({
        { "@google/gemini-cli", { bin = { gemini = "dist/index.js" } }, "gemini" },
        { "@google/gemini-cli", { bin = { gemini = "./dist/index.js" } }, "gemini" },
        { "@google/gemini-cli", { bin = { gemini = "dist\\index.js" } }, "gemini" },
        -- A string bin is named after the package, without its scope.
        { "@x/qwen", { name = "@x/qwen", bin = "dist/index.js" }, "qwen" },
      }) do
        local path = package(row[1], row[2], "dist/index.js")
        expect.equality({ row[2], proc.tool_of(tools, 7, { "node" }, path) }, { row[2], row[3] })
      end
      expect.equality(ps_calls, {})
    end)

    it("takes no bin for a script its package does not map, or without a readable package in node_modules", function()
      local tools = { gemini = tool({}, "gemini") }
      local bin = { bin = { gemini = "dist/index.js" } }
      for _, path in ipairs({
        package("@google/gemini-cli", bin, "dist/worker.js"),
        package("@google/gemini-cli", nil, "dist/index.js"),
        package("@google/gemini-cli", "{not json", "dist/index.js"),
        package("@google/gemini-cli", { name = "gemini", bin = "dist/other.js" }, "dist/index.js"),
        "node_modules/@google/gemini-cli/dist/index.js",
      }) do
        expect.equality({ path, proc.tool_of(tools, 7, { "node" }, path) }, { path })
      end
      -- A package.json beside a script that is in no node_modules package is not read.
      local top = vim.fn.tempname()
      MiniTest.finally(function()
        vim.fn.delete(top, "rf")
      end)
      vim.fn.mkdir(vim.fs.joinpath(top, "dist"), "p")
      vim.fn.writefile({ vim.json.encode(bin) }, vim.fs.joinpath(top, "package.json"))
      expect.equality({ proc.tool_of(tools, 7, { "node" }, vim.fs.joinpath(top, "dist", "index.js")) }, {})
      expect.equality(ps_calls, {})
    end)

    it("tries the words in the order given and returns the first tool they satisfy", function()
      local seen = {}
      local tools = { claude = tool(seen, "claude") }
      expect.equality({ proc.tool_of(tools, 7, { "2.1.308", "claude" }) }, { "claude" })
      expect.equality(cmds(seen), { "2.1.308", "claude" })
      expect.equality(ps_calls, {})
    end)

    it("never tests an interpreter's own name, and reads no script when a word matched", function()
      local seen = {}
      local tools = { pi = tool(seen, "pi") }
      ps("unused")
      expect.equality({ proc.tool_of(tools, 7, { "node", "pi" }) }, { "pi" })
      expect.equality(seen, { { pid = 7, cmd = "pi" } })
      expect.equality(ps_calls, {})
    end)

    it("reads nothing, and finds nothing, when no tool is configured", function()
      ps("node /x/bin/pi\n")
      expect.equality({ proc.tool_of({}, 7, { "node" }) }, {})
      expect.equality(ps_calls, {})
    end)

    -- Windows has no ps: there only a script the backend reports is tested.
    it("reads no script on Windows when none is given: no ps, no error, no tool", function()
      exec.WINDOWS = true
      ps("node /x/bin/pi\n")
      expect.equality({ proc.tool_of({ pi = tool({}, "pi") }, 7, { "node" }) }, {})
      expect.equality(ps_calls, {})
    end)

    it("reads the script of an interpreter once, and tests only the script after the other words", function()
      local seen = {}
      local tools = { pi = tool(seen, "pi") }
      ps("/opt/bin/node /x/bin/pi --flag\n")
      expect.equality({ proc.tool_of(tools, 7, { "node", "22.1.0", "node" }) }, { "pi" })
      expect.equality(#ps_calls, 1)
      expect.equality(ps_calls[1].argv, { "ps", "-ww", "-o", "args=", "-p", "7" })
      expect.equality(seen, { { pid = 7, cmd = "22.1.0" }, { pid = 7, cmd = "pi" } })
    end)

    it("finds no tool for an interpreter that runs no script, or one that is not a tool", function()
      local tools = { pi = tool({}, "pi") }
      ps("node -e pi\n")
      expect.equality({ proc.tool_of(tools, 7, { "node" }) }, {})
      ps("node /x/bin/other pi\n")
      expect.equality({ proc.tool_of(tools, 7, { "node" }) }, {})
    end)

    it("skips a process that ended before ps ran", function()
      ps({ code = 1, stdout = "", stderr = "" })
      expect.equality({ proc.tool_of({ pi = tool({}, "pi") }, 7, { "node" }) }, {})
    end)

    it(
      "is a backend_error for any other ps failure, naming the pid, the exit code and the first stderr line",
      function()
        local tools = { pi = tool({}, "pi") }
        ps({ code = 3, stdout = "node /x/bin/pi --key " .. helper.SECRET .. "\n", stderr = "ps: boom\nsecond\n" })
        local name, err = proc.tool_of(tools, 7, { "node" })
        expect.equality(name, nil)
        expect.equality({ err.id, err.code }, { "backend_error", 3 })
        expect.equality(err.msg, "ps exited with 3 for pid 7: ps: boom")
        expect.equality(vim.inspect(err):find(helper.SECRET, 1, true), nil)
        ps({ code = 1, stdout = "x\n", stderr = "" })
        _, err = proc.tool_of(tools, 7, { "node" })
        expect.equality(err.msg, "ps exited with 1 for pid 7")
        -- Exit 1 means "gone" only when both streams are empty.
        ps({ code = 1, stdout = "", stderr = "ps: illegal option\n" })
        _, err = proc.tool_of(tools, 7, { "node" })
        expect.equality({ err.code, err.msg }, { 1, "ps exited with 1 for pid 7: ps: illegal option" })
        ps({ code = 0, stdout = "\n", stderr = "" })
        _, err = proc.tool_of(tools, 7, { "node" })
        expect.equality({ err.code, err.msg }, { 0, "ps printed nothing for pid 7" })
      end
    )

    it("is the exec error itself when ps cannot run", function()
      exec.run = function()
        return nil, { id = "backend_error", msg = "cannot run ps: boom" }
      end
      local _, err = proc.tool_of({ pi = tool({}, "pi") }, 7, { "node" })
      expect.equality(err.msg, "cannot run ps: boom")
    end)
  end)

  describe("terminal", function()
    it("reads its terminal's foreground group and the terminal from one ps call", function()
      ps("58101 ttys005 \n")
      expect.equality({ proc.terminal(7) }, { { tpgid = 58101, tty = "ttys005" } })
      expect.equality(#ps_calls, 1)
      expect.equality(ps_calls[1].argv, { "ps", "-o", "tpgid=", "-o", "tty=", "-p", "7" })
      -- The shapes seen live: procps right-aligns the numbers; with no terminal the tpgid is -1 and the tty "?" on
      -- Linux, 0 and "??" on macOS.
      ps("   2534 pts/4\n")
      expect.equality({ proc.terminal(7) }, { { tpgid = 2534, tty = "pts/4" } })
      ps("     -1 ?\n")
      expect.equality({ proc.terminal(7) }, { { tpgid = -1, tty = "?" } })
      ps("    0 ??      \n")
      expect.equality({ proc.terminal(7) }, { { tpgid = 0, tty = "??" } })
    end)

    it("is nil, without an error, for a process that ended before ps ran", function()
      ps({ code = 1, stdout = "", stderr = "" })
      expect.equality({ proc.terminal(7) }, {})
    end)

    it("is a backend_error for any other failure or an answer it cannot read, with no stdout in it", function()
      ps({ code = 3, stdout = "claude " .. helper.SECRET .. "\n", stderr = "ps: boom\nsecond\n" })
      local term, err = proc.terminal(7)
      expect.equality(term, nil)
      expect.equality({ err.id, err.code, err.msg }, { "backend_error", 3, "ps exited with 3 for pid 7: ps: boom" })
      expect.equality(vim.inspect(err):find(helper.SECRET, 1, true), nil)
      for _, out in ipairs({ "  \n", "7\n", "x ttys001\n", "7 ttys001 " .. helper.SECRET .. "\n" }) do
        ps({ code = 0, stdout = out, stderr = "" })
        _, err = proc.terminal(7)
        expect.equality({ err.code, err.msg }, { 0, "ps printed no terminal for pid 7" })
        expect.equality(vim.inspect(err):find(helper.SECRET, 1, true), nil)
      end
    end)
  end)
end)
