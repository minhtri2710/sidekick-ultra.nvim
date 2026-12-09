-- The fixtures in tests/fixtures/rex follow the shapes a live rex printed (0.0.1793377904-ge6592f in D3, 0.1.0-preview.27
-- on 2026-12-02). What is still unverified is listed in UNVERIFIED.txt there.
local contract = require("sidekick-ultra.backend")
local exec = require("sidekick-ultra.exec")
local fake = require("tests.helpers.fake")
local helper = require("tests.helpers.backend")
local proc = require("sidekick-ultra.proc")
local registry = require("sidekick-ultra.registry")
local rex = require("sidekick-ultra.backends.rex")
local tools = require("sidekick-ultra.tools")

local expect = MiniTest.expect

local SID = "session:aaaa"
local SECRET = helper.SECRET
local ok = helper.ok
local fixture = helper.fixtures("rex", ".json")
-- Where the Rex app keeps its CLI; `available()` tries it when `rex` is neither configured nor on PATH.
local BUNDLE = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

---A process fixture whose foreground pid is this nvim, so `proc.name` finds it.
---@param name string
---@param patch? fun(fg: table)
---@return string
local function live(name, patch)
  local data = vim.json.decode(fixture(name))
  data.foreground.pid = (fake.self_proc())
  if patch then
    patch(data.foreground)
  end
  return vim.json.encode(data)
end

---Replace `exec.run`. `routes` maps the arguments after the global flags (joined by spaces), or `ps` for a `ps` call,
---to its answer (see the recorder in tests/helpers/backend.lua). A command without a route fails the case.
---@param routes table<string, string|table|fun(n: integer, argv: string[]): string|table>
local function record(routes)
  return helper.record(routes, function(argv)
    if argv[1] == "ps" then
      return "ps"
    end
    local sub = vim.list_slice(argv, argv[3] == "-S" and 5 or 3)
    return table.concat(sub, " "), sub
  end)
end

local STATUS = "block call -s session:aaaa -b block:a2 program_status"

describe("rex backend", function()
  local rec, dir, bin
  local env = {}
  local orig_executable

  ---@param rex_opts table the `rex` options besides `enabled`
  local function setup(rex_opts)
    fake.reset({ claude = { cmd = fake.INSTALLED }, codex = { cmd = fake.INSTALLED } }, { rex = { enabled = false } })
    rex.setup(rex_opts)
  end

  local function a2()
    return fake.session(
      "rex",
      "claude",
      1,
      { id = "rex:block:a2", pid = 4242, session_id = SID, block_id = "block:a2" }
    )
  end

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    bin = fake.stub(dir, "rex")
    for _, var in ipairs({ "TERM_PROGRAM", "REX_BLOCK", "PATH" }) do
      env[var] = vim.env[var]
    end
    orig_executable = vim.fn.executable
    setup({ bin = bin })
  end)

  after_each(function()
    vim.fn.executable = orig_executable
    for _, var in ipairs({ "TERM_PROGRAM", "REX_BLOCK", "PATH" }) do
      vim.env[var] = env[var]
    end
    vim.fn.delete(dir, "rf")
    if rec then
      rec.restore()
      rec = nil
    end
  end)

  describe("available", function()
    it("prefers the configured binary and reports the option as the source", function()
      expect.equality({ rex.available() }, { true, bin, "option" })
    end)

    it("is unavailable when the configured binary is missing, without trying PATH or the bundle", function()
      setup({ bin = dir .. "/missing" })
      expect.equality({ rex.available() }, { false })
    end)

    it("falls back to PATH, then to the bundle path when it is executable", function()
      setup({})
      vim.env.PATH = dir
      expect.equality({ rex.available() }, { true, bin, "PATH" })

      vim.env.PATH = "/nonexistent-sku-path"
      vim.fn.executable = function(path)
        return path == BUNDLE and 1 or orig_executable(path)
      end
      expect.equality({ rex.available() }, { true, BUNDLE, "bundle" })

      vim.fn.executable = function(path)
        return path == BUNDLE and 0 or orig_executable(path)
      end
      expect.equality({ rex.available() }, { false })
    end)
  end)

  describe("inside", function()
    local function inside(term, block_id)
      vim.env.TERM_PROGRAM, vim.env.REX_BLOCK = term, block_id
      return rex.inside()
    end

    -- rex 0.1.0-preview.27 gives a block TERM_PROGRAM, REX_BLOCK and REX_BIN_DIR, and no REX_SESSION.
    it("needs TERM_PROGRAM=rex with REX_BLOCK set", function()
      expect.equality(inside("rex", "block:a1"), true)
      expect.equality(inside("herdr", "block:a1"), false)
      expect.equality(inside(nil, "block:a1"), false)
      expect.equality(inside("rex", nil), false)
      expect.equality(inside("rex", ""), false)
    end)
  end)

  describe("command line", function()
    it("starts every call with the binary and --autostart=false, and no -S by default", function()
      rec = record({ ["ls --json"] = fixture("ls_empty") })
      rex.list(tools.all())
      expect.equality(rec.calls[1].argv, { bin, "--autostart=false", "ls", "--json" })
    end)

    it("passes -S <server> before the subcommand when rex.server is set", function()
      setup({ bin = bin, server = "unix:///tmp/sku.sock" })
      rec = record({ ["ls --json"] = fixture("ls_empty") })
      rex.list(tools.all())
      expect.equality(rec.calls[1].argv, { bin, "--autostart=false", "-S", "unix:///tmp/sku.sock", "ls", "--json" })
    end)

    it("lists nothing, without an error, when `ls` finds no server (exit 4)", function()
      rec = record({ ["ls --json"] = { code = 4, stdout = "", stderr = "rex server is not running" } })
      local list, err = rex.list(tools.all())
      expect.equality({ list, err }, { {} })
      expect.equality(#rec.subs, 1)
    end)

    it("still reports exit 4 on a later step as backend_error", function()
      rec = record({
        ["ls --json"] = fixture("ls"),
        ["api call -s session:aaaa session.view"] = { code = 4, stdout = "", stderr = "rex server is not running" },
      })
      local list, err = rex.list(tools.all())
      expect.equality(list, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 4 })
    end)

    it("replaces the options at every setup, keeping none of the earlier ones", function()
      setup({ bin = bin, server = "unix:///tmp/sku.sock" })
      setup({ bin = bin })
      rec = record({ ["ls --json"] = fixture("ls_empty") })
      rex.list(tools.all())
      expect.equality(rec.calls[1].argv, { bin, "--autostart=false", "ls", "--json" })
    end)

    it("runs the binary found at setup, not one looked up again for each call", function()
      vim.env.PATH = dir .. fake.PATH_SEP .. env.PATH
      setup({})
      vim.env.PATH = "/nonexistent-sku-path"
      rec = record({ ["ls --json"] = fixture("ls_empty") })
      rex.list(tools.all())
      expect.equality(rec.calls[1].argv[1], bin)
    end)

    it("reports the failed spawn as backend_error when the binary has gone since setup", function()
      vim.fn.delete(bin)
      local list, err = rex.list(tools.all())
      expect.equality(list, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(vim.startswith(err.msg, "cannot run " .. bin), true)
    end)
  end)

  describe("list", function()
    local function routes()
      return {
        ["ls --json"] = fixture("ls"),
        ["api call -s session:aaaa session.view"] = fixture("view_a"),
        ["api call -s session:bbbb session.view"] = fixture("view_b"),
        ["block call -s session:aaaa -b block:a1 process"] = live("process_shell"),
        ["block call -s session:aaaa -b block:a2 process"] = live("process_claude"),
        ["block call -s session:aaaa -b block:a3 process"] = fixture("process_none"),
        ["block call -s session:bbbb -b block:b1 process"] = live("process_codex"),
      }
    end

    it("keeps the blocks whose foreground matches a tool", function()
      rec = record(routes())
      local pid, name = fake.self_proc()
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(list, {
        {
          id = "rex:block:a2",
          backend = "rex",
          tool = "claude",
          cwd = "/tmp/sku-proj-a",
          pid = pid,
          proc_name = name,
          session_id = SID,
          block_id = "block:a2",
        },
        {
          id = "rex:block:b1",
          backend = "rex",
          tool = "codex",
          cwd = "/tmp/sku-proj-b",
          pid = pid,
          proc_name = name,
          session_id = "session:bbbb",
          block_id = "block:b1",
        },
      })
    end)

    it("discovers every block of a layer, not only its first", function()
      local r = routes()
      r["api call -s session:aaaa session.view"] = fixture("view_split")
      r["block call -s session:aaaa -b block:a4 process"] = live("process_claude")
      rec = record(r)
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(
        vim.tbl_map(function(session)
          return session.id
        end, list),
        { "rex:block:a4", "rex:block:b1" }
      )
    end)

    it("reads each session and each block once", function()
      rec = record(routes())
      rex.list(tools.all())
      expect.equality(#rec.subs, 1 + 2 + 4)
    end)

    it("gives no session for an empty rex or when no tool is configured", function()
      rec = record({ ["ls --json"] = fixture("ls_empty") })
      expect.equality(rex.list(tools.all()), {})
      rec.restore()
      rec = record(routes())
      expect.equality(rex.list({}), {})
    end)

    it("skips a matching block whose pid this nvim cannot see", function()
      local r = routes()
      r["block call -s session:aaaa -b block:a2 process"] = live("process_claude", function(fg)
        fg.pid = 99999999
      end)
      rec = record(r)
      local list = rex.list(tools.all())
      expect.equality(
        vim.tbl_map(function(s)
          return s.id
        end, list),
        { "rex:block:b1" }
      )
    end)

    it("reports a matching block without a working directory", function()
      local r = routes()
      r["block call -s session:aaaa -b block:a2 process"] = live("process_claude", function(fg)
        fg.cwd = nil
      end)
      rec = record(r)
      local list, err = rex.list(tools.all())
      expect.equality(list, nil)
      expect.equality(err.id, "backend_error")
    end)

    it("maps a non-zero exit of any step to backend_error with its exit code", function()
      for _, step in ipairs({
        "ls --json",
        "api call -s session:aaaa session.view",
        "block call -s session:aaaa -b block:a2 process",
      }) do
        local r = routes()
        r[step] = { code = 1, stdout = "", stderr = "boom" }
        rec = record(r)
        local list, err = rex.list(tools.all())
        rec.restore()
        rec = nil
        expect.equality(list, nil)
        expect.equality({ err.id, err.code }, { "backend_error", 1 })
      end
    end)

    -- rex exits 3 for a session that is not found too (probed on 0.1.0-preview.27): one can go between ls and its view.
    it("skips a session that is gone by its view", function()
      local r = routes()
      r["api call -s session:aaaa session.view"] = {
        code = 3,
        stdout = "",
        stderr = 'Error: session target "session:aaaa" not found',
      }
      rec = record(r)
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(
        vim.tbl_map(function(s)
          return s.block_id
        end, list),
        { "block:b1" }
      )
    end)

    -- Live on 0.1.0-preview.27: a block whose command exited 0 is removed, and `process` on it exits 3 ("block target
    -- ... not found"). A block can go between session.view and its process call.
    it("skips a block that is gone by its process call", function()
      local r = routes()
      r["block call -s session:aaaa -b block:a2 process"] = {
        code = 3,
        stdout = "",
        stderr = 'Error: block target "block:a2" not found',
      }
      rec = record(r)
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(
        vim.tbl_map(function(s)
          return s.block_id
        end, list),
        { "block:b1" }
      )
    end)

    it("maps malformed responses to backend_error", function()
      local cases = {
        { "ls --json", "not json" },
        { "ls --json", '{"sessions":{"a":1}}' },
        { "ls --json", '{"sessions":[{"label":"x"}]}' },
        { "api call -s session:aaaa session.view", '{"windows":"x"}' },
        { "api call -s session:aaaa session.view", '{"windows":[{"layers":[{"blocks":[{"label":"x"}]}]}]}' },
        { "block call -s session:aaaa -b block:a1 process", fixture("process_bad") },
        { "block call -s session:aaaa -b block:a1 process", '"x"' },
        { "block call -s session:aaaa -b block:a1 process", "false" },
        { "block call -s session:aaaa -b block:a1 process", "null" },
        { "api call -s session:aaaa session.view", "false" },
        { "ls --json", "null" },
        { "ls --json", "false" },
      }
      for _, case in ipairs(cases) do
        local r = routes()
        r[case[1]] = case[2]
        rec = record(r)
        local list, err = rex.list(tools.all())
        rec.restore()
        rec = nil
        expect.equality({ case, list, err and err.id }, { case, nil, "backend_error" })
      end
    end)
  end)

  -- A tool installed as a node or python script runs as its interpreter until it sets its own title: `pi` is a sh
  -- launcher that execs a `#!/usr/bin/env node` script, so for a while rex reports the foreground as node. The shape
  -- follows process_codex.json, a live reading of a node script whose title was set: argv0 "node", name the title.
  -- Before the title is set rex reports name "node" and the script (seen live, UNVERIFIED.txt).
  describe("list for a script tool", function()
    local A2 = "block call -s session:aaaa -b block:a2 process"
    local windows

    before_each(function()
      -- ps is stubbed, so these rows run on every platform; a row sets exec.WINDOWS to take Windows's path.
      windows, exec.WINDOWS = exec.WINDOWS, false
      fake.reset(
        { aider = { cmd = fake.INSTALLED }, claude = { cmd = fake.INSTALLED }, pi = { cmd = fake.INSTALLED } },
        { rex = { enabled = false, bin = bin } }
      )
    end)
    after_each(function()
      exec.WINDOWS = windows
    end)

    ---Routes where block a2's foreground is `fg` (pid this nvim) and `ps` answers `ps_route`; without one a ps call
    ---fails the case.
    ---@param fg table name, argv0 and script of the foreground
    ---@param ps_route? table|string
    local function node_routes(fg, ps_route)
      return {
        ["ls --json"] = '{"sessions":[{"session_id":"session:aaaa","label":"work"}]}',
        ["api call -s session:aaaa session.view"] = fixture("view_a"),
        [A2] = live("process_claude", function(f)
          f.name, f.argv0, f.script = fg.name, fg.argv0, fg.script
        end),
        ["block call -s session:aaaa -b block:a1 process"] = live("process_shell"),
        ["block call -s session:aaaa -b block:a3 process"] = fixture("process_none"),
        ps = ps_route,
      }
    end

    ---@param fg table
    ---@param ps_line? string the command line `ps` prints for the foreground
    ---@return string[] tools of the listed sessions
    local function listed(fg, ps_line)
      if rec then
        rec.restore()
      end
      rec = record(node_routes(fg, ps_line and ps_line .. "\n"))
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(vim.inspect({ list, rec.calls }):find(SECRET, 1, true), nil)
      expect.equality(vim.fn.execute("messages"):find(SECRET, 1, true), nil)
      return vim.tbl_map(function(s)
        return s.tool
      end, list)
    end

    -- rex reports the script an interpreter runs as `script` (none for `-m` or for `-e`/`-c` code, seen live); when it
    -- reports one, no ps runs.
    it("finds a node tool by the script rex reports, without ps, and records the interpreter's process", function()
      rec = record(node_routes({ name = "node", argv0 = "node", script = "/x/bin/pi" }))
      local pid, name = fake.self_proc()
      local list, err = rex.list(tools.all())
      expect.equality(err, nil)
      expect.equality(list, {
        {
          id = "rex:block:a2",
          backend = "rex",
          tool = "pi",
          cwd = "/tmp/sku-proj-a",
          pid = pid,
          proc_name = name,
          session_id = SID,
          block_id = "block:a2",
        },
      })
    end)

    it("reads the interpreter from argv0 when the name is something else", function()
      expect.equality(listed({ name = "22.1.0", argv0 = "/usr/local/bin/node", script = "/x/bin/pi.js" }), { "pi" })
    end)

    -- Live on rex 0.1.0-preview.27 (macOS): a `#!/usr/bin/python3` script file reports name "Python", argv0 the
    -- framework binary and the script path.
    it("finds a python tool by the script rex reports, without ps", function()
      local py = "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/"
        .. "Python.app/Contents/MacOS/Python"
      expect.equality(listed({ name = "Python", argv0 = py, script = "/x/bin/aider" }), { "aider" })
    end)

    it("keeps a block whose script is no tool, or that runs code, out of the list", function()
      expect.equality(listed({ name = "node", argv0 = "node", script = "/x/bin/other" }), {})
      expect.equality(listed({ name = "node", argv0 = "node" }, "node -e " .. SECRET), {})
      expect.equality(listed({ name = "Python", argv0 = "python3" }, "python3 -c " .. SECRET), {})
    end)

    -- Live on rex 0.1.0-preview.27 (macOS): `python3 -m aider` reports name "Python", argv0 the framework binary and no
    -- script. Where ps exists the module is read from its command line; Windows has none, so it is not found there.
    it("reads the module of python -m with one ps call where rex reports no script, and not on Windows", function()
      local py = "/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
      local function ps_argvs()
        return vim.tbl_map(
          function(call)
            return call.argv
          end,
          vim.tbl_filter(function(call)
            return call.argv[1] == "ps"
          end, rec.calls)
        )
      end
      exec.WINDOWS = true
      expect.equality({ listed({ name = "Python", argv0 = py }, py .. " -m aider"), ps_argvs() }, { {}, {} })
      exec.WINDOWS = false
      expect.equality(
        { listed({ name = "Python", argv0 = py }, py .. " -m aider"), ps_argvs() },
        { { "aider" }, { { "ps", "-ww", "-o", "args=", "-p", tostring((fake.self_proc())) } } }
      )
    end)

    it("reads the module of python -m from a ps line that holds SECRET, keeping no other word", function()
      local line = "python3 -m aider --api-key " .. SECRET
      expect.equality(listed({ name = "Python", argv0 = "python3" }, line), { "aider" })
    end)

    it("reads the command line with ps when rex reports an empty script", function()
      expect.equality(listed({ name = "node", argv0 = "node", script = "" }, "node /x/bin/pi"), { "pi" })
    end)

    it("keeps no part of the script path but its name", function()
      expect.equality(listed({ name = "node", argv0 = "node", script = "/x/" .. SECRET .. "/pi" }), { "pi" })
    end)

    it("maps a failing ps to backend_error without its stdout", function()
      fake.self_proc()
      rec = record(node_routes({ name = "node", argv0 = "node" }, {
        code = 3,
        stdout = "node /x/bin/pi --api-key " .. SECRET .. "\n",
        stderr = "ps: boom\nsecond\n",
      }))
      local list, err = rex.list(tools.all())
      expect.equality(list, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 3 })
      expect.equality(err.msg:find("ps: boom", 1, true) ~= nil, true)
      expect.equality(vim.inspect({ err, rec.calls }):find(SECRET, 1, true), nil)
    end)

    it("finds a node tool whose process name is the interpreter and whose argv0 is its launcher", function()
      expect.equality(listed({ name = "node", argv0 = "/x/launcher", script = "/x/bin/pi" }), { "pi" })
    end)

    it("reads no script when the foreground is not an interpreter", function()
      expect.equality(listed({ name = "zsh", argv0 = "zsh", script = "/x/bin/pi" }), {})
    end)

    it("tests the basename of argv0, never a directory of its path", function()
      expect.equality(listed({ name = "zsh", argv0 = "/x/pi-tools/launcher" }), {})
    end)

    it("tests the name when rex reports no argv0", function()
      expect.equality(listed({ name = "pi" }), { "pi" })
    end)

    it("calls is_proc with { pid, cmd } for each block: argv0's basename first, then the name", function()
      local seen = {}
      fake.reset({
        spy = {
          cmd = fake.INSTALLED,
          is_proc = function(info)
            table.insert(seen, info)
            return false
          end,
        },
      }, { rex = { enabled = false, bin = bin } })
      rec = record(node_routes({ name = "2.1.308", argv0 = "/usr/local/bin/claude" }))
      local pid = fake.self_proc()
      rex.list(tools.all())
      -- Block a1 is the shell (process_shell), block a2 the process above.
      expect.equality(seen, {
        { pid = pid, cmd = "-zsh" },
        { pid = pid, cmd = "zsh" },
        { pid = pid, cmd = "claude" },
        { pid = pid, cmd = "2.1.308" },
      })
    end)
  end)

  describe("start", function()
    local claude, opts, new_process, inspect_key, split_head, split_key, orig_hrtime, orig_wait, orig_name, clock, sleeps
    before_each(function()
      -- `start` polls on a clock that moves only through `vim.wait`: the specs take no real wait.
      orig_hrtime, orig_wait, orig_name, clock, sleeps = vim.uv.hrtime, vim.wait, proc.name, 0, {}
      vim.uv.hrtime = function()
        return clock * 1e6
      end
      -- Only the bare sleep is faked: nvim's own `ps` fallback waits on a condition.
      vim.wait = function(ms, cond, ...)
        if cond then
          return orig_wait(ms, cond, ...)
        end
        table.insert(sleeps, ms)
        clock = clock + ms
        return true
      end
      claude = vim.tbl_extend("force", tools.get("claude"), { cmd = { "claude", "--resume" } })
      opts = { cwd = "/tmp/sku-proj-a", env = {} }
      new_process = "block call -s session:aaaa -b block:new1 process"
      inspect_key = "block inspect block:a1 --json"
      split_head = "split -s session:aaaa -b block:a1 --split=right -c /tmp/sku-proj-a --focus=false --json --"
      split_key = split_head .. " claude --resume"
      vim.env.TERM_PROGRAM, vim.env.REX_BLOCK = "rex", "block:a1"
    end)

    ---`record` with the inspect of nvim's own block answered, as every start reads it first.
    local function started(routes)
      return record(vim.tbl_extend("keep", routes, { [inspect_key] = fixture("inspect") }))
    end

    after_each(function()
      vim.uv.hrtime, vim.wait, proc.name = orig_hrtime, orig_wait, orig_name
    end)

    it("splits right of nvim's own block by id, unfocused, with the cwd and the tool command", function()
      rec = started({ [split_key] = fixture("split"), [new_process] = live("process_claude") })
      local session, err = rex.start(claude, opts)
      expect.equality(err, nil)
      expect.equality(rec.subs[1], { "block", "inspect", "block:a1", "--json" })
      expect.equality(rec.subs[2], {
        "split",
        "-s",
        SID,
        "-b",
        "block:a1",
        "--split=right",
        "-c",
        "/tmp/sku-proj-a",
        "--focus=false",
        "--json",
        "--",
        "claude",
        "--resume",
      })
      local pid, name = fake.self_proc()
      expect.equality(session, {
        id = "rex:block:new1",
        backend = "rex",
        tool = "claude",
        cwd = "/tmp/sku-proj-a",
        pid = pid,
        proc_name = name,
        session_id = SID,
        block_id = "block:new1",
      })
    end)

    ---Make exec take `value` as the platform for the rest of the case.
    ---@param value boolean
    local function on_windows(value)
      local windows = exec.WINDOWS
      MiniTest.finally(function()
        exec.WINDOWS = windows
      end)
      exec.WINDOWS = value
    end

    -- `rex split` has no env flag, and Windows no /usr/bin/env.
    it("refuses a non-empty tool env on Windows before it reads or creates anything", function()
      on_windows(true)
      opts.env = { SKU_A = "1" }
      rec = started({})
      local session, err = rex.start(claude, opts)
      expect.equality({ session, err.id, err.msg:find("tool claude", 1, true) ~= nil, #rec.calls }, {
        nil,
        "backend_error",
        true,
        0,
      })
    end)

    it("puts a non-empty tool env in front of the command as /usr/bin/env K=V, keys sorted", function()
      on_windows(false)
      opts.env = { SKU_B = "2", SKU_A = "1" }
      rec = started({
        [split_head .. " /usr/bin/env SKU_A=1 SKU_B=2 claude --resume"] = fixture("split"),
        [new_process] = live("process_claude"),
      })
      local session, err = rex.start(claude, opts)
      expect.equality(err, nil)
      expect.equality(session.id, "rex:block:new1")
    end)

    it("records the tool, not the login shell that execs it in the same pid, and the record runs", function()
      -- The shell and the tool are one pid: rex shows the shell first, then the tool once it has exec'ed.
      local execed = false
      proc.name = function()
        return execed and "claude" or "fish"
      end
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = function(n)
          execed = n > 1
          return live(execed and "process_claude" or "process_shell")
        end,
      })
      local pid = fake.self_proc()
      local session, err = rex.start(claude, opts)
      expect.equality(err, nil)
      expect.equality(
        { session.id, session.tool, session.pid, session.proc_name },
        { "rex:block:new1", "claude", pid, "claude" }
      )
      expect.equality(#rec.subs, 4)
      registry.register(rex)
      expect.equality(registry.is_running(session), true)
    end)

    it("fails closed, leaving the block open, when the foreground never shows as the tool", function()
      rec = started({ [split_key] = fixture("split"), [new_process] = live("process_shell") })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.msg }, {
        "backend_error",
        "block block:new1: its foreground never showed as claude (last seen: zsh); block block:new1 was left open",
      })
      expect.equality(clock, exec.DEFAULT_TIMEOUT_MS)
      expect.equality(sleeps, helper.start_sleeps(nil, exec.DEFAULT_TIMEOUT_MS))
      -- The split and the polls only: nothing closed the block.
      expect.equality(rec.subs[#rec.subs][1], "block")
    end)

    -- Live on 0.1.0-preview.27: a block whose command exited non-zero stays, with no foreground (process_none.json).
    it("fails closed, naming the exit code, when the block's command exited non-zero", function()
      rec = started({ [split_key] = fixture("split"), [new_process] = fixture("process_none") })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.msg }, {
        "backend_error",
        "block block:new1 has no foreground process: its command exited (exit status 1); block block:new1 was left open",
      })
      rec.restore()
      rec = started({ [split_key] = fixture("split"), [new_process] = '{"last_exit":null,"home":"/tmp/sku-home"}' })
      session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality(err.msg, "block block:new1 has no foreground process; block block:new1 was left open")
      rec.restore()
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = '{"last_exit":{"exit_code":-1},"home":"/tmp/sku-home"}',
      })
      session, err = rex.start(claude, opts)
      expect.equality(
        err.msg,
        "block block:new1 has no foreground process: its command exited (code -1); block block:new1 was left open"
      )
    end)

    -- Live on 0.1.0-preview.27: a block whose command exited 0 is removed; `process` on it exits 3.
    it("fails closed without claiming the block was left open when the block is gone", function()
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = { code = 3, stdout = "", stderr = 'Error: block target "block:new1" not found' },
      })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.msg }, { "backend_error", "block block:new1 is gone" })
      expect.equality({ #rec.subs, clock }, { 3, 0 })
    end)

    it("returns a failing process call at once, leaving the block open", function()
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = { code = 4, stdout = "", stderr = "server unreachable" },
      })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.code, err.msg:find("block block:new1 was left open", 1, true) ~= nil }, {
        "backend_error",
        4,
        true,
      })
      expect.equality({ #rec.subs, clock }, { 3, 0 })
    end)

    it("fails with backend_error when the tool's pid is not visible to nvim", function()
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = live("process_claude", function(fg)
          fg.pid = 99999999
        end),
      })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.msg }, {
        "backend_error",
        "block block:new1 is not visible to this nvim; block block:new1 was left open",
      })
    end)

    it("says the block was left open when its foreground reports no working directory", function()
      rec = started({
        [split_key] = fixture("split"),
        [new_process] = live("process_claude", function(fg)
          fg.cwd = nil
        end),
      })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality(err.msg, "rex printed no working directory for block block:new1; block block:new1 was left open")
    end)

    it("maps a failing split to backend_error and reads nothing else", function()
      rec = started({ [split_key] = { code = 3, stdout = "", stderr = "target not found" } })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 3 })
      expect.equality(#rec.subs, 2)
    end)

    it("maps a failing inspect of nvim's block to backend_error and splits nothing", function()
      rec = record({ [inspect_key] = { code = 3, stdout = "", stderr = "block not found" } })
      local session, err = rex.start(claude, opts)
      expect.equality(session, nil)
      expect.equality({ err.id, err.code, #rec.subs }, { "backend_error", 3, 1 })
    end)

    it("maps an inspect without a session id to backend_error and splits nothing", function()
      for _, reply in ipairs({ '{"block":{"block_id":"block:a1"}}', "7", "null", "false" }) do
        rec = record({ [inspect_key] = reply })
        local session, err = rex.start(claude, opts)
        expect.equality(session, nil)
        expect.equality(
          { err.id, err.msg, #rec.subs },
          { "backend_error", "rex printed no session for block block:a1", 1 }
        )
        rec.restore()
      end
      rec = nil
    end)

    it("maps a split response without a block id to backend_error", function()
      for _, reply in ipairs({ '{"block_ids":[]}', "null", "false" }) do
        rec = started({ [split_key] = reply })
        local session, err = rex.start(claude, opts)
        expect.equality({ reply, session, err and err.id }, { reply, nil, "backend_error" })
        rec.restore()
      end
      rec = nil
    end)
  end)

  describe("send", function()
    local function routes(status)
      return {
        [STATUS] = status,
        ["send -s session:aaaa -b block:a2 -- hello\n"] = "",
        ["send -s session:aaaa -b block:a2 -- --help\n"] = "",
        ["send -s session:aaaa -b block:a2 -- a b\nc"] = "",
      }
    end

    it("reads the state, then sends the text as one argv element after --", function()
      rec = record(routes(fixture("status_working")))
      expect.equality(rex.send(a2(), "hello\n") ~= nil, true)
      expect.equality(rec.subs[1], { "block", "call", "-s", SID, "-b", "block:a2", "program_status" })
      expect.equality(rec.subs[2], { "send", "-s", SID, "-b", "block:a2", "--", "hello\n" })
      expect.equality(#rec.subs, 2)
      expect.equality((rec.calls[2].opts or {}).stdin, nil)
    end)

    it("keeps an option-shaped or multi-line text as a single element", function()
      rec = record(routes(fixture("status_empty")))
      expect.equality(rex.send(a2(), "--help\n") ~= nil, true)
      expect.equality(rex.send(a2(), "a b\nc") ~= nil, true)
      expect.equality(rec.subs[2][#rec.subs[2]], "--help\n")
      expect.equality(rec.subs[4][#rec.subs[4]], "a b\nc")
    end)

    it("treats an absent or empty record list as not blocked", function()
      rec = record(routes("{}"))
      expect.equality(rex.send(a2(), "hello\n") ~= nil, true)
    end)

    it("refuses with session_blocked when a blocked record is owned by the session's pid, and sends nothing", function()
      rec = record(routes(fixture("status_blocked")))
      local res, err = rex.send(a2(), "hello\n")
      expect.equality(res, nil)
      local _, want = contract.guard_send(a2(), function()
        return true
      end)
      expect.equality(err, want)
      expect.equality(#rec.subs, 1)
    end)

    it("ignores a blocked record owned by another process", function()
      rec = record(routes(fixture("status_blocked_other")))
      expect.equality(rex.send(a2(), "hello\n") ~= nil, true)
      expect.equality(#rec.subs, 2)
    end)

    it("refuses with status_unreadable when the state read fails or is ambiguous, and sends nothing", function()
      local cases = {
        { code = 4, stdout = "", stderr = "rex server is not running" },
        { code = 3, stdout = "", stderr = "block not found" },
        ok("not json"),
        ok(""),
        ok('"blocked"'),
        ok(fixture("status_bad")),
        ok("null"),
        ok("false"),
        ok('{"records":[{"state":5}]}'),
        ok('{"records":["blocked"]}'),
        -- Every record is checked before the answer: a bad one after a blocked record of this session still fails.
        ok('{"records":[{"state":"blocked","owner":{"pid":4242}},{"state":5}]}'),
      }
      for _, case in ipairs(cases) do
        rec = record(routes(case))
        local res, err = rex.send(a2(), "hello\n")
        local count = #rec.subs
        rec.restore()
        rec = nil
        expect.equality(res, nil)
        expect.equality(err.id, "status_unreadable")
        -- A failed read keeps what rex printed in the error.
        expect.equality(case.stderr == "" or err.msg:find(case.stderr, 1, true) ~= nil, true)
        expect.equality(count, 1)
      end
    end)

    it("maps a failing send to backend_error", function()
      local r = routes(fixture("status_working"))
      r["send -s session:aaaa -b block:a2 -- hello\n"] = { code = 3, stdout = "", stderr = "block not found" }
      rec = record(r)
      local res, err = rex.send(a2(), "hello\n")
      expect.equality(res, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 3 })
    end)
  end)

  describe("submit and focus", function()
    it("submit presses enter in the block", function()
      rec = record({ ["send-key -s session:aaaa -b block:a2 enter"] = "" })
      expect.equality(rex.submit(a2()) ~= nil, true)
      expect.equality(rec.subs, { { "send-key", "-s", SID, "-b", "block:a2", "enter" } })
    end)

    it("focus targets the block by id", function()
      rec = record({ ["focus -s session:aaaa block:a2"] = "" })
      expect.equality(rex.focus(a2()) ~= nil, true)
      expect.equality(rec.subs, { { "focus", "-s", SID, "block:a2" } })
    end)

    it("map failures to backend_error", function()
      rec = record({
        ["send-key -s session:aaaa -b block:a2 enter"] = { code = 3, stdout = "", stderr = "block not found" },
        ["focus -s session:aaaa block:a2"] = { code = 4, stdout = "", stderr = "rex server is not running" },
      })
      local _, err = rex.submit(a2())
      expect.equality({ err.id, err.code }, { "backend_error", 3 })
      _, err = rex.focus(a2())
      expect.equality({ err.id, err.code }, { "backend_error", 4 })
    end)
  end)
end)
