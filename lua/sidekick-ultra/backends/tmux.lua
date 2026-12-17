---The tmux backend: sessions are tmux panes. Every command is `tmux -u [-S <socket>] <subcommand>`. The shapes were
---probed against tmux 3.8; what the live run must still settle is listed in tests/fixtures/tmux/UNVERIFIED.txt.
---
---tmux reports a pane's root process (`pane_pid`), not an agent, so a tool is found by walking that process's tree in
---nvim (`nvim_get_proc_children`, and `proc.name` for each name). On Unix Neovim answers the children from its own
---fallback, which runs `pgrep` itself (`vim._os_proc_children`). On top of that, a process whose name is a node or
---python interpreter costs one plugin `ps` call, to read the script it runs (see proc); no other argv and no environment
---is read.
---
---A pane is kept only when a matched process is its foreground program: it leads the foreground process group of its
---terminal, and that terminal is the pane's (`#{pane_tty}`); one `ps` call per matched process reads the terminal's
---foreground group and the terminal, and a match that is not in front is passed over. A tool that is suspended or in the
---background, or runs inside another program's terminal, is not listed. `send` makes the same check again before it
---pastes, since an attached session outlives the tool's time in the foreground. No name is compared (see `in_front`).
local errors = require("sidekick-ultra.errors")
local exec = require("sidekick-ultra.exec")
local proc = require("sidekick-ultra.proc")

---@class sidekick_ultra.TmuxSession: sidekick_ultra.Session
---@field pane string

---@class sidekick_ultra.TmuxBackend: sidekick_ultra.Backend
local M = { name = "tmux" }

---Fields of the `list-panes` rows, tab separated (the separator is a real tab: tmux passes it through to a UTF-8
---client, see `argv_of`). The working directory comes last, so a path that holds a tab stays whole; it is the pane's
---current path, or the path the pane was started in when tmux cannot read the current one.
local LIST_FORMAT = table.concat({
  "#{pane_id}",
  "#{pane_pid}",
  "#{pane_dead}",
  "#{pane_tty}",
  "#{?pane_current_path,#{pane_current_path},#{pane_start_path}}",
}, "\t")
local START_FORMAT = "#{pane_id}\t#{pane_pid}"
---The rows of `list-panes -s -t $TMUX_PANE`: every pane of nvim's own session, linked windows included (seen live).
local OWN_FORMAT = "#{session_id}\t#{pane_id}"

---Stderr first lines tmux prints when no server answers: ECONNREFUSED and a missing socket.
local NO_SERVER = { "^no server running", "^error connecting to .* %(No such file or directory%)$" }

---@param err sidekick_ultra.Error
---@return boolean
local function no_server(err)
  for _, pattern in ipairs(NO_SERVER) do
    if (err.stderr or ""):find(pattern) then
      return true
    end
  end
  return false
end

local buffer_count = 0

---@type string?
local socket

---@param opts { socket?: string }
function M.setup(opts)
  socket = opts.socket
end

---@return boolean ok
---@return string? path
---@return string? source
function M.available()
  return exec.on_path("tmux")
end

---@param a string
---@param b string
---@return boolean
local function same_path(a, b)
  a, b = vim.fs.normalize(a), vim.fs.normalize(b)
  if a == b then
    return true
  end
  local real_a, real_b = vim.uv.fs_realpath(a), vim.uv.fs_realpath(b)
  return real_a ~= nil and real_a == real_b
end

---nvim's own pane is `$TMUX_PANE`, in the server `$TMUX` names (its first comma-separated field is the socket path).
---With `tmux.socket` set, every call goes to that socket, so nvim counts as inside only when its own server is that
---socket; otherwise `$TMUX_PANE` would name a pane of another server.
function M.inside()
  local env = vim.env.TMUX or ""
  if env == "" or (vim.env.TMUX_PANE or "") == "" then
    return false
  end
  return socket == nil or same_path(env:match("^[^,]*"), socket)
end

---`-u` marks the client as UTF-8. Without it, a client whose LC_ALL, LC_CTYPE or LANG (the first one set) names no
---UTF-8 locale gets what a command prints with every byte outside printable ASCII, a tab too, turned into `_` (seen
---live with LANG=C or unset, on Linux and macOS), so `list-panes` rows could not be split.
---@param args string[]
---@return string[] argv `tmux -u [-S socket] ...`
local function argv_of(args)
  local argv = { "tmux", "-u" }
  if socket then
    vim.list_extend(argv, { "-S", socket })
  end
  return vim.list_extend(argv, args)
end

---@param args string[]
---@param opts? sidekick_ultra.ExecOpts
---@return sidekick_ultra.ExecResult? result
---@return sidekick_ultra.Error? err
local function run(args, opts)
  return exec.check(argv_of(args), opts)
end

---Whether process `pid` is the foreground program of the pane whose terminal is `pane_tty`: it leads the terminal's
---foreground process group (its pid is the group's id), and that terminal is the pane's, so a tool inside another
---program's terminal (script(1), another Neovim's `:terminal`) is not. Leading, not only belonging: a shell without job
---control runs `tool &` in its own foreground group while the shell reads the terminal (seen live).
---No name is compared: tmux names a pane's program after argv[0] of the group leader on Linux (cut at the first space)
---and after the kernel's 15-byte name on macOS, while ps's short name is 15 bytes on Linux and 16 on macOS, so the names
---differ for a long program name, `exec -a` or a process title (seen live).
---@param pid integer
---@param pane_tty string `#{pane_tty}`: /dev/ttys005 on macOS, /dev/pts/4 on Linux
---@return boolean? front nil when the process is gone
---@return sidekick_ultra.Error? err a failing ps
local function in_front(pid, pane_tty)
  local term, err = proc.terminal(pid)
  if not term then
    return nil, err
  end
  return term.tpgid == pid and "/dev/" .. term.tty == pane_tty
end

---The shallowest process of `root`'s tree (breadth-first) that runs a configured tool and that `accept`, when given,
---takes. A match `accept` refuses (or answers nil for, a process that is gone) is passed over, and the walk goes on
---below and beside it: a tool started again after its first copy was suspended is found.
---@param root integer
---@param configured table<string, sidekick_ultra.Tool>
---@param accept? fun(pid: integer): boolean?, sidekick_ultra.Error?
---@return string? tool_name
---@return integer? pid
---@return string? proc_name the process name nvim reads (the interpreter's, for a script)
---@return sidekick_ultra.Error? err a failing ps
local function find_tool(root, configured, accept)
  local queue, seen, i = { root }, { [root] = true }, 1
  while queue[i] do
    local pid = queue[i]
    i = i + 1
    local proc_name = proc.name(pid)
    if proc_name then
      local name, err = proc.tool_of(configured, pid, { proc_name })
      if err then
        return nil, nil, nil, err
      end
      if name then
        local taken, accept_err
        if accept then
          taken, accept_err = accept(pid)
          if accept_err then
            return nil, nil, nil, accept_err
          end
        else
          taken = true
        end
        if taken then
          return name, pid, proc_name
        end
      end
    end
    local has_kids, kids = pcall(vim.api.nvim_get_proc_children, pid)
    for _, kid in ipairs(has_kids and type(kids) == "table" and kids or {}) do
      if not seen[kid] then
        seen[kid] = true
        table.insert(queue, kid)
      end
    end
  end
end

---@param tool_name string
---@param pane string
---@param cwd string
---@param pid integer
---@param proc_name string
---@return sidekick_ultra.Session
local function session_of(tool_name, pane, cwd, pid, proc_name)
  return {
    id = M.name .. ":" .. pane,
    backend = M.name,
    tool = tool_name,
    cwd = cwd,
    pid = pid,
    proc_name = proc_name,
    pane = pane,
  }
end

---@param configured table<string, sidekick_ultra.Tool>
function M.list(configured)
  local res, err = run({ "list-panes", "-a", "-F", LIST_FORMAT })
  if not res then
    ---@cast err -nil
    if no_server(err) then
      return {}
    end
    return nil, err
  end
  local ret, listed = {}, {}
  local own_pane = M.inside() and vim.env.TMUX_PANE or nil
  for _, row in ipairs(vim.split(res.stdout, "\n", { plain = true, trimempty = true })) do
    local f = vim.split(row, "\t", { plain = true })
    local root = tonumber(f[2])
    if #f < 5 or not f[1]:match("^%%%d+$") or not root then
      return nil, errors.new("backend_error", "tmux printed an unexpected pane list")
    end
    local cwd = table.concat(f, "\t", 5)
    -- A linked window lists its panes once per session that links it (seen live); the first row wins.
    local again = listed[f[1]]
    listed[f[1]] = true
    -- nvim's own pane is never a session; it is skipped before its tree is walked.
    if f[3] ~= "1" and not again and f[1] ~= own_pane then
      local pane_tty = f[4]
      -- Only a tool in front of the pane is a session.
      local name, pid, proc_name, find_err = find_tool(root, configured, function(candidate)
        return in_front(candidate, pane_tty)
      end)
      if find_err then
        return nil, find_err
      end
      if name then
        ---@cast pid -nil
        ---@cast proc_name -nil
        if cwd == "" then
          return nil, errors.new("backend_error", "tmux printed no working directory for pane " .. f[1])
        end
        table.insert(ret, session_of(name, f[1], cwd, pid, proc_name))
      end
    end
  end
  return ret
end

---The single-element command tmux runs through its default shell's `-c`: the word, quoted, after `exec`. dash and fish
---fork a bare word and wait, so the shell would lead the pane's foreground group and `in_front` would refuse the tool;
---with `exec` sh, bash, zsh, dash and fish all replace themselves with it (seen live on macOS and Linux).
---@param word string
---@return string
local function exec_word(word)
  return "exec '" .. word:gsub("'", "'\\''") .. "'"
end

---@return number
local function now()
  return vim.uv.hrtime() / 1e6
end

---The session record of the pane `start` just split, whose root process is `root`: the started tool's own process.
---tmux prints the pane once it has forked the root, which then runs its exec chain (the default shell's `-c` for a
---one-word command, a #! script's interpreter, then the tool; seen live on Linux as dash, sh, then the tool, in one
---pid), so a name read before the chain ends is not the tool's and would fail the liveness rule once the root execs on.
---The tree is read again until it runs the tool; the wait ends when it does, when the root is no longer visible (it
---exited) or a read fails, when the user interrupts it, and at the last read once exec.DEFAULT_TIMEOUT_MS have passed.
---No event says when an exec ends, so the tree is polled on exec.start_step's schedule: a read walks the tree and may
---run `ps`, so a start that never finds its tool must not read it in a tight loop. Only fast events run between reads.
---@param tool sidekick_ultra.Tool
---@param opts sidekick_ultra.StartOpts
---@param pane string
---@param root integer
---@return sidekick_ultra.Session? session
---@return sidekick_ultra.Error? err
local function started_session(tool, opts, pane, root)
  local own = { [tool.name] = tool }
  local deadline = now() + exec.DEFAULT_TIMEOUT_MS
  local root_name, sleeps = nil, 0
  while true do
    local _, pid, proc_name, find_err = find_tool(root, own)
    if find_err then
      return nil, find_err
    end
    if pid then
      ---@cast proc_name -nil
      return session_of(tool.name, pane, opts.cwd, pid, proc_name)
    end
    root_name = proc.name(root)
    if not root_name then
      return nil, errors.new("backend_error", ("pane %s is not visible to this nvim"):format(pane))
    end
    if now() >= deadline then
      break
    end
    sleeps = sleeps + 1
    local _, why = vim.wait(exec.start_step(sleeps, deadline - now()), nil, nil, true)
    if why == -2 then
      return nil,
        errors.new("backend_error", ("the wait for pane %s to run %s was interrupted"):format(pane, tool.name))
    end
  end
  return nil,
    errors.new(
      "backend_error",
      ("pane %s did not run %s within %d ms (last seen: %s)"):format(
        pane,
        tool.name,
        exec.DEFAULT_TIMEOUT_MS,
        root_name
      )
    )
end

---Split a new pane to the right of nvim's own pane, without focus, running the tool, and return once the tool runs
---there (see `started_session`). With several command words tmux runs them directly as argv; with one it goes through
---the default shell's `-c`, so that word is shell-escaped and exec'd (see `exec_word`).
---@param tool sidekick_ultra.Tool
---@param opts sidekick_ultra.StartOpts
function M.start(tool, opts)
  local args = { "split-window", "-h", "-d", "-t", vim.env.TMUX_PANE, "-c", opts.cwd }
  for _, pair in ipairs(exec.env_pairs(opts.env)) do
    vim.list_extend(args, { "-e", pair })
  end
  vim.list_extend(args, { "-P", "-F", START_FORMAT, "--" })
  if #tool.cmd == 1 then
    table.insert(args, exec_word(tool.cmd[1]))
  else
    vim.list_extend(args, tool.cmd)
  end
  local res, err = run(args)
  if not res then
    return nil, err
  end
  local pane, root = res.stdout:match("^(%%%d+)\t(%d+)\n?$")
  if not pane then
    return nil, errors.new("backend_error", "tmux printed no id for the new pane")
  end

  local session, session_err = started_session(tool, opts, pane, tonumber(root) --[[@as integer]])
  if session_err then
    session_err.msg = ("%s; pane %s was left open"):format(session_err.msg, pane)
  end
  return session, session_err
end

---One `display-message -p -t <pane> <format>`, trimmed. A pane that does not exist is answered with "not found", never
---with an empty string.
---@param pane string
---@param format string
---@return string? out the trimmed answer of `display-message -p`
---@return sidekick_ultra.Error? err
local function display(pane, format)
  local res, err = run({ "display-message", "-p", "-t", pane, format })
  if not res then
    return nil, err
  end
  local out = vim.trim(res.stdout)
  -- tmux 3.8 answers a pane that does not exist with exit 0 and no output (seen live), not with an error.
  if out == "" then
    return nil, errors.new("backend_error", ("tmux pane %s not found"):format(pane))
  end
  return out
end

---Leave any mode the pane is in (copy mode after a scroll-back). In a mode the pane takes keys and pastes for the mode,
---not for the program, so Enter would end copy mode and the text would not reach the tool. The man page does not say
---whether `copy-mode -q` is harmless on a pane in no mode, so the mode count is read first (`#{pane_in_mode}`) and
---`copy-mode -q`, which cancels every mode, runs only when it is above zero.
---@param pane string
---@return true? ok
---@return sidekick_ultra.Error? err
local function leave_mode(pane)
  local out, err = display(pane, "#{pane_in_mode}")
  if not out then
    return nil, err
  end
  local modes = tonumber(out)
  if not modes then
    return nil, errors.new("backend_error", ("tmux printed an unexpected mode count for pane %s: %s"):format(pane, out))
  end
  if modes > 0 then
    local _, quit_err = run({ "copy-mode", "-q", "-t", pane })
    if quit_err then
      return nil, quit_err
    end
  end
  return true
end

---The tool of an attached session may have been suspended or sent to the background since discovery; its pid still
---passes the registry's liveness check. Text pasted then would reach the shell, which runs it. So before a send the
---session's pid must still be the pane's foreground program (the rule `list` applies, see `in_front`): one
---`display-message` and one `ps`.
---@param session sidekick_ultra.TmuxSession
---@return true? ok
---@return sidekick_ultra.Error? err
local function require_foreground(session)
  local pane_tty, err = display(session.pane, "#{pane_tty}")
  if not pane_tty then
    return nil, err
  end
  local front, front_err = in_front(session.pid, pane_tty)
  if front_err then
    return nil, front_err
  end
  if front == nil then
    return nil, errors.new("backend_error", ("tmux pane %s: the tool's process is gone"):format(session.pane))
  end
  if not front then
    return nil,
      errors.new(
        "backend_error",
        ("tmux pane %s: the tool (pid %d) is not the foreground program of %s"):format(
          session.pane,
          session.pid,
          pane_tty
        )
      )
  end
  return true
end

---Raw text through a named paste buffer: `-r` keeps LF as LF, so no Enter is sent, `-S` stops tmux from passing the
---buffer through vis(3) (the default since tmux 3.7, which would turn an ESC byte into the text `\033`), and `-d`
---deletes the buffer.
---@param session sidekick_ultra.TmuxSession
---@param text string
---@return sidekick_ultra.ExecResult? ok
---@return sidekick_ultra.Error? err
function M.send(session, text)
  local foreground, foreground_err = require_foreground(session)
  if not foreground then
    return nil, foreground_err
  end
  local left, mode_err = leave_mode(session.pane)
  if not left then
    return nil, mode_err
  end
  buffer_count = buffer_count + 1
  local buffer = ("sku-%d-%d"):format(vim.uv.os_getpid(), buffer_count)
  local loaded, err = run({ "load-buffer", "-b", buffer, "-" }, { stdin = text })
  if not loaded then
    return nil, err
  end
  local pasted, paste_err = run({ "paste-buffer", "-b", buffer, "-d", "-r", "-S", "-t", session.pane })
  if not pasted then
    -- The paste failed, so `-d` never ran: do not leave the text in the server.
    run({ "delete-buffer", "-b", buffer })
    return nil, paste_err
  end
  return pasted
end

---No foreground check: an Enter alone into a shell runs nothing new (the text it would run was refused by `send`).
---@param session sidekick_ultra.TmuxSession
---@return sidekick_ultra.ExecResult? ok
---@return sidekick_ultra.Error? err
function M.submit(session)
  local left, mode_err = leave_mode(session.pane)
  if not left then
    return nil, mode_err
  end
  return run({ "send-keys", "-t", session.pane, "Enter" })
end

---The id of nvim's own session and whether it holds `pane`: one `list-panes -s -t $TMUX_PANE`.
---@param pane string
---@return string? own the session id, `$N`
---@return boolean? holds
---@return sidekick_ultra.Error? err
local function own_session(pane)
  local res, err = run({ "list-panes", "-s", "-t", vim.env.TMUX_PANE, "-F", OWN_FORMAT })
  if not res then
    return nil, nil, err
  end
  local own, holds = nil, false
  for _, row in ipairs(vim.split(res.stdout, "\n", { plain = true, trimempty = true })) do
    local id, listed = row:match("^(%$%d+)\t(%%%d+)$")
    if not id or (own and id ~= own) then
      return nil, nil, errors.new("backend_error", "tmux printed an unexpected pane list for nvim's session")
    end
    own, holds = id, holds or listed == pane
  end
  if not own then
    return nil, nil, errors.new("backend_error", "tmux printed an unexpected pane list for nvim's session")
  end
  return own, holds
end

---`select-window ; select-pane` is server-side and needs no client. A bare pane id names the window in the session tmux
---finds best, the most recently active of those that link it (seen live), so inside tmux the pane is selected through
---nvim's own session (`$N:.%M`) whenever that session holds it, linked windows included, and the client stays.
---Otherwise `switch-client` moves the client to the pane, in a session that holds it.
---@param session sidekick_ultra.TmuxSession
---@return sidekick_ultra.ExecResult? ok
---@return sidekick_ultra.Error? err
function M.focus(session)
  local pane = session.pane
  local select = { "select-window", "-t", pane, ";", "select-pane", "-t", pane }
  if not M.inside() then
    return run(select)
  end
  local own, holds, err = own_session(pane)
  if not own then
    return nil, err
  end
  if holds then
    select[3] = own .. ":." .. pane
    return run(select)
  end
  return run(vim.list_extend(select, { ";", "switch-client", "-t", pane }))
end

return M
