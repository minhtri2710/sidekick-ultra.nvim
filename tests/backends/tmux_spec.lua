-- The fixtures in tests/fixtures/tmux follow the shapes a tmux 3.8 probe printed in D8. What is still unverified is
-- listed in UNVERIFIED.txt there. Every tmux call goes through the exec seam; no spec runs tmux.
local errors = require("sidekick-ultra.errors")
local exec = require("sidekick-ultra.exec")
local fake = require("tests.helpers.fake")
local helper = require("tests.helpers.backend")
local notify = require("tests.helpers.notify")
local registry = require("sidekick-ultra.registry")
local tmux = require("sidekick-ultra.backends.tmux")
local tools = require("sidekick-ultra.tools")

local expect = MiniTest.expect
local SECRET = helper.SECRET
local fixture = helper.fixtures("tmux", ".txt")

-- The working directory is the last field, and falls back to the start path when tmux has no current path.
local LIST_FORMAT = "#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{pane_tty}\t"
  .. "#{?pane_current_path,#{pane_current_path},#{pane_start_path}}"
local WORK = "/private/tmp/sku-live-tmux/work"

---@param stderr string
---@return table
local function bad(stderr)
  return { code = 1, stdout = "", stderr = stderr }
end

-- ps -p for a pid that is gone: exit 1 and nothing on either stream.
local GONE = { code = 1, stdout = "", stderr = "" }

---The foreground check's answer for any pid that leads the foreground group of `tty`: ps prints the pid as the tpgid.
---@param tty string
---@return fun(pid: integer): string
local function leads(tty)
  return function(pid)
    return ("%d %s\n"):format(pid, tty)
  end
end

---The route of the `ps` calls: `args` answers `ps -o args=` (the script of an interpreter), `term` answers
---`ps -o tpgid= -o tty=` (the foreground check of a matched pid). Each is one answer for every pid, a function of the pid
---(see `leads`), or a table pid -> answer (a pid without one is gone); nil makes that call fail the case.
---@param args? string|table
---@param term? string|table
---@return fun(n: integer, argv: string[]): string|table
local function ps_answers(args, term)
  return function(_, argv)
    local spec = vim.tbl_contains(argv, "tpgid=") and term or args
    if type(spec) == "function" then
      spec = spec(tonumber(argv[#argv]))
    elseif type(spec) == "table" and spec.code == nil then
      spec = spec[tonumber(argv[#argv])] or GONE
    end
    return spec or { code = 97, stdout = "", stderr = "unexpected ps call" }
  end
end

---The foreground check's `ps` call for `pid`.
---@param pid integer
---@return string[]
local function term_call(pid)
  return { "ps", "-o", "tpgid=", "-o", "tty=", "-p", tostring(pid) }
end

---The `display-message` answers of a send or submit: `tty` answers `#{pane_tty}` (the foreground check of send),
---`modes` answers `#{pane_in_mode}`.
---@param tty string|table
---@param modes string|table
---@return fun(n: integer, argv: string[]): string|table
local function pane_answers(tty, modes)
  return function(_, argv)
    return argv[#argv] == "#{pane_tty}" and tty or modes
  end
end

---Replace `exec.run`. `routes` maps the subcommand (the first argument after `-u` and an optional `-S <socket>`, or
---`ps` for a `ps` call) to its answer (see the recorder in tests/helpers/backend.lua). A subcommand without a route
---fails the case.
---@param routes table<string, string|table|fun(n: integer, argv: string[]): string|table>
local function record(routes)
  return helper.record(routes, function(argv)
    return argv[1] == "ps" and "ps" or argv[3] == "-S" and argv[5] or argv[3]
  end)
end

---A process table for `proc.name` / `nvim_get_proc_children`: pid -> { name, kids }. A pid without an entry is
---unreadable (no name, and the children read fails). A list of names is a process that execs on: each read of its name
---gives the next one, and the last one stays. A function is called at each read for the name.
---@param procs table<integer, { name: string|string[]|fun(): string, kids?: integer[] }>
---@return fun() restore
---@return table<integer, integer> visits how many times each pid's children were read
local function fake_procs(procs)
  local proc = require("sidekick-ultra.proc")
  local name, children = proc.name, vim.api.nvim_get_proc_children
  local visits, reads = {}, {}
  proc.name = function(pid)
    local p = procs[pid]
    if p and type(p.name) == "table" then
      reads[pid] = math.min((reads[pid] or 0) + 1, #p.name)
      return p.name[reads[pid]]
    end
    if p and type(p.name) == "function" then
      return p.name()
    end
    return p and p.name
  end
  vim.api.nvim_get_proc_children = function(pid)
    local p = procs[pid]
    if not p then
      error("no such process")
    end
    visits[pid] = (visits[pid] or 0) + 1
    -- A walk that revisits a pid would never end on a cycle; cut it off so a broken walk fails instead of hanging.
    return visits[pid] > 3 and {} or p.kids or {}
  end
  return function()
    proc.name, vim.api.nvim_get_proc_children = name, children
  end, visits
end

---Replace the clock (vim.uv.hrtime) and vim.wait for the rest of the case: the clock moves only by start's sleeps (a
---wait with no condition), so a start that waits to its bound takes no real time. A wait with a condition runs the real
---one. Each sleep is recorded as { ms, fast_only }; the `interrupt_at`-th sleep ends as a user's interrupt does.
---@param interrupt_at? integer
---@return table[] sleeps
local function fake_clock(interrupt_at)
  local orig_wait, orig_hrtime, clock, sleeps = vim.wait, vim.uv.hrtime, 0, {}
  vim.uv.hrtime = function()
    return clock * 1e6
  end
  vim.wait = function(ms, cond, interval, fast_only)
    if cond then
      return orig_wait(ms, cond, interval, fast_only)
    end
    table.insert(sleeps, { ms, fast_only })
    if #sleeps == interrupt_at then
      return false, -2
    end
    clock = clock + ms
    return false, -1
  end
  MiniTest.finally(function()
    vim.wait, vim.uv.hrtime = orig_wait, orig_hrtime
  end)
  return sleeps
end

---start's sleeps (see helper.start_sleeps), during which only fast events run: the first `n`, or with `bound` every
---sleep of a wait that reaches it.
---@param n? integer
---@param bound? integer
---@return table[]
local function steps(n, bound)
  return vim.tbl_map(function(ms)
    return { ms, true }
  end, helper.start_sleeps(n, bound))
end

describe("tmux backend", function()
  local rec, restore_procs, dir
  local env = {}
  local VARS = { "TMUX", "TMUX_PANE", "TERM_PROGRAM", "PATH" }

  ---@param tmux_opts? table the `tmux` options besides `enabled`
  local function setup(tmux_opts)
    fake.reset({ claude = { cmd = fake.INSTALLED }, codex = { cmd = fake.INSTALLED } }, { tmux = { enabled = false } })
    tmux.setup(tmux_opts or {})
  end

  ---Install a fake process table (replacing any earlier one); returns the visit counts.
  ---@param table_ table
  local function use_procs(table_)
    if restore_procs then
      restore_procs()
    end
    local restore, visits = fake_procs(table_)
    restore_procs = restore
    return visits
  end

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    for _, var in ipairs(VARS) do
      env[var] = vim.env[var]
    end
    setup()
    -- Every pid is unreadable unless a case installs a table: no case depends on the host's process table.
    use_procs({})
  end)

  after_each(function()
    if restore_procs then
      restore_procs()
      restore_procs = nil
    end
    for _, var in ipairs(VARS) do
      vim.env[var] = env[var]
    end
    vim.fn.delete(dir, "rf")
    if rec then
      rec.restore()
      rec = nil
    end
  end)

  it("defines no is_running of its own, so the registry checks its pid and process name", function()
    expect.equality(tmux.is_running, nil)
  end)

  describe("available", function()
    it("is the tmux found on PATH, with PATH as its source", function()
      -- Never run (available() only looks the name up).
      local bin = fake.stub(dir, "tmux")
      vim.env.PATH = dir
      expect.equality({ tmux.available() }, { true, bin, "PATH" })
      vim.env.PATH = "/nonexistent-sku-path"
      expect.equality({ tmux.available() }, { false })
    end)
  end)

  describe("inside", function()
    local function inside(tmux_var, pane)
      vim.env.TMUX, vim.env.TMUX_PANE = tmux_var, pane
      return tmux.inside()
    end

    it("needs both TMUX and TMUX_PANE to be non-empty", function()
      expect.equality(inside("/tmp/t.sock,100,0", "%3"), true)
      expect.equality(inside(nil, "%3"), false)
      expect.equality(inside("", "%3"), false)
      expect.equality(inside("/tmp/t.sock,100,0", nil), false)
      expect.equality(inside("/tmp/t.sock,100,0", ""), false)
    end)

    it("with tmux.socket set, needs nvim's own server to be that socket", function()
      local real = dir .. "/real"
      vim.fn.mkdir(real, "p")
      vim.fn.writefile({}, real .. "/t.sock")
      vim.uv.fs_symlink(real, dir .. "/link")
      local function with_socket(socket, tmux_var)
        setup({ socket = socket })
        return inside(tmux_var, "%3")
      end
      expect.equality(with_socket(real .. "/t.sock", real .. "/t.sock,100,0"), true)
      -- Equal after normalizing, and equal as real paths through a symlinked directory.
      expect.equality(with_socket(dir .. "//real/./t.sock", real .. "/t.sock,100,0"), true)
      expect.equality(with_socket(dir .. "/link/t.sock", real .. "/t.sock,100,0"), true)
      -- A socket that does not exist (no realpath) still compares equal after normalizing.
      expect.equality(with_socket(dir .. "//gone/./t.sock", dir .. "/gone/t.sock,100,0"), true)
      -- Another server, or one that does not exist: not inside.
      expect.equality(with_socket(dir .. "/other.sock", real .. "/t.sock,100,0"), false)
      expect.equality(with_socket(real .. "/t.sock", dir .. "/other.sock,100,0"), false)
      -- The pane and TMUX are still required.
      expect.equality(with_socket(real .. "/t.sock", nil), false)
      setup({ socket = real .. "/t.sock" })
      expect.equality(inside(real .. "/t.sock,100,0", nil), false)
    end)

    it("without tmux.socket, ignores which server TMUX names", function()
      expect.equality(inside("/anywhere/else.sock,100,0", "%3"), true)
    end)

    it("does not look at TERM_PROGRAM", function()
      vim.env.TERM_PROGRAM = "iTerm.app"
      expect.equality(inside("/tmp/t.sock,100,0", "%3"), true)
    end)
  end)

  describe("command line", function()
    it("calls tmux with no -S and no -L by default", function()
      rec = record({ ["list-panes"] = fixture("list_panes_empty") })
      tmux.list(tools.all())
      expect.equality(rec.argvs(), { { "tmux", "-u", "list-panes", "-a", "-F", LIST_FORMAT } })
    end)

    -- Without -u a client whose locale is not UTF-8 gets every tab of the list-panes rows as "_" (seen live, LANG=C).
    it("passes -u first on every call, so tmux prints tabs to a client of any locale", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      use_procs({ [58500] = { name = "claude" } })
      rec = record({
        -- list-panes -a for list; list-panes -s for focus: nvim's own session, which does not hold %1.
        ["list-panes"] = function(_, argv)
          return argv[4] == "-s" and "$0\t%0\n" or fixture("list_panes_empty")
        end,
        ["split-window"] = fixture("split_window"),
        ["display-message"] = pane_answers("/dev/ttys001\n", "0\n"),
        ps = ps_answers(nil, "7 ttys001\n"),
        ["send-keys"] = "",
        ["load-buffer"] = "",
        ["paste-buffer"] = "",
        ["select-window"] = "",
      })
      local s = { pane = "%1", pid = 7 }
      expect.equality(type(tmux.list(tools.all())), "table")
      expect.equality(tmux.start(tools.get("claude"), { cwd = "/w", env = {} }) ~= nil, true)
      expect.equality(tmux.send(s, "x") ~= nil, true)
      expect.equality(tmux.submit(s) ~= nil, true)
      expect.equality(tmux.focus(s) ~= nil, true)
      local subs = {}
      for _, argv in ipairs(rec.argvs()) do
        if argv[1] ~= "ps" then
          expect.equality(vim.list_slice(argv, 1, 2), { "tmux", "-u" })
          subs[argv[3]] = true
        end
      end
      local seen = vim.tbl_keys(subs)
      table.sort(seen)
      local want = { "display-message", "list-panes", "load-buffer", "paste-buffer", "select-window", "send-keys" }
      expect.equality(seen, vim.list_extend(want, { "split-window" }))
    end)

    it("passes -S <socket> before the subcommand on every call when tmux.socket is set", function()
      setup({ socket = "/tmp/sku.sock" })
      rec = record({
        ["list-panes"] = fixture("list_panes_empty"),
        ["display-message"] = pane_answers("/dev/ttys001\n", "0\n"),
        ps = ps_answers(nil, "7 ttys001\n"),
        ["send-keys"] = "",
        ["load-buffer"] = "",
        ["paste-buffer"] = "",
        ["select-window"] = "",
      })
      local s = { pane = "%1", pid = 7 }
      expect.equality(type(tmux.list(tools.all())), "table")
      expect.equality(tmux.send(s, "x") ~= nil, true)
      expect.equality(tmux.submit(s) ~= nil, true)
      expect.equality(tmux.focus(s) ~= nil, true)
      for _, argv in ipairs(rec.argvs()) do
        -- ps is not a tmux call: no socket flag (see "interpreters").
        if argv[1] ~= "ps" then
          expect.equality(vim.list_slice(argv, 1, 4), { "tmux", "-u", "-S", "/tmp/sku.sock" })
        end
      end
    end)

    it("reports a failed command as backend_error with the exit code and the cause", function()
      rec = record({
        ["display-message"] = "0\n",
        ["send-keys"] = bad(fixture("stderr_missing_pane")),
      })
      local res, err = tmux.submit({ pane = "%99" })
      expect.equality(res, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 1 })
      expect.equality(err.msg:find("can't find pane", 1, true) ~= nil, true)
    end)

    it("returns the error of a command that could not be spawned", function()
      rec = record({
        ["list-panes"] = {
          run_error = errors.new("backend_error", "cannot run tmux: boom"),
        },
      })
      local list, err = tmux.list(tools.all())
      expect.equality({ list, err.id, err.msg }, { nil, "backend_error", "cannot run tmux: boom" })
    end)
  end)

  describe("list", function()
    local TREE = {
      [58000] = { name = "zsh", kids = { 58001 } },
      [58001] = { name = "nvim" },
      [58100] = { name = "zsh", kids = { 58101 } },
      [58101] = { name = "claude" },
      [58200] = { name = "codex" },
      [58300] = { name = "zsh", kids = { 58301 } },
      [58301] = { name = "claude" },
      [58400] = { name = "zsh" },
    }

    -- Each matched tool leads the foreground group of its pane's terminal, which list_panes.txt gives as #{pane_tty}
    -- (ps prints the terminal without /dev/). FG is for a case with one matched pane, %1, on ttys001.
    local TERMS = ps_answers(nil, { [58101] = "58101 ttys001\n", [58200] = "58200 ttys002\n" })
    local FG = ps_answers(nil, leads("ttys001"))

    it("keeps live panes whose tree runs a tool: one list-panes call, one ps per match", function()
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = TERMS })
      use_procs(TREE)
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      expect.equality(list, {
        {
          id = "tmux:%1",
          backend = "tmux",
          tool = "claude",
          cwd = WORK,
          pid = 58101,
          proc_name = "claude",
          pane = "%1",
        },
        {
          id = "tmux:%2",
          backend = "tmux",
          tool = "codex",
          cwd = WORK,
          pid = 58200,
          proc_name = "codex",
          pane = "%2",
        },
      })
      expect.equality(rec.argvs(), {
        { "tmux", "-u", "list-panes", "-a", "-F", LIST_FORMAT },
        term_call(58101),
        term_call(58200),
      })
    end)

    it("lists no pane for a tool that is not configured", function()
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = TERMS })
      use_procs(TREE)
      local list = tmux.list({ codex = tools.get("codex") })
      expect.equality(
        vim.tbl_map(function(s)
          return s.id
        end, list),
        { "tmux:%2" }
      )
    end)

    it("walks the tree breadth-first: the shallowest tool wins over deeper ones on either side", function()
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = FG })
      use_procs({
        [58100] = { name = "zsh", kids = { 1, 2, 3 } },
        [1] = { name = "bash", kids = { 11 } },
        [11] = { name = "sh", kids = { 111 } },
        [111] = { name = "claude" },
        [2] = { name = "sh", kids = { 22 } },
        [22] = { name = "codex" },
        [3] = { name = "bash", kids = { 33 } },
        [33] = { name = "sh", kids = { 333 } },
        [333] = { name = "claude" },
      })
      local list = tmux.list(tools.all())
      expect.equality(#list, 1)
      expect.equality({ list[1].tool, list[1].pid, list[1].proc_name }, { "codex", 22, "codex" })
    end)

    it("reads each process once, so a cycle ends, and skips an unreadable process", function()
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = FG })
      local procs = {
        [58100] = { name = "zsh", kids = { 58100, 7, 8 } },
        [8] = { name = "claude", kids = { 58100 } },
      }
      local visits
      visits = use_procs(procs)
      local list = tmux.list(tools.all())
      expect.equality({ #list, list[1].pid }, { 1, 8 })
      expect.equality(visits[58100], 1)
      rec.restore()
      -- No tool anywhere: the walk still ends, having read each process once.
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = FG })
      procs[8].name = "sh"
      visits = use_procs(procs)
      expect.equality({ tmux.list(tools.all()) }, { {} })
      expect.equality({ visits[58100], visits[8] }, { 1, 1 })
    end)

    it("tests each process with the tool's is_proc as { pid, cmd = the name nvim reads }", function()
      local seen = {}
      local claude = vim.tbl_extend("force", tools.get("claude"), {
        is_proc = function(proc)
          table.insert(seen, proc)
          return proc.cmd == "claude"
        end,
      })
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = FG })
      use_procs(TREE)
      local list = tmux.list({ claude = claude })
      expect.equality(
        vim.tbl_filter(function(proc)
          return proc.pid >= 58100 and proc.pid <= 58101
        end, seen),
        { { pid = 58100, cmd = "zsh" }, { pid = 58101, cmd = "claude" } }
      )
      expect.equality({ #list, list[1].pid, list[1].proc_name }, { 1, 58101, "claude" })
    end)

    it("keeps a working directory that holds a tab whole, because it is the last field", function()
      rec = record({ ["list-panes"] = fixture("list_panes_tab_in_path"), ps = FG })
      use_procs({ [58100] = { name = "claude" } })
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      expect.equality(list[1].cwd, "/private/tmp/sku-live-tmux/a\tb")
    end)

    it("lists a pane of a linked window once and walks its tree once", function()
      rec = record({ ["list-panes"] = fixture("list_panes_linked"), ps = TERMS })
      local visits = use_procs(TREE)
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      expect.equality(
        vim.tbl_map(function(s)
          return s.id
        end, list),
        { "tmux:%1", "tmux:%2" }
      )
      expect.equality(visits[58100], 1)
    end)

    it("never lists nvim's own pane or walks its tree, but lists the same id on another server", function()
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = TERMS })
      local visits = use_procs(TREE)
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%1"
      local list = tmux.list(tools.all())
      expect.equality(
        vim.tbl_map(function(s)
          return s.id
        end, list),
        { "tmux:%2" }
      )
      expect.equality(visits[58100], nil)
      rec.restore()
      -- With tmux.socket on another server, $TMUX_PANE names a pane there: nvim is not inside, and %1 is a session.
      setup({ socket = "/tmp/other.sock" })
      rec = record({ ["list-panes"] = fixture("list_panes"), ps = TERMS })
      list = tmux.list(tools.all())
      expect.equality(
        vim.tbl_map(function(s)
          return s.id
        end, list),
        { "tmux:%1", "tmux:%2" }
      )
    end)

    it("lists nothing for an empty server", function()
      rec = record({ ["list-panes"] = fixture("list_panes_empty") })
      expect.equality({ tmux.list(tools.all()) }, { {} })
    end)

    it("lists nothing, without an error, when no server answers", function()
      rec = record({ ["list-panes"] = bad(fixture("stderr_no_server")) })
      expect.equality({ tmux.list(tools.all()) }, { {} })
      rec.restore()
      rec = record({ ["list-panes"] = bad(fixture("stderr_no_socket")) })
      expect.equality({ tmux.list(tools.all()) }, { {} })
    end)

    it("reports any other failure of list-panes as backend_error", function()
      rec = record({ ["list-panes"] = bad("error connecting to /x/t.sock (Permission denied)\n") })
      local list, err = tmux.list(tools.all())
      expect.equality(list, nil)
      expect.equality({ err.id, err.code }, { "backend_error", 1 })
      expect.equality(err.msg:find("Permission denied", 1, true) ~= nil, true)
    end)

    it("fails closed on a row with the wrong shape", function()
      for _, name in ipairs({ "list_panes_bad_fields", "list_panes_bad_id", "list_panes_bad_pid" }) do
        rec = record({ ["list-panes"] = fixture(name) })
        local list, err = tmux.list(tools.all())
        expect.equality({ list, err.id }, { nil, "backend_error" })
        rec.restore()
      end
      rec = nil
    end)

    it("fails when a matched pane has no working directory", function()
      -- The row is built here: a fixture line that ends in a tab cannot be written with the editing tools.
      rec = record({ ["list-panes"] = "%1\t58100\t0\t/dev/ttys001\t\n", ps = FG })
      use_procs({ [58100] = { name = "claude" } })
      local list, err = tmux.list(tools.all())
      expect.equality({ list, err.id }, { nil, "backend_error" })
      expect.equality(err.msg:find("%1", 1, true) ~= nil, true)
    end)

    -- A pane is kept only when a matched process leads the foreground group of the pane's terminal: ps prints its pid
    -- as the tpgid, and its tty is the pane's #{pane_tty} without /dev/. list_panes_foreground.txt gives %1, %2 and %4
    -- macOS terminals (/dev/ttysNNN) and %3 a Linux one (/dev/pts/3).
    describe("foreground", function()
      local PANES = "list_panes_foreground"

      -- Seen live: a shell without job control (set +m; fish's job-control none) runs `tool &` in the shell's own
      -- foreground group, so the tool belongs to that group but the shell leads it and reads the terminal, whatever the
      -- job's stdin (/dev/null, or the terminal with <&2). A launcher that does not exec the tool (npx, a wrapper) gives
      -- the same shape and is not supported. Only the group's leader is a tool, and no stdin is read.
      it("does not list a tool the shell leads in front of: suspended, or run with & without job control", function()
        rec = record({ ["list-panes"] = fixture(PANES), ps = ps_answers(nil, { [58101] = "58100 ttys001\n" }) })
        use_procs({ [58100] = { name = "bash", kids = { 58101 } }, [58101] = { name = "claude" } })
        local list, err = tmux.list(tools.all())
        expect.equality({ list, err }, { {} })
        expect.equality(rec.argvs(), { { "tmux", "-u", "list-panes", "-a", "-F", LIST_FORMAT }, term_call(58101) })
      end)

      it("does not list a tool that runs in the background, whatever the number of its processes", function()
        rec = record({
          ["list-panes"] = fixture(PANES),
          ps = ps_answers(nil, { [58201] = "58203 ttys002\n", [58202] = "58203 ttys002\n" }),
        })
        use_procs({
          [58200] = { name = "bash", kids = { 58201, 58202 } },
          [58201] = { name = "claude" },
          [58202] = { name = "claude" },
        })
        local list, err = tmux.list(tools.all())
        expect.equality({ list, err }, { {} })
        -- One ps per matched process, as neither is in front.
        expect.equality(rec.argvs(), {
          { "tmux", "-u", "list-panes", "-a", "-F", LIST_FORMAT },
          term_call(58201),
          term_call(58202),
        })
      end)

      it("passes over a suspended copy and lists the copy started after it, which is in front", function()
        rec = record({
          ["list-panes"] = fixture(PANES),
          ps = ps_answers(nil, { [58101] = "58102 ttys001\n", [58102] = "58102 ttys001\n" }),
        })
        use_procs({
          [58100] = { name = "bash", kids = { 58101, 58102 } },
          [58101] = { name = "claude" },
          [58102] = { name = "claude" },
        })
        local list, err = tmux.list(tools.all())
        expect.equality(err, nil)
        expect.equality(
          vim.tbl_map(function(s)
            return { s.id, s.pid }
          end, list),
          { { "tmux:%1", 58102 } }
        )
        expect.equality(#rec.calls, 3)
      end)

      it("does not list a tool in front of another terminal inside the pane (script, another :terminal)", function()
        rec = record({ ["list-panes"] = fixture(PANES), ps = ps_answers(nil, { [58101] = "58101 ttys009\n" }) })
        use_procs({ [58100] = { name = "script", kids = { 58101 } }, [58101] = { name = "claude" } })
        expect.equality({ tmux.list(tools.all()) }, { {} })
      end)

      it("does not list a process with no terminal", function()
        for _, answer in ipairs({ "0 ??\n", "-1 ?\n" }) do
          rec = record({ ["list-panes"] = fixture(PANES), ps = ps_answers(nil, { [58101] = answer }) })
          use_procs({ [58100] = { name = "bash", kids = { 58101 } }, [58101] = { name = "claude" } })
          expect.equality({ tmux.list(tools.all()) }, { {} })
          rec.restore()
        end
        rec = nil
      end)

      it("lists a tool on a Linux terminal: ps prints pts/3 for the pane's /dev/pts/3", function()
        rec = record({ ["list-panes"] = fixture(PANES), ps = ps_answers(nil, { [58300] = "  58300 pts/3\n" }) })
        use_procs({ [58300] = { name = "claude" } })
        local list, err = tmux.list(tools.all())
        expect.equality(err, nil)
        expect.equality(
          vim.tbl_map(function(s)
            return s.id
          end, list),
          { "tmux:%3" }
        )
      end)

      -- Seen live: tmux names a pane's program after argv[0] of the group leader on Linux and after the kernel's
      -- 15-byte name on macOS, while ps's short name is 15 bytes on Linux and 16 on macOS. No name is compared, so a
      -- long program name, one set by exec -a and a process title with a space are all listed.
      it("lists a tool whatever its program name: long, set by exec -a, or a process title with a space", function()
        for _, name in ipairs({ "averyverylongtoolname", "foo", "titled tool" }) do
          fake.reset({ named = { cmd = fake.INSTALLED, is_proc = "^" .. name .. "$" } }, { tmux = { enabled = false } })
          rec = record({ ["list-panes"] = fixture(PANES), ps = ps_answers(nil, { [58400] = "58400 ttys004\n" }) })
          use_procs({ [58400] = { name = name } })
          local list, err = tmux.list(tools.all())
          expect.equality(err, nil)
          expect.equality(
            vim.tbl_map(function(s)
              return { s.id, s.tool, s.proc_name }
            end, list),
            { { "tmux:%4", "named", name } }
          )
          expect.equality(rec.argvs(), { { "tmux", "-u", "list-panes", "-a", "-F", LIST_FORMAT }, term_call(58400) })
          rec.restore()
        end
        rec = nil
      end)

      it("drops a pane whose pid vanished before the check, and fails on any other ps failure", function()
        rec = record({ ["list-panes"] = fixture("list_panes"), ps = ps_answers(nil, GONE) })
        use_procs(TREE)
        expect.equality({ tmux.list(tools.all()) }, { {} })
        rec.restore()
        rec = record({
          ["list-panes"] = fixture("list_panes"),
          ps = ps_answers(nil, { code = 3, stdout = "claude\n", stderr = "ps: boom\nsecond\n" }),
        })
        local list, err = tmux.list(tools.all())
        expect.equality({ list, err.id, err.code }, { nil, "backend_error", 3 })
        expect.equality(err.msg:find("58101", 1, true) ~= nil, true)
        expect.equality(err.msg:find("ps: boom", 1, true) ~= nil, true)
      end)
    end)
  end)

  -- A tool installed as a node or python script runs as its interpreter: for those processes, and only those, one
  -- `ps -ww -o args= -p <pid>` call reads the command line, and the script's name is what a tool is matched against.
  describe("interpreters", function()
    local PANES = "list_panes"
    local PS = { "ps", "-ww", "-o", "args=", "-p", "58100" }
    local windows

    before_each(function()
      -- ps is stubbed, so these rows run on every platform; a row sets exec.WINDOWS to take Windows's path.
      windows, exec.WINDOWS = exec.WINDOWS, false
      fake.reset({
        claude = { cmd = fake.INSTALLED },
        gemini = { cmd = fake.INSTALLED },
        aider = { cmd = fake.INSTALLED },
        qwen = { cmd = fake.INSTALLED },
      }, { tmux = { enabled = false } })
    end)
    after_each(function()
      exec.WINDOWS = windows
    end)

    ---The `args=` answer per pid, or one answer for every pid (see ps_answers). The foreground check always passes:
    ---these cases are about reading the script, and %1's tool leads the foreground group of ttys001.
    ---@param lines string|table<integer, string|table>
    ---@return fun(n: integer, argv: string[]): table|string
    local function ps_route(lines)
      return ps_answers(lines, leads("ttys001"))
    end

    ---The pane %1 (pid 58100) runs `proc`, whose command line is `line`. Returns the tool found, if any.
    ---@param proc string
    ---@param line string
    ---@return table[] sessions
    local function discover(proc, line)
      rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route({ [58100] = line .. "\n" }) })
      use_procs({ [58100] = { name = proc } })
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      rec.restore()
      local ps_calls = vim.tbl_filter(function(argv)
        return argv[1] == "ps" and argv[4] == "args="
      end, rec.argvs())
      expect.equality(ps_calls, { PS })
      rec = nil
      return list
    end

    -- Windows has no ps, so a script is never read there; proc_spec pins that once.
    it("reads no script on Windows and still finds a tool below the interpreter", function()
      exec.WINDOWS = true
      rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route("node /x/bin/gemini\n") })
      use_procs({ [58100] = { name = "node", kids = { 1 } }, [1] = { name = "claude" } })
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      expect.equality({ #list, list[1].tool, list[1].pid }, { 1, "claude", 1 })
      expect.equality(
        vim.tbl_filter(function(argv)
          return argv[4] == "args="
        end, rec.argvs()),
        {}
      )
    end)

    it("finds a node tool by its script name, with one ps call, and records the interpreter's process", function()
      local list = discover("node", "/opt/homebrew/bin/node /x/bin/gemini --flag value")
      expect.equality(list, {
        {
          id = "tmux:%1",
          backend = "tmux",
          tool = "gemini",
          cwd = WORK,
          pid = 58100,
          proc_name = "node",
          pane = "%1",
        },
      })
    end)

    it("runs ps through the exec seam with the pid and no tmux socket flag, even when tmux.socket is set", function()
      fake.reset({ gemini = { cmd = fake.INSTALLED } }, { tmux = { enabled = false, socket = "/tmp/sku.sock" } })
      rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route("node /x/bin/gemini\n") })
      use_procs({ [58100] = { name = "node" } })
      tmux.list(tools.all())
      expect.equality(rec.argvs()[2], PS)
    end)

    it("lists a node-hosted tool in the foreground: one ps for its script, one for its terminal", function()
      rec = record({
        ["list-panes"] = fixture("list_panes_foreground"),
        ps = ps_answers("node /x/bin/gemini\n", { [58300] = "58300 pts/3\n" }),
      })
      use_procs({ [58300] = { name = "node" } })
      local list, err = tmux.list(tools.all())
      expect.equality(err, nil)
      expect.equality(
        vim.tbl_map(function(s)
          return { s.id, s.tool, s.pid, s.proc_name }
        end, list),
        { { "tmux:%3", "gemini", 58300, "node" } }
      )
      expect.equality(rec.argvs()[3], term_call(58300))
    end)

    it("keeps a session whose liveness is the interpreter's process name, as registry.is_running reads it", function()
      registry.register(tmux)
      local list = discover("node", "node /x/bin/gemini")
      expect.equality(registry.is_running(list[1]), true)
      use_procs({ [58100] = { name = "zsh" } })
      expect.equality(registry.is_running(list[1]), false)
    end)

    it(
      "keeps walking below an interpreter that is not a tool, one ps call per interpreter, none after a match",
      function()
        rec = record({
          ["list-panes"] = fixture(PANES),
          ps = ps_route({
            [58100] = "node /x/bin/other\n",
            [1] = "python3 -m other\n",
            [2] = "node /x/bin/gemini\n",
            [3] = "node /x/bin/aider\n",
          }),
        })
        use_procs({
          [58100] = { name = "node", kids = { 1, 2 } },
          [1] = { name = "python3", kids = { 11 } },
          [11] = { name = "claude" },
          [2] = { name = "node", kids = { 3 } },
          [3] = { name = "node" },
        })
        local list = tmux.list(tools.all())
        -- 2 is the shallowest match (gemini); the claude below 1 and the aider below 2 are deeper.
        expect.equality({ #list, list[1].tool, list[1].pid, list[1].proc_name }, { 1, "gemini", 2, "node" })
        local pids = {}
        for _, argv in ipairs(rec.argvs()) do
          if argv[1] == "ps" and argv[4] == "args=" then
            table.insert(pids, argv[#argv])
          end
        end
        expect.equality(pids, { "58100", "1", "2" })
      end
    )

    it("keeps walking below an interpreter that runs code and no script", function()
      rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route({ [58100] = "node -e " .. SECRET .. "\n" }) })
      use_procs({ [58100] = { name = "node", kids = { 1 } }, [1] = { name = "claude" } })
      local list = tmux.list(tools.all())
      expect.equality({ #list, list[1].tool, list[1].pid }, { 1, "claude", 1 })
    end)

    describe("a process that ended before ps ran", function()
      -- The process is skipped, not an error.
      it("is skipped, and a tool later in the tree is still found", function()
        rec = record({
          ["list-panes"] = fixture(PANES),
          ps = ps_route({
            [1] = GONE,
            [2] = "node /x/bin/other --token " .. SECRET .. "\n",
            [3] = "node /x/bin/gemini --api-key " .. SECRET .. "\n",
          }),
        })
        use_procs({
          [58100] = { name = "zsh", kids = { 1, 2, 3 } },
          [1] = { name = "node", kids = { 11 } },
          [11] = { name = "claude" },
          [2] = { name = "node" },
          [3] = { name = "node" },
        })
        local list, err = tmux.list(tools.all())
        expect.equality(err, nil)
        -- 3 is the shallowest tool: 1 is gone (its child, read from nvim, is deeper), 2 runs another script.
        expect.equality({ #list, list[1].tool, list[1].pid, list[1].proc_name }, { 1, "gemini", 3, "node" })
        expect.equality(vim.inspect({ list, rec.calls }):find(SECRET, 1, true), nil)
      end)

      it("keeps walking below the gone process when nvim can still read its children", function()
        rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route({ [58100] = GONE }) })
        use_procs({ [58100] = { name = "node", kids = { 1 } }, [1] = { name = "claude" } })
        local list, err = tmux.list(tools.all())
        expect.equality(err, nil)
        expect.equality({ #list, list[1].tool, list[1].pid }, { 1, "claude", 1 })
      end)

      it("does not stop start, which asks again and records the tool once its script shows", function()
        vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
        local sleeps = fake_clock()
        rec = record({
          ["split-window"] = fixture("split_window"),
          ps = function(n)
            return n == 1 and GONE or "node /x/bin/gemini\n"
          end,
        })
        use_procs({ [58500] = { name = "node" } })
        local session, err = tmux.start(tools.get("gemini"), { cwd = "/w", env = {} })
        expect.equality(err, nil)
        expect.equality({ session.pid, session.proc_name, #rec.calls, sleeps }, { 58500, "node", 3, steps(1) })
      end)
    end)

    it("start records the tool's script process in the new pane when it is already up", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      rec = record({ ["split-window"] = fixture("split_window"), ps = ps_route({ [58500] = "node /x/bin/gemini\n" }) })
      use_procs({ [58500] = { name = "node" } })
      local session, err = tmux.start(tools.get("gemini"), { cwd = "/w", env = {} })
      expect.equality(err, nil)
      expect.equality(
        { session.id, session.tool, session.pid, session.proc_name },
        { "tmux:%5", "gemini", 58500, "node" }
      )
    end)

    it("start fails at its bound, naming the pane left open, while the root's script is not the tool", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = fixture("split_window"), ps = ps_route({ [58500] = "node /x/bin/other\n" }) })
      use_procs({ [58500] = { name = "node" } })
      local session, err = tmux.start(tools.get("gemini"), { cwd = "/w", env = {} })
      expect.equality({ session, err and err.id, err and err.msg }, {
        nil,
        "backend_error",
        ("pane %%5 did not run gemini within %d ms (last seen: node); pane %%5 was left open"):format(
          exec.DEFAULT_TIMEOUT_MS
        ),
      })
      expect.equality(sleeps, steps(nil, exec.DEFAULT_TIMEOUT_MS))
    end)

    describe("a failing ps", function()
      ---@param route table|string|fun(n: integer): table|string
      ---@return sidekick_ultra.Error
      local function failing(route)
        rec = record({ ["list-panes"] = fixture(PANES), ps = route })
        use_procs({ [58100] = { name = "node" } })
        local list, err = tmux.list(tools.all())
        rec.restore()
        expect.equality(list, nil)
        return err
      end

      it("is a backend_error with the exit code and the cause", function()
        local err = failing({
          code = 3,
          stdout = "node /x/bin/gemini --api-key " .. SECRET .. "\n",
          stderr = "ps: boom\nsecond\n",
        })
        expect.equality({ err.id, err.code }, { "backend_error", 3 })
        expect.equality(err.msg:find("ps: boom", 1, true) ~= nil, true)
      end)

      it("keeps stdout out of the error and out of its toast", function()
        local cap = notify.capture()
        MiniTest.finally(cap.restore)
        local err = failing({ code = 1, stdout = "node /x/bin/gemini --api-key " .. SECRET .. "\n", stderr = "gone\n" })
        errors.notify(err)
        expect.equality(#cap.calls, 1)
        expect.equality(vim.inspect({ err, cap.calls }):find(SECRET, 1, true), nil)
      end)

      it("stops start at once and names the pane left open", function()
        vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
        local sleeps = fake_clock()
        rec = record({
          ["split-window"] = fixture("split_window"),
          ps = { code = 2, stdout = "node " .. SECRET .. "\n", stderr = "boom\n" },
        })
        use_procs({ [58500] = { name = "node" } })
        local session, err = tmux.start(tools.get("gemini"), { cwd = "/w", env = {} })
        expect.equality(session, nil)
        expect.equality(err.id, "backend_error")
        expect.equality(err.msg:find("; pane %5 was left open", 1, true) ~= nil, true)
        expect.equality(vim.inspect(err):find(SECRET, 1, true), nil)
        expect.equality({ #rec.calls, sleeps }, { 2, {} })
      end)
    end)

    -- Supervisor condition: the command line beyond the script word may carry a secret. Every command line below
    -- holds SECRET; nothing the backend returns, raises or notifies may hold it.
    describe("command line arguments", function()
      -- Each row runs under the interpreter named by its first word.
      local LINES = helper.SECRET_LINES

      it("reach no session and no recorded call of list", function()
        for _, case in ipairs(LINES) do
          rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route(case[1] .. "\n") })
          use_procs({ [58100] = { name = case[1]:match("^%S+") } })
          local list, err = tmux.list(tools.all())
          expect.equality(err, nil)
          expect.equality(list[1] and list[1].tool, case[2])
          expect.equality(vim.inspect({ list, rec.calls }):find(SECRET, 1, true), nil)
          rec.restore()
          rec = nil
        end
      end)

      it("reach no session and no error of start, which starts only the tool", function()
        vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
        fake_clock()
        for _, case in ipairs(LINES) do
          rec = record({ ["split-window"] = fixture("split_window"), ps = case[1] .. "\n" })
          use_procs({ [58500] = { name = case[1]:match("^%S+") } })
          local session, err = tmux.start(tools.get("gemini"), { cwd = "/w", env = {} })
          expect.equality(
            { case[1], session ~= nil, err == nil },
            { case[1], case[2] == "gemini", case[2] == "gemini" }
          )
          expect.equality(vim.inspect({ session, err, rec.calls }):find(SECRET, 1, true), nil)
          rec.restore()
          rec = nil
        end
      end)

      it("reach no session of registry.discover, and no notify", function()
        local cap = notify.capture()
        MiniTest.finally(cap.restore)
        registry.register(tmux)
        for _, case in ipairs(LINES) do
          rec = record({ ["list-panes"] = fixture(PANES), ps = ps_route(case[1] .. "\n") })
          use_procs({ [58100] = { name = case[1]:match("^%S+") } })
          local list = registry.discover()
          expect.equality(vim.inspect({ list, cap.calls }):find(SECRET, 1, true), nil)
          rec.restore()
          rec = nil
        end
        expect.equality(cap.calls, {})
      end)
    end)
  end)

  describe("start", function()
    -- The new pane's root process is pid 58500 (tests/fixtures/tmux/split_window.txt). Unless a case says otherwise it
    -- already runs the tool, claude.
    local SPLIT = fixture("split_window")

    before_each(function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      use_procs({ [58500] = { name = "claude" } })
    end)

    it("splits right of nvim's pane without focus, with cwd, sorted env, and the command as argv", function()
      rec = record({ ["split-window"] = SPLIT })
      local tool = vim.tbl_extend("force", tools.get("claude"), { cmd = { "claude", "--flag", "a b" } })
      local session, err = tmux.start(tool, { cwd = "/work/dir", env = { B = "2", A = "1" } })
      expect.equality(err, nil)
      expect.equality(rec.argvs(), {
        {
          "tmux",
          "-u",
          "split-window",
          "-h",
          "-d",
          "-t",
          "%0",
          "-c",
          "/work/dir",
          "-e",
          "A=1",
          "-e",
          "B=2",
          "-P",
          "-F",
          "#{pane_id}\t#{pane_pid}",
          "--",
          "claude",
          "--flag",
          "a b",
        },
      })
      expect.equality(session.id, "tmux:%5")
    end)

    it("passes a one-element command shell-escaped after exec, because tmux runs it through the shell's -c", function()
      rec = record({ ["split-window"] = SPLIT })
      tmux.start(vim.tbl_extend("force", tools.get("claude"), { cmd = { "/opt/my tools/cl'aude" } }), {
        cwd = "/w",
        env = {},
      })
      local argv = rec.argvs()[1]
      expect.equality(vim.list_slice(argv, #argv - 1), { "--", "exec '/opt/my tools/cl'\\''aude'" })
      rec.restore()
      rec = record({ ["split-window"] = SPLIT })
      tmux.start(vim.tbl_extend("force", tools.get("claude"), { cmd = { "claude" } }), { cwd = "/w", env = {} })
      argv = rec.argvs()[1]
      expect.equality(vim.list_slice(argv, #argv - 1), { "--", "exec 'claude'" })
      expect.equality(vim.tbl_contains(argv, "-e"), false)
    end)

    it("uses -S when tmux.socket is set", function()
      setup({ socket = "/tmp/sku.sock" })
      rec = record({ ["split-window"] = SPLIT })
      tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality(vim.list_slice(rec.argvs()[1], 1, 5), { "tmux", "-u", "-S", "/tmp/sku.sock", "split-window" })
    end)

    it("returns a session that counts as running at once, and does not focus", function()
      rec = record({ ["split-window"] = SPLIT })
      local session = tmux.start(tools.get("claude"), { cwd = "/work/dir", env = {} })
      expect.equality(session, {
        id = "tmux:%5",
        backend = "tmux",
        tool = "claude",
        cwd = "/work/dir",
        pid = 58500,
        proc_name = "claude",
        pane = "%5",
      })
      -- registry.is_running reads the process through nvim: the record matches what nvim reports now, not later.
      registry.register(tmux)
      expect.equality(registry.is_running(session), true)
      use_procs({ [58500] = { name = "other" } })
      expect.equality(registry.is_running(session), false)
      expect.equality(#rec.calls, 1)
    end)

    it("records the tool's own process when the tree already runs it, without a sleep", function()
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = SPLIT })
      use_procs({ [58500] = { name = "zsh", kids = { 58501 } }, [58501] = { name = "claude" } })
      local session = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session.pid, session.proc_name, sleeps }, { 58501, "claude", {} })
    end)

    -- tmux prints the new pane once it has forked the root, which then runs its exec chain: the default shell's -c, a
    -- #! script's interpreter, then the tool (seen live on Linux: dash, sh, then the tool, in the same pid). Here the
    -- root moves one stage on at each read of its name, as a root mid-chain does between reads.
    it("waits until the root has exec'd the tool and records the tool, which runs at once", function()
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = SPLIT })
      use_procs({ [58500] = { name = { "dash", "sh", "claude" } } })
      local session = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      registry.register(tmux)
      expect.equality({ session.pid, session.proc_name, registry.is_running(session) }, { 58500, "claude", true })
      -- Each poll reads the root's name twice (the walk, then the liveness read): dash and sh, one sleep, then claude.
      expect.equality(sleeps, steps(1))
    end)

    -- An exec chain ends within a few ms (seen live on Linux: under 4 ms). Start reads again 1 ms after its first
    -- read, then 2, 4, ... ms apart, so a tool that runs 3 ms after the split is recorded after 3 ms, not one full
    -- 50 ms step later.
    it("records a tool that runs a few ms after the split within those few ms", function()
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = SPLIT })
      use_procs({
        [58500] = {
          name = function()
            return vim.uv.hrtime() / 1e6 < 3 and "sh" or "claude"
          end,
        },
      })
      local session = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session.pid, session.proc_name, sleeps }, { 58500, "claude", steps(2) })
    end)

    it("fails at its bound, naming the pane left open, while only another tool runs", function()
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = SPLIT })
      -- A codex below the shell is not this claude session: only the started tool counts.
      use_procs({ [58500] = { name = "zsh", kids = { 58501 } }, [58501] = { name = "codex" } })
      local session, err = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session, err and err.msg }, {
        nil,
        ("pane %%5 did not run claude within %d ms (last seen: zsh); pane %%5 was left open"):format(
          exec.DEFAULT_TIMEOUT_MS
        ),
      })
      expect.equality(sleeps, steps(nil, exec.DEFAULT_TIMEOUT_MS))
    end)

    it("returns the tmux error and creates nothing else when split-window fails", function()
      rec = record({ ["split-window"] = bad("no space for new pane\n") })
      local session, err = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session, err.id }, { nil, "backend_error" })
      expect.equality(#rec.calls, 1)
    end)

    it("takes the id and pid from the printed line, with or without its final newline", function()
      rec = record({ ["split-window"] = "%5\t58500" })
      local session = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session.id, session.pid }, { "tmux:%5", 58500 })
    end)

    it("fails when tmux prints no pane id, or more than one line", function()
      for _, out in ipairs({ "\n", "%5\n", "%5\t58500 extra\n", "%5\t58500\n%6\t58600\n", "5\t58500\n", "x%5\t58500\n" }) do
        rec = record({ ["split-window"] = out })
        local session, err = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
        expect.equality({ session, err.id }, { nil, "backend_error" })
        rec.restore()
      end
      rec = nil
    end)

    it("says the wait was interrupted, naming the pane left open, when the user interrupts it", function()
      fake_clock(2)
      rec = record({ ["split-window"] = SPLIT })
      use_procs({ [58500] = { name = "sh" } })
      local session, err = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality(
        { session, err and err.msg },
        { nil, "the wait for pane %5 to run claude was interrupted; pane %5 was left open" }
      )
    end)

    it("fails at once, naming the pane left open, when its process is not visible to this nvim", function()
      local sleeps = fake_clock()
      rec = record({ ["split-window"] = SPLIT })
      use_procs({})
      local session, err = tmux.start(tools.get("claude"), { cwd = "/w", env = {} })
      expect.equality({ session, err.id }, { nil, "backend_error" })
      expect.equality(err.msg, "pane %5 is not visible to this nvim; pane %5 was left open")
      expect.equality(sleeps, {})
    end)
  end)

  describe("send", function()
    -- The tool (pid 7) leads the foreground group of pane %2's terminal, /dev/ttys002.
    local SESSION = { pane = "%2", pid = 7 }
    local FOREGROUND = "#{pane_tty}"

    ---The routes of a send whose tool is in the foreground; `modes` answers `#{pane_in_mode}`.
    ---@param modes string|table
    ---@param more? table
    ---@return table
    local function routes_of(modes, more)
      return vim.tbl_extend(
        "error",
        { ["display-message"] = pane_answers("/dev/ttys002\n", modes), ps = ps_answers(nil, "7 ttys002\n") },
        more or {}
      )
    end

    ---The tmux subcommands of the recorded calls (`ps` for the ps call).
    ---@return string[]
    local function keys()
      return rec.keys
    end

    it(
      "checks the foreground, then the pane's mode, loads the text from stdin into a named buffer, pastes it raw and "
        .. "deletes the buffer",
      function()
        rec = record(routes_of("0\n", { ["load-buffer"] = "", ["paste-buffer"] = "" }))
        local text = "line one\nline two\n  indented"
        expect.equality(tmux.send(SESSION, text) ~= nil, true)
        local argvs = rec.argvs()
        local buffer = argvs[4][5]
        expect.equality(buffer:match("^sku%-%d+%-%d+$") ~= nil, true)
        expect.equality(argvs[1], { "tmux", "-u", "display-message", "-p", "-t", "%2", FOREGROUND })
        expect.equality(argvs[2], term_call(7))
        expect.equality(argvs[3], { "tmux", "-u", "display-message", "-p", "-t", "%2", "#{pane_in_mode}" })
        expect.equality(argvs[4], { "tmux", "-u", "load-buffer", "-b", buffer, "-" })
        expect.equality(argvs[5], { "tmux", "-u", "paste-buffer", "-b", buffer, "-d", "-r", "-S", "-t", "%2" })
        expect.equality(rec.calls[4].opts.stdin, text)
        -- Nothing else: no copy-mode call for a pane in no mode, and no key, so no Enter.
        expect.equality(#rec.calls, 5)
      end
    )

    it("leaves copy mode (or any mode) before it loads and pastes", function()
      for _, count in ipairs({ "1\n", "2\n" }) do
        rec = record(routes_of(count, { ["copy-mode"] = "", ["load-buffer"] = "", ["paste-buffer"] = "" }))
        expect.equality(tmux.send(SESSION, "x") ~= nil, true)
        expect.equality(
          keys(),
          { "display-message", "ps", "display-message", "copy-mode", "load-buffer", "paste-buffer" }
        )
        expect.equality(rec.argvs()[4], { "tmux", "-u", "copy-mode", "-q", "-t", "%2" })
        rec.restore()
      end
      rec = nil
    end)

    it("sends nothing when the mode cannot be read or left", function()
      for _, routes in ipairs({
        routes_of(bad(fixture("stderr_missing_pane"))),
        routes_of("1\n", { ["copy-mode"] = bad("pane is busy\n") }),
      }) do
        rec = record(routes)
        local res, err = tmux.send(SESSION, "x")
        expect.equality({ res, err.id }, { nil, "backend_error" })
        expect.equality(vim.tbl_contains(keys(), "load-buffer"), false)
        rec.restore()
      end
      rec = nil
    end)

    it("reports a pane tmux no longer knows (exit 0, empty output) as not found, and sends nothing", function()
      -- tmux 3.8 answers display-message -p -t <missing pane> with exit 0 and no output, not an error.
      rec = record({ ["display-message"] = fixture("display_pane_gone") })
      local res, err = tmux.send({ pane = "%999", pid = 7 }, "x")
      expect.equality({ res, err.id, err.msg }, { nil, "backend_error", "tmux pane %999 not found" })
      expect.equality(#rec.calls, 1)
    end)

    it("names an unreadable mode count in the error, and loads nothing", function()
      rec = record(routes_of("yes\n"))
      local res, err = tmux.send(SESSION, "x")
      expect.equality({ res, err.msg }, { nil, "tmux printed an unexpected mode count for pane %2: yes" })
      expect.equality(keys(), { "display-message", "ps", "display-message" })
    end)

    it("uses a different buffer for each send", function()
      rec = record(routes_of("0\n", { ["load-buffer"] = "", ["paste-buffer"] = "" }))
      tmux.send(SESSION, "a")
      tmux.send(SESSION, "b")
      expect.no_equality(rec.argvs()[4][5], rec.argvs()[9][5])
    end)

    it("stops when the buffer cannot be loaded, without pasting", function()
      rec = record(routes_of("0\n", { ["load-buffer"] = bad("no server running\n") }))
      local res, err = tmux.send(SESSION, "x")
      expect.equality({ res, err.id }, { nil, "backend_error" })
      expect.equality(keys(), { "display-message", "ps", "display-message", "load-buffer" })
    end)

    it("deletes the buffer and reports the pane error when the paste fails", function()
      rec = record(routes_of("0\n", {
        ["load-buffer"] = "",
        ["paste-buffer"] = bad(fixture("stderr_missing_pane")),
        ["delete-buffer"] = "",
      }))
      local res, err = tmux.send({ pane = "%99", pid = 7 }, "x")
      expect.equality({ res, err.id }, { nil, "backend_error" })
      local buffer = rec.argvs()[4][5]
      expect.equality(rec.argvs()[6], { "tmux", "-u", "delete-buffer", "-b", buffer })
    end)

    describe("when the tool is not the pane's foreground program", function()
      ---Nothing was sent: the only calls are the foreground check's own display-message and ps.
      local function expect_nothing_sent()
        expect.equality(keys(), { "display-message", "ps" })
      end

      it("refuses a tool that was suspended or sent to the background, or runs on another terminal", function()
        for _, answer in ipairs({ "6 ttys003\n", "7 ttys009\n" }) do
          rec = record({ ["display-message"] = pane_answers("/dev/ttys003\n", "0\n"), ps = ps_answers(nil, answer) })
          local res, err = tmux.send({ pane = "%3", pid = 7 }, "rm -rf build/\n")
          expect.equality({ res, err.id, err.msg }, {
            nil,
            "backend_error",
            "tmux pane %3: the tool (pid 7) is not the foreground program of /dev/ttys003",
          })
          expect_nothing_sent()
          rec.restore()
        end
        rec = nil
      end)

      it("refuses a tool whose process is gone", function()
        rec = record({ ["display-message"] = pane_answers("/dev/ttys003\n", "0\n"), ps = ps_answers(nil, GONE) })
        local res, err = tmux.send({ pane = "%3", pid = 7 }, "x")
        expect.equality({ res, err.id }, { nil, "backend_error" })
        expect.equality(err.msg:find("%3", 1, true) ~= nil, true)
        expect_nothing_sent()
      end)

      it("returns the error of a failing ps, and sends nothing", function()
        rec = record({
          ["display-message"] = pane_answers("/dev/ttys003\n", "0\n"),
          ps = ps_answers(nil, { code = 3, stdout = "claude\n", stderr = "ps: boom\n" }),
        })
        local res, err = tmux.send({ pane = "%3", pid = 7 }, "x")
        expect.equality({ res, err.id, err.code }, { nil, "backend_error", 3 })
        expect.equality(err.msg:find("7", 1, true) ~= nil, true)
        expect_nothing_sent()
      end)
    end)
  end)

  describe("submit", function()
    it("checks the pane's mode, then sends Enter to the pane", function()
      rec = record({ ["display-message"] = "0\n", ["send-keys"] = "" })
      expect.equality(tmux.submit({ pane = "%2" }) ~= nil, true)
      expect.equality(rec.argvs(), {
        { "tmux", "-u", "display-message", "-p", "-t", "%2", "#{pane_in_mode}" },
        { "tmux", "-u", "send-keys", "-t", "%2", "Enter" },
      })
    end)

    it("leaves copy mode before Enter, because in a mode Enter would go to the mode", function()
      rec = record({ ["display-message"] = "1\n", ["copy-mode"] = "", ["send-keys"] = "" })
      expect.equality(tmux.submit({ pane = "%2" }) ~= nil, true)
      expect.equality(rec.argvs(), {
        { "tmux", "-u", "display-message", "-p", "-t", "%2", "#{pane_in_mode}" },
        { "tmux", "-u", "copy-mode", "-q", "-t", "%2" },
        { "tmux", "-u", "send-keys", "-t", "%2", "Enter" },
      })
    end)

    it("reports a pane tmux no longer knows (exit 0, empty output) as not found, and presses no Enter", function()
      rec = record({ ["display-message"] = fixture("display_pane_gone") })
      local res, err = tmux.submit({ pane = "%999" })
      expect.equality({ res, err.id, err.msg }, { nil, "backend_error", "tmux pane %999 not found" })
      expect.equality(#rec.calls, 1)
    end)

    it("presses no Enter when the mode cannot be read or left", function()
      for _, routes in ipairs({
        { ["display-message"] = bad(fixture("stderr_missing_pane")) },
        { ["display-message"] = "?\n" },
        { ["display-message"] = "1\n", ["copy-mode"] = bad("pane is busy\n") },
      }) do
        rec = record(routes)
        local res, err = tmux.submit({ pane = "%2" })
        expect.equality({ res, err.id }, { nil, "backend_error" })
        expect.equality(
          vim.tbl_contains(
            vim.tbl_map(function(argv)
              return argv[3]
            end, rec.argvs()),
            "send-keys"
          ),
          false
        )
        rec.restore()
      end
      rec = nil
    end)
  end)

  describe("focus", function()
    local SELECT = { "tmux", "-u", "select-window", "-t", "%2", ";", "select-pane", "-t", "%2" }

    -- The panes of nvim's own session, %0 in $0, in the shape `list-panes -s` printed live.
    local OWN_CALL = { "tmux", "-u", "list-panes", "-s", "-t", "%0", "-F", "#{session_id}\t#{pane_id}" }

    it("outside tmux, selects the window and the pane in one invocation, with ; as its own argument", function()
      vim.env.TMUX, vim.env.TMUX_PANE = nil, nil
      rec = record({ ["select-window"] = "" })
      expect.equality(tmux.focus({ pane = "%2" }) ~= nil, true)
      expect.equality(rec.argvs(), { SELECT })
    end)

    -- Seen live: a window linked into nvim's session and into a more recently active one is selected by a bare pane id
    -- in the other session, and list-panes -a may name either first; the client must stay on nvim's session.
    it("selects a pane that nvim's own session holds there, linked windows included, and leaves the client", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      rec = record({ ["list-panes"] = "$0\t%0\n$0\t%2\n", ["select-window"] = "" })
      expect.equality(tmux.focus({ pane = "%2" }) ~= nil, true)
      expect.equality(rec.argvs(), {
        OWN_CALL,
        { "tmux", "-u", "select-window", "-t", "$0:.%2", ";", "select-pane", "-t", "%2" },
      })
    end)

    it("switches the client to a pane that nvim's own session does not hold", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      rec = record({ ["list-panes"] = "$0\t%0\n$0\t%1\n", ["select-window"] = "" })
      expect.equality(tmux.focus({ pane = "%2" }) ~= nil, true)
      expect.equality(rec.argvs(), {
        OWN_CALL,
        vim.list_extend(vim.deepcopy(SELECT), { ";", "switch-client", "-t", "%2" }),
      })
    end)

    it("returns the error of the session lookup and selects nothing", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      rec = record({ ["list-panes"] = bad("can't find pane: %0\n") })
      local res, err = tmux.focus({ pane = "%2" })
      expect.equality({ res, err.id }, { nil, "backend_error" })
      expect.equality(#rec.calls, 1)
    end)

    it("fails closed on a session lookup of the wrong shape and selects nothing", function()
      vim.env.TMUX, vim.env.TMUX_PANE = "/tmp/t.sock,100,0", "%0"
      for _, out in ipairs({ "", "$0 %0\n", "main\t%0\n", "$0\t%0\n$1\t%2\n", "$0\t%0\t%2\n" }) do
        rec = record({ ["list-panes"] = out })
        local res, err = tmux.focus({ pane = "%2" })
        expect.equality({ res, err.id, #rec.calls }, { nil, "backend_error", 1 })
        rec.restore()
      end
      rec = nil
    end)

    it("returns the error of a missing pane", function()
      vim.env.TMUX, vim.env.TMUX_PANE = nil, nil
      rec = record({ ["select-window"] = bad(fixture("stderr_missing_pane")) })
      local res, err = tmux.focus({ pane = "%99" })
      expect.equality({ res, err.id }, { nil, "backend_error" })
    end)
  end)
end)
