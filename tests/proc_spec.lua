local exec = require("sidekick-ultra.exec")
local helper = require("tests.helpers.backend")
local proc = require("sidekick-ultra.proc")

local expect = MiniTest.expect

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
  local orig_run, ps_calls, ps_route, windows, proc_fd

  ---@param route table|string the answer of `ps`: a result table, or its stdout
  local function ps(route)
    ps_route = route
  end

  before_each(function()
    -- The ps rows read a stubbed ps on every platform; a row sets exec.WINDOWS to take Windows's path.
    windows, exec.WINDOWS = exec.WINDOWS, false
    proc_fd = proc.PROC_FD
    orig_run, ps_calls, ps_route = exec.run, {}, nil
    exec.run = function(argv, opts)
      expect.equality(argv[1] == "ps" or argv[1] == "/usr/sbin/lsof", true)
      table.insert(ps_calls, { argv = argv, opts = opts })
      return type(ps_route) == "string" and { code = 0, stdout = ps_route, stderr = "" } or ps_route
    end
  end)

  after_each(function()
    exec.run, exec.WINDOWS, proc.PROC_FD = orig_run, windows, proc_fd
  end)

  describe("name", function()
    it("is the name nvim reads for a process, and nil for one it cannot see", function()
      local pid = vim.uv.os_getpid()
      expect.equality(proc.name(pid), vim.api.nvim_get_proc(pid).name)
      expect.equality(proc.name(2000000000), nil)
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
    it("reads its group, its terminal's foreground group and the terminal from one ps call", function()
      ps("58101 58101 ttys005 \n")
      expect.equality({ proc.terminal(7) }, { { pgid = 58101, tpgid = 58101, tty = "ttys005" } })
      expect.equality(#ps_calls, 1)
      expect.equality(ps_calls[1].argv, { "ps", "-o", "pgid=", "-o", "tpgid=", "-o", "tty=", "-p", "7" })
      -- The shapes seen live: procps right-aligns the numbers; with no terminal the tpgid is -1 and the tty "?" on
      -- Linux, 0 and "??" on macOS.
      ps("   2530    2534 pts/4\n")
      expect.equality({ proc.terminal(7) }, { { pgid = 2530, tpgid = 2534, tty = "pts/4" } })
      ps("      1      -1 ?\n")
      expect.equality({ proc.terminal(7) }, { { pgid = 1, tpgid = -1, tty = "?" } })
      ps("    1    0 ??      \n")
      expect.equality({ proc.terminal(7) }, { { pgid = 1, tpgid = 0, tty = "??" } })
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
      for _, out in ipairs({ "  \n", "7 7\n", "7 ttys001\n", "7 x ttys001\n", "7 7 ttys001 " .. helper.SECRET .. "\n" }) do
        ps({ code = 0, stdout = out, stderr = "" })
        _, err = proc.terminal(7)
        expect.equality({ err.code, err.msg }, { 0, "ps printed no terminal for pid 7" })
        expect.equality(vim.inspect(err):find(helper.SECRET, 1, true), nil)
      end
    end)
  end)

  describe("stdin", function()
    it("reads fd 0 from one lsof call where there is no /proc (macOS), and is nil for a gone process", function()
      proc.PROC_FD = false
      ps("p7\nf0\nn/dev/ttys005\n")
      expect.equality({ proc.stdin(7) }, { "/dev/ttys005" })
      expect.equality(ps_calls[1].argv, { "/usr/sbin/lsof", "-w", "-a", "-p", "7", "-d", "0", "-Fn" })
      -- lsof exits 1 and prints nothing for a pid that is gone or has no fd 0 (seen live on macOS).
      ps({ code = 1, stdout = "", stderr = "" })
      expect.equality({ proc.stdin(7) }, {})
    end)

    it("is a backend_error for any other lsof failure or an answer it cannot read, with no stdout in it", function()
      proc.PROC_FD = false
      ps({ code = 2, stdout = "p7\nf0\nn/x/" .. helper.SECRET .. "\n", stderr = "lsof: boom\nsecond\n" })
      local path, err = proc.stdin(7)
      expect.equality(
        { path, err.id, err.code, err.msg },
        { nil, "backend_error", 2, "lsof exited with 2 for pid 7: lsof: boom" }
      )
      expect.equality(vim.inspect(err):find(helper.SECRET, 1, true), nil)
      ps({ code = 0, stdout = "p7\nf0\n", stderr = "" })
      path, err = proc.stdin(7)
      expect.equality({ path, err.msg }, { nil, "lsof printed no file for fd 0 of pid 7" })
    end)

    it("reads the link /proc/<pid>/fd/0 where there is /proc (Linux), and runs nothing", function()
      proc.PROC_FD = true
      local readlink = vim.uv.fs_readlink
      local answers = {
        ["/proc/7/fd/0"] = { "/dev/pts/4" },
        ["/proc/8/fd/0"] = { nil, "ENOENT: no such file or directory: /proc/8/fd/0", "ENOENT" },
        ["/proc/9/fd/0"] = { nil, "EACCES: permission denied: /proc/9/fd/0", "EACCES" },
      }
      vim.uv.fs_readlink = function(path)
        local a = answers[path]
        return a[1], a[2], a[3]
      end
      local ok, failure = pcall(function()
        expect.equality({ proc.stdin(7) }, { "/dev/pts/4" })
        expect.equality({ proc.stdin(8) }, {})
        local _, err = proc.stdin(9)
        expect.equality(
          { err.id, err.msg },
          { "backend_error", "cannot read fd 0 of pid 9: EACCES: permission denied: /proc/9/fd/0" }
        )
      end)
      vim.uv.fs_readlink = readlink
      if not ok then
        error(failure, 0)
      end
      expect.equality(#ps_calls, 0)
    end)
  end)
end)
