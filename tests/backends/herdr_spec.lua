local contract = require("sidekick-ultra.backend")
local exec = require("sidekick-ultra.exec")
local fake = require("tests.helpers.fake")
local helper = require("tests.helpers.backend")
local herdr = require("sidekick-ultra.backends.herdr")
local proc = require("sidekick-ultra.proc")

local expect = MiniTest.expect

local fixture = helper.fixtures("herdr", ".json")
local SELF_PID, SELF_NAME = fake.self_proc()
-- A pid no process has, so `proc.name` finds nothing.
local GONE_PID = 2000000000

---Decode a fixture, let `patch` change it, and encode it again.
---@param name string
---@param patch fun(data: table)
---@return string
local function patched(name, patch)
  local data = vim.json.decode(fixture(name), { luanil = { object = true, array = true } })
  patch(data)
  return vim.json.encode(data)
end

---A process-info fixture whose pids are replaced through `pids` (fixture pid -> real pid).
---@param name string
---@param pids table<integer, integer>
---@return string
local function process_info(name, pids)
  return patched(name, function(data)
    local info = data.result.process_info
    for _, process in ipairs(info.foreground_processes) do
      process.pid = pids[process.pid] or process.pid
    end
    info.shell_pid = pids[info.shell_pid] or info.shell_pid
    if info.foreground_process_group_id then
      info.foreground_process_group_id = pids[info.foreground_process_group_id] or info.foreground_process_group_id
    end
  end)
end

local CLAUDE_PROCESS = process_info("process_info_claude", { [4241] = GONE_PID, [4242] = SELF_PID })
-- Only the shell is a process here, so a session built from the foreground entries would be dropped.
local SHELL_PROCESS = process_info("process_info_claude", { [4200] = SELF_PID, [4241] = GONE_PID, [4242] = GONE_PID })
local CODEX_PROCESS = process_info("process_info_codex", { [4251] = SELF_PID, [4252] = GONE_PID })

---A failed command whose stderr carries the given error-envelope fixture.
local function failing(name)
  return { code = 1, stdout = "", stderr = fixture(name):gsub("\n", "") .. "\n" }
end

local FORBIDDEN = { "--session", "--remote", "--machine" }

describe("herdr backend", function()
  local rec
  local orig_pane, orig_path

  ---Replace `exec.run`. `routes` maps `"<subcommand> <subcommand>"` (argv[2] argv[3]) to its answer (see the
  ---recorder in tests/helpers/backend.lua). An unrouted command fails the case.
  ---@param routes table<string, string|table|fun(n: integer, argv: string[]): string|table>
  local function install(routes)
    if rec then
      rec.restore()
    end
    rec = helper.record(routes, function(argv)
      return argv[2] .. " " .. argv[3]
    end)
  end

  ---The word after `flag` in `argv`.
  ---@param argv string[]
  ---@param flag string
  ---@return string?
  local function after(argv, flag)
    return argv[vim.fn.index(argv, flag) + 2]
  end

  local function tools()
    fake.reset({ claude = {}, codex = {} })
    return require("sidekick-ultra.tools").all()
  end

  ---A session `start` recorded: its pid is the pane's shell (4200 in the process-info fixture), not the tool.
  ---@return sidekick_ultra.Session
  local function pane_session()
    return vim.tbl_extend("force", fake.session("herdr", "claude", 1), {
      id = "herdr:w1:p1",
      pane_id = "w1:p1",
      pid = 4200,
    })
  end

  before_each(function()
    orig_pane = vim.env.HERDR_PANE_ID
    orig_path = vim.env.PATH
    vim.env.HERDR_PANE_ID = nil
  end)
  after_each(function()
    vim.env.HERDR_PANE_ID = orig_pane
    vim.env.PATH = orig_path
    if rec then
      local calls = rec.calls
      rec.restore()
      rec = nil
      -- herdr runs only its own binary and never aims at another herdr.
      for _, call in ipairs(calls) do
        expect.equality(call.argv[1], "herdr")
        for _, token in ipairs(FORBIDDEN) do
          expect.equality(vim.tbl_contains(call.argv, token), false)
        end
      end
    end
  end)

  describe("contract", function()
    it("resolves the binary from PATH", function()
      local ok, path, source = herdr.available()
      expect.equality(ok, true)
      expect.equality(vim.endswith(vim.fs.dirname(vim.fs.normalize(path)), "/tests/bin"), true)
      expect.equality(source, "PATH")
    end)

    it("is unavailable when PATH has no herdr", function()
      vim.env.PATH = "/usr/bin:/bin"
      expect.equality({ herdr.available() }, { false })
    end)

    it("is inside when HERDR_PANE_ID is non-empty", function()
      expect.equality(herdr.inside(), false)
      vim.env.HERDR_PANE_ID = ""
      expect.equality(herdr.inside(), false)
      vim.env.HERDR_PANE_ID = "w1:p1"
      expect.equality(herdr.inside(), true)
    end)
  end)

  describe("list", function()
    local function routes(extra)
      return vim.tbl_extend("force", {
        ["pane list"] = fixture("pane_list"),
        ["pane process-info"] = function(_, argv)
          return argv[5] == "w1:p2" and CODEX_PROCESS or CLAUDE_PROCESS
        end,
      }, extra or {})
    end

    it("lists the panes of every workspace and asks process-info only for matching panes", function()
      install(routes())
      herdr.list(tools())
      expect.equality(rec.argvs(), {
        { "herdr", "pane", "list" },
        { "herdr", "pane", "process-info", "--pane", "w1:p1" },
        { "herdr", "pane", "process-info", "--pane", "w1:p2" },
        { "herdr", "pane", "process-info", "--pane", "w2:p2" },
      })
    end)

    it("maps agent panes to configured tools and reads pid, cwd and state", function()
      install(routes())
      local sessions, err = herdr.list(tools())
      expect.equality(err, nil)
      expect.equality(sessions, {
        {
          id = "herdr:w1:p1",
          backend = "herdr",
          tool = "claude",
          cwd = "/work/proj",
          pid = SELF_PID,
          proc_name = SELF_NAME,
          state = "idle",
          pane_id = "w1:p1",
        },
        {
          id = "herdr:w1:p2",
          backend = "herdr",
          tool = "codex",
          cwd = "/work/other",
          pid = SELF_PID,
          proc_name = SELF_NAME,
          state = "working",
          pane_id = "w1:p2",
        },
        {
          id = "herdr:w2:p2",
          backend = "herdr",
          tool = "claude",
          cwd = "/work/two",
          pid = SELF_PID,
          proc_name = SELF_NAME,
          state = "blocked",
          pane_id = "w2:p2",
        },
      })
    end)

    it("falls back to the first entry when the group id matches none", function()
      install(routes({
        ["pane process-info"] = patched("process_info_claude", function(data)
          local info = data.result.process_info
          info.foreground_process_group_id = 1
          info.foreground_processes[1].pid = SELF_PID
          info.foreground_processes[2].pid = GONE_PID
        end),
      }))
      expect.equality(#herdr.list(tools()), 3)
    end)

    it("never keeps argv, cmdline or any other process field", function()
      install(routes())
      expect.equality(vim.inspect(herdr.list(tools())):find("ARGV_MARKER", 1, true), nil)
    end)

    it("skips a pane whose foreground pid is not a process here", function()
      install(routes({
        ["pane process-info"] = process_info("process_info_claude", { [4241] = GONE_PID, [4242] = GONE_PID }),
      }))
      expect.equality(herdr.list(tools()), {})
    end)

    it("skips a pane with no foreground process", function()
      install(routes({
        ["pane process-info"] = patched("process_info_claude", function(data)
          data.result.process_info.foreground_processes = {}
        end),
      }))
      expect.equality(herdr.list(tools()), {})
    end)

    it("falls back from foreground_cwd to cwd", function()
      install(routes({
        ["pane list"] = patched("pane_list", function(data)
          data.result.panes[2].foreground_cwd, data.result.panes[2].cwd = nil, "/work/only-cwd"
        end),
      }))
      local sessions = herdr.list(tools())
      expect.equality(
        vim.tbl_map(function(s)
          return { s.id, s.cwd }
        end, sessions),
        { { "herdr:w1:p1", "/work/proj" }, { "herdr:w1:p2", "/work/only-cwd" }, { "herdr:w2:p2", "/work/two" } }
      )
    end)

    it("fails the listing for a tool pane that reports no cwd", function()
      for _, empty in ipairs({ false, true }) do
        install(routes({
          ["pane list"] = patched("pane_list", function(data)
            data.result.panes[1].foreground_cwd, data.result.panes[1].cwd = empty and "" or nil, nil
          end),
        }))
        local sessions, err = herdr.list(tools())
        expect.equality(sessions, nil)
        expect.equality({ err.id, err.msg }, { "backend_error", "herdr printed no working directory for pane w1:p1" })
      end
    end)

    it("maps an unrecognized agent_status to unknown", function()
      install(routes({
        ["pane list"] = patched("pane_list", function(data)
          data.result.panes[1].agent_status = "bogus"
        end),
      }))
      expect.equality(herdr.list(tools())[1].state, "unknown")
    end)

    it("returns an empty list for a herdr with no panes", function()
      install(routes({ ["pane list"] = fixture("pane_list_empty") }))
      expect.equality(herdr.list(tools()), {})
    end)

    it("lists no panes, and no error, when no herdr server is running", function()
      install(routes({ ["pane list"] = failing("server_not_running") }))
      expect.equality({ herdr.list(tools()) }, { {} })
      expect.equality(rec.argvs(), { { "herdr", "pane", "list" } })
    end)

    it("still reports every other pane list failure", function()
      -- Each row is the stderr herdr printed and a token of its cause, which the error must carry.
      for _, row in ipairs({
        { failing("server_unavailable").stderr, "server_unavailable" },
        { "not json\n", "not json" },
        { "\n" },
      }) do
        install(routes({ ["pane list"] = { code = 1, stdout = "", stderr = row[1] } }))
        local sessions, err = herdr.list(tools())
        expect.equality(sessions, nil)
        expect.equality({ err.id, err.code }, { "backend_error", 1 })
        expect.equality(row[2] == nil or err.msg:find(row[2], 1, true) ~= nil, true)
      end
    end)

    it("reports a failing process-info as backend_error", function()
      install(routes({ ["pane process-info"] = failing("error") }))
      local sessions, err = herdr.list(tools())
      expect.equality(sessions, nil)
      expect.equality(err.id, "backend_error")
    end)

    it("reports a malformed response as backend_error", function()
      for _, body in ipairs({
        "not json",
        "",
        "[]",
        '{"id":"x","result":{"type":"pane_list"}}',
        '{"id":"x","result":{"type":"pane_list","panes":"nope"}}',
        '{"id":"x","result":{"type":"pane_list","panes":[{"agent":"claude"}]}}',
      }) do
        install(routes({ ["pane list"] = body }))
        local sessions, err = herdr.list(tools())
        expect.equality(sessions, nil)
        expect.equality(err.id, "backend_error")
      end
      install(routes({ ["pane process-info"] = '{"id":"x","result":{"type":"pane_process_info"}}' }))
      local _, err = herdr.list(tools())
      expect.equality(err.id, "backend_error")
    end)
  end)

  describe("start", function()
    local function routes(extra)
      return vim.tbl_extend("force", {
        ["agent list"] = fixture("agent_list"),
        ["pane split"] = fixture("pane_split"),
        ["agent start"] = fixture("agent_started"),
        ["pane process-info"] = SHELL_PROCESS,
        ["pane close"] = fixture("ok"),
      }, extra or {})
    end

    ---@param name? string
    ---@param cmd? string[]
    local function tool(name, cmd)
      name = name or "claude"
      return {
        name = name,
        cmd = cmd or { name },
        env = {},
        is_proc = function(info)
          return info.cmd == name
        end,
      }
    end

    before_each(function()
      vim.env.HERDR_PANE_ID = "w1:p1"
    end)

    it("splits beside nvim's own pane by id without focus, then starts the agent in the new pane", function()
      install(routes())
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(err, nil)
      expect.equality(rec.argvs(), {
        { "herdr", "agent", "list" },
        { "herdr", "pane", "split", "--pane", "w1:p1", "--direction", "right", "--cwd", "/work/proj", "--no-focus" },
        {
          "herdr",
          "agent",
          "start",
          "sku-claude-3",
          "--kind",
          "claude",
          "--pane",
          "w1:p4",
          "--timeout",
          "30000",
        },
        { "herdr", "pane", "process-info", "--pane", "w1:p4" },
      })
      expect.equality(session, {
        id = "herdr:w1:p4",
        backend = "herdr",
        tool = "claude",
        cwd = "/work/proj-real",
        pid = SELF_PID,
        proc_name = SELF_NAME,
        state = "idle",
        pane_id = "w1:p4",
      })
    end)

    it("passes one --env per entry, sorted, before --no-focus", function()
      install(routes())
      herdr.start(tool(), { cwd = "/work/proj", env = { ZED = "last one", ALPHA = "a=b" } })
      expect.equality(rec.argvs()[2], {
        "herdr",
        "pane",
        "split",
        "--pane",
        "w1:p1",
        "--direction",
        "right",
        "--cwd",
        "/work/proj",
        "--env",
        "ALPHA=a=b",
        "--env",
        "ZED=last one",
        "--no-focus",
      })
    end)

    it("passes tool.cmd[2..] after -- and nothing else of the command", function()
      install(routes())
      herdr.start(tool("copilot", { "copilot", "--banner", "two words" }), { cwd = "/work/proj", env = {} })
      expect.equality(rec.argvs()[3], {
        "herdr",
        "agent",
        "start",
        "sku-copilot-1",
        "--kind",
        "copilot",
        "--pane",
        "w1:p4",
        "--timeout",
        "30000",
        "--",
        "--banner",
        "two words",
      })
    end)

    it("waits longer for agent start than herdr's own --timeout", function()
      install(routes())
      herdr.start(tool(), { cwd = "/work/proj", env = {} })
      local start_call = rec.calls[3]
      expect.equality(start_call.opts.timeout_ms > tonumber(after(start_call.argv, "--timeout")), true)
    end)

    it("uses the requested cwd when herdr reports none", function()
      install(routes({ ["agent start"] = fixture("agent_started_no_cwd") }))
      local session = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session.cwd, "/work/proj")
    end)

    it("refuses a tool that is not a herdr agent kind before running anything", function()
      install(routes())
      local session, err = herdr.start(tool("aider"), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 0)
    end)

    it("refuses a command that is not the executable herdr launches for the kind", function()
      install(routes())
      local _, err = herdr.start(tool("claude", { "/usr/local/bin/claude" }), { cwd = "/work/proj", env = {} })
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 0)
      _, err = herdr.start(tool("cursor", { "cursor" }), { cwd = "/work/proj", env = {} })
      expect.equality(err.id, "backend_error")
      install(routes())
      local session = herdr.start(tool("cursor", { "cursor-agent" }), { cwd = "/work/proj", env = {} })
      expect.equality(session ~= nil, true)
      expect.equality(after(rec.argvs()[3], "--kind"), "cursor")
    end)

    it("creates nothing when agent list fails", function()
      install(routes({ ["agent list"] = failing("error") }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 1)
    end)

    it("starts no agent and closes nothing when the split fails", function()
      install(routes({ ["pane split"] = failing("error") }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 2)
    end)

    it("rejects a split response without a pane id", function()
      install(routes({ ["pane split"] = '{"id":"x","result":{"type":"pane_info","pane":{}}}' }))
      local _, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 2)
    end)

    it("keeps an agent that is blocked during startup: no pane close, a session with state blocked", function()
      install(routes({ ["agent start"] = failing("agent_start_not_ready") }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(err, nil)
      expect.equality(session, {
        id = "herdr:w1:p4",
        backend = "herdr",
        tool = "claude",
        cwd = "/work/proj",
        pid = SELF_PID,
        proc_name = SELF_NAME,
        state = "blocked",
        pane_id = "w1:p4",
      })
      expect.equality(rec.argvs()[4], { "herdr", "pane", "process-info", "--pane", "w1:p4" })
      expect.equality(#rec.calls, 4)
    end)

    it("returns backend_error and closes the pane when a blocked agent's shell is not visible here", function()
      install(routes({
        ["agent start"] = failing("agent_start_not_ready"),
        ["pane process-info"] = process_info("process_info_claude", { [4200] = GONE_PID }),
      }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 5)
      expect.equality(rec.argvs()[4][3], "process-info")
      expect.equality(rec.argvs()[5], { "herdr", "pane", "close", "w1:p4" })
    end)

    it("closes exactly the pane it just split for every agent start failure, and returns the start error", function()
      for _, row in ipairs({
        { failing("error"), 1 },
        { failing("agent_start_timeout"), 1 },
        { { code = 2, stdout = "", stderr = "missing required --kind\n" }, 2 },
        { { code = 1, stdout = "", stderr = "" }, 1 },
        { { code = 0, stdout = "not json", stderr = "" }, 0 },
        { { code = 0, stdout = '{"id":"x","result":{"type":"agent_started"}}', stderr = "" } },
        { { run_error = { id = "backend_error", msg = "timed out" } } },
      }) do
        -- The tool is in front of the pane: a timeout still closes it, and no foreground check runs.
        install(routes({ ["agent start"] = row[1], ["pane process-info"] = CLAUDE_PROCESS }))
        local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
        expect.equality(session, nil)
        expect.equality({ err.id, err.code }, { "backend_error", row[2] })
        expect.equality(rec.argvs()[4], { "herdr", "pane", "close", "w1:p4" })
        expect.equality(#rec.calls, 4)
      end
    end)

    it("words invalid JSON from agent start and pane list as exec does", function()
      install(routes({ ["agent start"] = "not json", ["pane list"] = "not json" }))
      local _, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      local _, listed = herdr.list({})
      local _, raw = exec.json({ "herdr", "pane", "list" })
      expect.equality({ err.msg, listed.msg }, { raw.msg, raw.msg })
    end)

    it("still returns the start error when the cleanup close fails too", function()
      install(routes({ ["agent start"] = failing("error"), ["pane close"] = failing("error") }))
      local _, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(err.id, "backend_error")
      expect.equality(#rec.calls, 4)
    end)

    it("returns backend_error and closes the pane when the shell pid is not a process here", function()
      install(routes({ ["pane process-info"] = process_info("process_info_claude", { [4200] = GONE_PID }) }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(rec.argvs()[#rec.calls], { "herdr", "pane", "close", "w1:p4" })
    end)

    it("returns backend_error and closes the pane when process-info has no shell pid", function()
      install(routes({
        ["pane process-info"] = patched("process_info_claude", function(data)
          data.result.process_info.shell_pid = nil
        end),
      }))
      local session, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(session, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(rec.argvs()[#rec.calls], { "herdr", "pane", "close", "w1:p4" })
    end)

    it("says when the close of the pane of a start that failed after the agent started failed too", function()
      install(routes({
        ["pane process-info"] = process_info("process_info_claude", { [4200] = GONE_PID }),
        ["pane close"] = failing("error"),
      }))
      local _, err = herdr.start(tool(), { cwd = "/work/proj", env = {} })
      expect.equality(err.msg:find("closing the new pane w1:p4 also failed", 1, true) ~= nil, true)
    end)
  end)

  describe("send", function()
    local function routes(extra)
      return vim.tbl_extend("force", {
        ["pane get"] = fixture("pane_get_idle"),
        ["pane process-info"] = CLAUDE_PROCESS,
        ["pane send-text"] = fixture("ok"),
      }, extra or {})
    end

    ---The core hands a backend the session's tool (`actions`); this does the same.
    local function send(session, text)
      return herdr.send(session, text, tools().claude)
    end

    it("re-reads the state and the foreground, then sends the text as one literal argv element", function()
      install(routes())
      local text = "  fix @a.lua :L3\n--flag 'quoted' $HOME\n"
      expect.equality(send(pane_session(), text) ~= nil, true)
      expect.equality(rec.argvs(), {
        { "herdr", "pane", "get", "w1:p1" },
        { "herdr", "pane", "process-info", "--pane", "w1:p1" },
        { "herdr", "pane", "send-text", "w1:p1", text },
      })
    end)

    it("sends for every readable state except blocked", function()
      for _, state in ipairs({ "idle", "working", "done", "unknown" }) do
        install(routes({
          ["pane get"] = patched("pane_get_idle", function(data)
            data.result.pane.agent_status = state
          end),
        }))
        expect.equality(send(pane_session(), "x") ~= nil, true)
        expect.equality(#rec.calls, 3)
      end
    end)

    it("refuses and sends nothing when the tool is not in front of the pane", function()
      -- Each row is the process-info answer and a token the error must carry.
      for _, row in ipairs({
        -- The shell is in front: the text would be run.
        { process_info("process_info_claude", { [4200] = SELF_PID, [4242] = SELF_PID }), "shell" },
        { process_info("process_info_claude", { [4241] = GONE_PID, [4242] = GONE_PID }), "not visible" },
        {
          patched("process_info_claude", function(data)
            data.result.process_info.foreground_processes = {}
          end),
          "no foreground",
        },
        { failing("error") },
      }) do
        install(routes({ ["pane process-info"] = row[1] }))
        local ok, err = send(pane_session(), "hello")
        expect.equality(ok, nil)
        expect.equality(err.id, "backend_error")
        expect.equality(row[2] == nil or err.msg:find(row[2], 1, true) ~= nil, true)
        expect.equality(#rec.calls, 2)
      end
    end)

    ---process-info whose foreground entry (pid this nvim) is cmd.exe with `argv`, as herdr shows an npm shim on Windows.
    local function cmd_front(argv)
      return patched("process_info_claude", function(data)
        local info = data.result.process_info
        local entry = info.foreground_processes[2]
        entry.pid, info.foreground_process_group_id = SELF_PID, SELF_PID
        entry.argv0, entry.name, entry.argv = [[C:\Windows\system32\cmd.exe]], "cmd.exe", argv
      end)
    end

    ---Run `fn` while this nvim (the cmd.exe of `cmd_front`) has one live child named `name`, as cmd /c has while the
    ---tool runs. Both reads are stubbed: a real child here would be named after the test runner, not what a shim runs.
    ---@param name string
    ---@param fn fun()
    local function with_child(name, fn)
      local children, get_name = vim.api.nvim_get_proc_children, proc.name
      local child = SELF_PID + 1
      vim.api.nvim_get_proc_children = function(pid)
        return pid == SELF_PID and { child } or children(pid)
      end
      proc.name = function(pid)
        return pid == child and name or get_name(pid)
      end
      local ok, err = pcall(fn)
      vim.api.nvim_get_proc_children, proc.name = children, get_name
      if not ok then
        error(err, 0)
      end
    end

    ---@param argv string[]
    local function refused(argv)
      install(routes({ ["pane process-info"] = cmd_front(argv) }))
      local ok, err = send(pane_session(), "x")
      expect.equality({ argv, ok, err.id }, { argv, nil, "backend_error" })
      expect.equality(err.msg:find("claude", 1, true) ~= nil and err.msg:find("other", 1, true) == nil, true)
      expect.equality(#rec.calls, 2)
    end

    -- Seen on windows-latest (PR #57): `npm i -g` installs claude.cmd, and herdr's foreground is `cmd.exe /c <shim>`,
    -- the shim word unquoted. The tool's own arguments follow it in the same word.
    it("sends when the front is cmd.exe /c running the tool's .cmd shim, with a live child", function()
      with_child("node.exe", function()
        for _, argv in ipairs({
          { [[C:\Windows\system32\cmd.exe]], "/c", [[D:\npm\claude.cmd]] },
          { "cmd.exe", "/C", [[D:\npm\Claude.CMD]], "ARGV_MARKER" },
          { "cmd.exe", "/c", [[D:\npm\claude.cmd --resume]] },
          { "cmd.exe", "/c", [["D:\my npm\claude.cmd" --resume]] },
          { "cmd.exe", "/c", [["D:\foo.cmd bar\claude.cmd"]] },
        }) do
          install(routes({ ["pane process-info"] = cmd_front(argv) }))
          expect.equality({ argv, send(pane_session(), "x") ~= nil }, { argv, true })
        end
      end)
    end)

    it("refuses cmd.exe in front unless it is /c with a .cmd file named after the tool", function()
      with_child("node.exe", function()
        for _, argv in ipairs({
          { "cmd.exe" },
          { "cmd.exe", "/k", [[D:\npm\claude.cmd]] },
          { "cmd.exe", "/d", "/s", "/c", [[D:\npm\claude.cmd]] },
          { "cmd.exe", "/c", [[D:\claude\other.cmd]] },
          { "cmd.exe", "/c", [[D:\x\other.cmd]], "claude" },
          { "cmd.exe", "/c", [[D:\x\other.cmd D:\npm\claude.cmd]] },
          { "cmd.exe", "/c", [[D:\npm\claude.exe]] },
          { "cmd.exe", "/c", [[D:\npm\claude.bat]] },
          { "cmd.exe", "/c", [[D:\npm\claude.cmdx]] },
          { "cmd.exe", "/c", "claude" },
          { "cmd.exe", "/c", [[D:\npm\.cmd]] },
          -- The file is the first word: another program can run a path that names the tool.
          { "cmd.exe", "/c", [[more D:\npm\claude.cmd]] },
          { "cmd.exe", "/c", [[D:\x\other.exe D:\npm\claude.cmd]] },
          { "cmd.exe", "/c", [[notepad claude.cmd]] },
          -- Unquoted, a path with a space cannot be told from a program and its argument.
          { "cmd.exe", "/c", [[D:\my npm\claude.cmd]] },
        }) do
          refused(argv)
        end
      end)
    end)

    -- Windows keeps a dead parent's pid in its children's records and reuses pids, so a stray can look like cmd's child.
    it("takes cmd.exe /c with the tool's shim only while its child is node.exe or the tool", function()
      local argv = { "cmd.exe", "/c", [[D:\npm\claude.cmd]] }
      for _, row in ipairs({
        { "node.exe", true },
        { "NODE.EXE", true },
        { "claude.exe", true },
        { "nvim.exe", false },
        { "codex.exe", false },
        { "node", false },
      }) do
        with_child(row[1], function()
          install(routes({ ["pane process-info"] = cmd_front(argv) }))
          expect.equality({ row[1], send(pane_session(), "x") ~= nil }, row)
        end)
      end
    end)

    it("refuses, and does not raise, when the children of cmd.exe cannot be read", function()
      local children = vim.api.nvim_get_proc_children
      MiniTest.finally(function()
        vim.api.nvim_get_proc_children = children
      end)
      vim.api.nvim_get_proc_children = function()
        error("pgrep failed")
      end
      refused({ "cmd.exe", "/c", [[D:\npm\claude.cmd]] })
    end)

    -- After Ctrl+C ends the tool, cmd waits at "Terminate batch job (Y/N)?" with the same argv and no child; the rest of
    -- the text would reach the pane's shell.
    it("refuses cmd.exe /c with the tool's shim once it has no live child", function()
      local children = vim.api.nvim_get_proc_children
      MiniTest.finally(function()
        vim.api.nvim_get_proc_children = children
      end)
      vim.api.nvim_get_proc_children = function()
        return {}
      end
      refused({ "cmd.exe", "/c", [[D:\npm\claude.cmd]] })
    end)

    ---process-info whose foreground entry (pid this nvim) is node with `argv` and `argv0` (default "node"), its name as
    ---herdr shows it on Windows.
    ---@param argv string[]
    ---@param argv0? string
    local function node_front(argv, argv0)
      return patched("process_info_claude", function(data)
        local info = data.result.process_info
        local entry = info.foreground_processes[2]
        entry.pid, info.foreground_process_group_id = SELF_PID, SELF_PID
        entry.argv0, entry.name, entry.argv = argv0 or "node", "node.exe", argv
      end)
    end

    -- Seen on windows-latest (diag run 46855717572): an npm shim runs node, and herdr's argv holds the script, a path
    -- with a space as one word. Windows has no ps, and the after_each refuses any command but herdr.
    it("reads the script node runs from herdr's argv, never from ps", function()
      for _, row in ipairs({
        { { "node", "/opt/npm sp/bin/claude.js" }, true },
        { { "node", "--require", "/opt/hook.js", "/opt/bin/claude.js", "--resume" }, true },
        { { "node", "/opt/bin/other.js", "claude" }, false },
        { { "node", "-e", "require('/opt/bin/claude.js')" }, false },
        { { "node" }, false },
      }) do
        install(routes({ ["pane process-info"] = node_front(row[1]) }))
        local ok, err = send(pane_session(), "x")
        expect.equality(
          { row[1], ok ~= nil, err and err.id },
          { row[1], row[2], not row[2] and "backend_error" or nil }
        )
        expect.equality(#rec.calls, row[2] and 3 or 2)
      end
    end)

    -- herdr's own Windows process-tree test has node.exe as argv0 and first argv word (a shim that runs the node.exe
    -- beside it, "%dp0%\node.exe"). On Windows an executable extension names the same program.
    it("takes node.exe, bare or as a path, as node on Windows", function()
      local windows = exec.WINDOWS
      MiniTest.finally(function()
        exec.WINDOWS = windows
      end)
      exec.WINDOWS = true
      for _, node in ipairs({ "node.exe", "NODE.EXE", "C:/Program Files/nodejs/node.exe" }) do
        install(routes({ ["pane process-info"] = node_front({ node, "C:/npm/node_modules/x/bin/claude.js" }, node) }))
        expect.equality({ node, send(pane_session(), "x") ~= nil }, { node, true })
      end
    end)

    -- herdr 0.9.5 on Linux leaves argv0 out and names a process by its comm (src/platform/linux.rs:388 and :644), so an
    -- `exec -a claude bash` front is name "bash" with argv0 only as argv's first word; seen live (herdr.sh in ubuntu:26.04,
    -- "argv0 nil name bash"). herdr's own detection reads that word (src/detect/mod.rs:668).
    it("reads argv0 from argv's first word when herdr leaves argv0 out, as on Linux", function()
      for _, row in ipairs({
        { { "claude", "--resume" }, true },
        { { "/usr/local/bin/claude" }, true },
        { { "bash", "/tmp/claude" }, false },
        { {}, false },
      }) do
        install(routes({
          ["pane process-info"] = patched("process_info_claude", function(data)
            local info = data.result.process_info
            local entry = info.foreground_processes[2]
            entry.pid, info.foreground_process_group_id = SELF_PID, SELF_PID
            entry.argv0, entry.name, entry.argv = nil, "bash", row[1]
          end),
        }))
        local ok, err = send(pane_session(), "x")
        expect.equality(
          { row[1], ok ~= nil, err and err.id },
          { row[1], row[2], not row[2] and "backend_error" or nil }
        )
        expect.equality(#rec.calls, row[2] and 3 or 2)
      end
    end)

    -- herdr leaves argv out too when it cannot read the command line (src/platform/linux.rs:381-383: on WSL, or a
    -- process whose cmdline is gone), and serializes neither key (src/api/schema/panes.rs:511-513). A JSON null decodes
    -- to nil the same way (exec.decode). Then only the name is left to match.
    it("matches by name alone when herdr gives neither argv0 nor argv, absent or null", function()
      for _, row in ipairs({
        { "bash", nil, false },
        { "claude", nil, true },
        { "bash", vim.NIL, false },
        { "claude", vim.NIL, true },
      }) do
        install(routes({
          ["pane process-info"] = patched("process_info_claude", function(data)
            local info = data.result.process_info
            local entry = info.foreground_processes[2]
            entry.pid, info.foreground_process_group_id = SELF_PID, SELF_PID
            entry.name, entry.argv0, entry.argv = row[1], row[2], row[2]
          end),
        }))
        local label = row[1] .. (row[2] == nil and " absent" or " null")
        local ok, err = send(pane_session(), "x")
        expect.equality({ label, ok ~= nil, err and err.id }, { label, row[3], not row[3] and "backend_error" or nil })
        expect.equality(#rec.calls, row[3] and 3 or 2)
      end
    end)

    it("names the pid and the program that is in front", function()
      install(routes({
        ["pane process-info"] = patched("process_info_claude", function(data)
          local info = data.result.process_info
          info.foreground_processes[2].pid, info.foreground_process_group_id = SELF_PID, SELF_PID
          info.foreground_processes[2].argv0, info.foreground_processes[2].name = "vim", "vim"
        end),
      }))
      local ok, err = send(pane_session(), "hello")
      expect.equality(ok, nil)
      expect.equality(err.id, "backend_error")
      expect.equality(err.msg:find(tostring(SELF_PID), 1, true) ~= nil, true)
      expect.equality(err.msg:find("argv0 vim", 1, true) ~= nil, true)
      expect.equality(err.msg:find("nothing was sent", 1, true) ~= nil, true)
      expect.equality(#rec.calls, 2)
    end)

    it("refuses a blocked pane with session_blocked and sends nothing", function()
      install(routes({ ["pane get"] = fixture("pane_get_blocked") }))
      local ok, err = send(pane_session(), "hello")
      expect.equality(ok, nil)
      local _, want = contract.guard_send(pane_session(), function()
        return true
      end)
      expect.equality(err, want)
      expect.equality(rec.argvs(), { { "herdr", "pane", "get", "w1:p1" } })
    end)

    it("refuses with status_unreadable when the read fails, and sends nothing", function()
      install(routes({ ["pane get"] = failing("error") }))
      local ok, err = send(pane_session(), "hello")
      expect.equality(ok, nil)
      expect.equality({ err.id, err.code }, { "status_unreadable", 1 })
      expect.equality(#rec.calls, 1)
    end)

    it("refuses with status_unreadable when the read is ambiguous, and sends nothing", function()
      for _, body in ipairs({
        "not json",
        "",
        fixture("pane_get_unrecognized"),
        '{"id":"x","result":{"type":"pane_info"}}',
        '{"id":"x","result":{"type":"pane_info","pane":{"pane_id":"w1:p1"}}}',
        '{"id":"x","result":{"type":"pane_info","pane":{"agent_status":null}}}',
      }) do
        install(routes({ ["pane get"] = body }))
        local ok, err = send(pane_session(), "hello")
        expect.equality(ok, nil)
        expect.equality(err.id, "status_unreadable")
        expect.equality(#rec.calls, 1)
      end
    end)

    it("names the pane when herdr reports a state it does not know", function()
      install(routes({ ["pane get"] = fixture("pane_get_unrecognized") }))
      local _, err = send(pane_session(), "hello")
      expect.equality(err.msg:find("w1:p1", 1, true) ~= nil and err.msg:find("agent_status", 1, true) ~= nil, true)
    end)

    it("reports a failing send-text as backend_error", function()
      install(routes({ ["pane send-text"] = failing("error") }))
      local ok, err = send(pane_session(), "hello")
      expect.equality(ok, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 1 })
    end)
  end)

  describe("submit and focus", function()
    it("submit sends the Enter key to the pane", function()
      install({ ["pane send-keys"] = fixture("ok") })
      expect.equality(herdr.submit(pane_session()) ~= nil, true)
      expect.equality(rec.argvs(), { { "herdr", "pane", "send-keys", "w1:p1", "Enter" } })
    end)

    it("submit reports a failure as backend_error", function()
      install({ ["pane send-keys"] = failing("error") })
      local ok, err = herdr.submit(pane_session())
      expect.equality(ok, nil)
      expect.equality(err.id, "backend_error")
    end)

    it("focus uses agent focus on the pane id, never pane focus", function()
      install({ ["agent focus"] = fixture("ok") })
      expect.equality(herdr.focus(pane_session()) ~= nil, true)
      expect.equality(rec.argvs(), { { "herdr", "agent", "focus", "w1:p1" } })
    end)

    it("focus reports a failure as backend_error", function()
      install({ ["agent focus"] = failing("error") })
      local ok, err = herdr.focus(pane_session())
      expect.equality(ok, nil)
      expect.equality(err.id, "backend_error")
    end)
  end)
end)
