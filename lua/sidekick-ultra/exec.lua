---The only place that runs external commands. Tests replace `run`; everything else calls it through this table.
local errors = require("sidekick-ultra.errors")

local M = {}

M.DEFAULT_TIMEOUT_MS = 5000

---The longest sleep between two polls of a backend's `start` wait for its tool (tmux, rex, zellij); see `start_step`.
M.START_STEP_MS = 50

---How long a backend's `start` sleeps before its `n`-th poll after the first: 1 ms, doubling up to START_STEP_MS, then
---START_STEP_MS each, and not past the wait's deadline, `left` ms away, beyond rounding up to a whole ms; never under
---1 ms. vim.wait truncates its timeout to whole ms, so a sleep under 1 ms would return at once and the last polls
---before the deadline would read the pane back to back; and it raises on a negative timeout, which `left` is when the
---clock passed the deadline between the caller's check and this call (a GC pause, a descheduled process). An exec
---chain usually ends within a few ms of the split (seen live on Linux: under 4 ms), so the first polls come soon; from
---the seventh on, a start that never finds its tool reads its pane at most every START_STEP_MS. One schedule for every
---backend, so none reads its pane in a tighter loop than another.
---@param n integer
---@param left number
---@return integer ms
function M.start_step(n, left)
  return math.max(1, math.ceil(math.min(2 ^ (n - 1), M.START_STEP_MS, left)))
end

---How long a timed-out child has after SIGTERM before it gets SIGKILL. On Windows SIGTERM already terminates it.
M.KILL_GRACE_MS = 1000

---@class sidekick_ultra.ExecOpts
---@field stdin? string
---@field timeout_ms? integer
---@field env? table<string, string> extra variables added to the inherited environment

---@class sidekick_ultra.ExecResult
---@field code integer
---@field stdout string
---@field stderr string

---The `backend_error` of exec. A command that ran and failed sets `code` (its exit code) and `stderr` (the first line
---of its stderr), so a caller can classify the failure; a spawn failure, a timeout and invalid output carry neither
---`stderr` nor a failing exit code.
---@param msg string
---@param code? integer
---@return sidekick_ultra.Error
local function failure(msg, code)
  return errors.new("backend_error", msg, { code = code })
end

---Run `argv` synchronously. A spawn failure or a timeout is a `backend_error`; a non-zero exit is not
---(see `check`).
---@param argv string[]
---@param opts? sidekick_ultra.ExecOpts
---@return sidekick_ultra.ExecResult? result
---@return sidekick_ultra.Error? err
function M.run(argv, opts)
  opts = opts or {}
  local timeout = opts.timeout_ms or M.DEFAULT_TIMEOUT_MS
  local res
  local ok, proc = pcall(vim.system, argv, { text = true, stdin = opts.stdin, env = opts.env }, function(done)
    res = done
  end)
  if not ok then
    return nil, failure(("cannot run %s: %s"):format(tostring(argv[1]), tostring(proc)))
  end
  -- The timeout is this timer's, not vim.system's: vim.system reports its own timeout and a child's own exit 124 alike
  -- (exit 124, and no signal when the child exits by itself on SIGTERM). A timeout is a run not complete at the
  -- deadline: the child still runs, or it has exited but something it left keeps the output open. Only a child that
  -- still runs is signalled: once libuv reaps it the handle is closing, and its pid may belong to another process.
  -- So vim.system's wait() is never used: at its deadline it sends SIGKILL without that check.
  local timed_out = false
  local function signal(name)
    if not proc:is_closing() then
      proc:kill(name)
    end
  end
  local timer = assert(vim.uv.new_timer())
  timer:start(timeout, 0, function()
    timed_out = true
    signal("sigterm")
  end)
  local function complete()
    return res ~= nil
  end
  local _, why = vim.wait(timeout + M.KILL_GRACE_MS, complete, nil, true)
  if not res then
    timed_out = true
    signal("sigkill")
    vim.wait(M.KILL_GRACE_MS, complete, nil, true)
  end
  timer:stop()
  timer:close()
  if why == -2 then
    return nil, failure(("%s was interrupted"):format(argv[1]))
  end
  if not res or timed_out then
    return nil, failure(("%s timed out after %d ms"):format(argv[1], timeout))
  end
  return { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" }
end

---The error for a result a caller found to be a failure: `head` (default `<bin> exited with <code>`), then the first
---stderr line. For a caller that must read stdout before it decides, as `run` leaves a non-zero exit to the caller.
---@param argv string[]
---@param res sidekick_ultra.ExecResult
---@param head? string
---@return sidekick_ultra.Error
function M.result_error(argv, res, head)
  local first = vim.split(res.stderr, "\n", { plain = true })[1]
  head = head or ("%s exited with %d"):format(argv[1], res.code)
  local err = failure(first ~= "" and (head .. ": " .. first) or head, res.code)
  err.stderr = first
  return err
end

---`run`, with a non-zero exit mapped to an error (`result_error`).
---@param argv string[]
---@param opts? sidekick_ultra.ExecOpts
---@return sidekick_ultra.ExecResult? result
---@return sidekick_ultra.Error? err
function M.check(argv, opts)
  local res, err = M.run(argv, opts)
  if not res then
    return nil, err
  end
  if res.code ~= 0 then
    return nil, M.result_error(argv, res)
  end
  return res
end

---Decode JSON text, turning null into nil.
---@param text string
---@return boolean ok
---@return any? decoded
function M.decode(text)
  return pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
end

---`check`, with stdout decoded as JSON. Empty or invalid output is a `backend_error`; empty output also sets `empty`,
---for a caller that asks again.
---@param argv string[]
---@param opts? sidekick_ultra.ExecOpts
---@return any? decoded
---@return sidekick_ultra.Error? err
function M.json(argv, opts)
  local res, err = M.check(argv, opts)
  if not res then
    return nil, err
  end
  local ok, decoded = M.decode(res.stdout)
  if not ok then
    local invalid = failure(("%s printed invalid JSON"):format(argv[1]), res.code)
    invalid.empty = vim.trim(res.stdout) == "" or nil
    return nil, invalid
  end
  return decoded
end

---Where `bin` is found on PATH, in the shape of a backend's `available`.
---@param bin string
---@return boolean ok
---@return string? path
---@return string? source "PATH"
function M.on_path(bin)
  local path = vim.fn.exepath(bin)
  if path == "" then
    return false
  end
  return true, path, "PATH"
end

---The `K=V` words of `vars`, keys sorted.
---@param vars table<string, string>
---@return string[]
function M.env_pairs(vars)
  local keys = vim.tbl_keys(vars)
  table.sort(keys)
  return vim.tbl_map(function(key)
    return key .. "=" .. vars[key]
  end, keys)
end

---Whether nvim runs on Windows, and on Linux, each read once: the platform flags the plugin reads. Specs set them to
---reach another platform's path.
M.WINDOWS = vim.fn.has("win32") == 1
M.LINUX = vim.uv.os_uname().sysname == "Linux"

---The words that put `vars` in front of a command: `/usr/bin/env K=V ...`, nothing when `vars` is empty. For a CLI that
---has no environment flag. Windows has no /usr/bin/env, so there a non-empty `vars` is a `backend_error`.
---@param vars table<string, string>
---@param tool string the name of the tool the env belongs to, for the error
---@return string[]? words
---@return sidekick_ultra.Error? err
function M.env_prefix(vars, tool)
  local words = M.env_pairs(vars)
  if #words == 0 then
    return {}
  end
  if M.WINDOWS then
    return nil,
      errors.new(
        "backend_error",
        ("Windows has no /usr/bin/env to pass the env of tool %s: set env = {} for it to start it"):format(tool)
      )
  end
  return vim.list_extend({ "/usr/bin/env" }, words)
end

return M
