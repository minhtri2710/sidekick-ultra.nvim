local fake = require("tests.helpers.fake")
local registry = require("sidekick-ultra.registry")
local watch = require("sidekick-ultra.watch")

local expect = MiniTest.expect

local flush = fake.flush

---The first line of the buffer that shows `path`.
---@param path string
---@return string
local function first_line(path)
  return vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, 1, false)[1]
end

---The fs_event handles opened while `hold_fs_events` is in place and not yet closed: handle -> its directory and
---callback once started.
---@type table<table, { dir?: string, callback?: function }>
local started = {}
---Directories the OS refuses to watch while `hold_fs_events` is in place: directory -> the error `start` returns.
---@type table<string, string>
local refused = {}
---How many times a held handle started, and how many closed, since `hold_fs_events`.
local counts = { starts = 0, closes = 0 }
---The timers the watcher made while `hold_fs_events` is in place: real ones, kept to ask whether any is armed.
---@type uv.uv_timer_t[]
local timers = {}
---The callback of each timer started to repeat every watch.POLL_MS (the watcher's periodic tick), to run a tick at a
---chosen moment. Neovim 0.13's vim.wait makes repeating timers too, at the interval it is given: so no row's POLL_MS
---(200, POLL_MS, NO_POLL_MS) may equal an interval this spec passes to vim.wait (1, 10).
---@type table<uv.uv_timer_t, function>
local ticks = {}
local new_fs_event, new_timer = vim.uv.new_fs_event, vim.uv.new_timer
---The methods every libuv timer shares; hold_fs_events wraps start to record the watcher's ticks. The timer taken to
---reach them is closed at once.
local timer_methods = (function()
  local timer = assert(new_timer())
  local methods = getmetatable(timer).__index
  timer:close()
  return methods
end)()
local timer_start = timer_methods.start
local POLL_MS = watch.POLL_MS
---The periodic check's interval in rows that pin another path to a reload (an event, an attach, a handle start or
---close): out of reach, so only that path can reload in time.
local NO_POLL_MS = 3600000

---Stand in for the operating system's file events: each handle is a table, not a libuv handle, and `edit` delivers
---the event. The OS has no bound a spec can wait out, in either direction: its delivery (macOS FSEvents takes seconds
---under load) can also carry a write made before the handle started, and closing a real handle on macOS blocks the
---loop until FSEvents lets go of it (measured up to 363 ms under load), inside the wait of whatever flush follows.
---A held handle keeps what libuv enforces on 0.11 and 0.12: a second close raises, and a closed handle does not start.
---A real one still starts right after close and refuses from the next loop turn on; the held one refuses at once, which
---can only fail a watcher that restarts a handle it closed.
local function hold_fs_events()
  counts = { starts = 0, closes = 0 }
  vim.uv.new_timer = function()
    local timer = new_timer()
    table.insert(timers, timer)
    return timer
  end
  timer_methods.start = function(timer, timeout, rep, callback)
    if rep == watch.POLL_MS then
      ticks[timer] = callback
    end
    return timer_start(timer, timeout, rep, callback)
  end
  vim.uv.new_fs_event = function()
    local held = {}
    local closed = false
    started[held] = {}
    function held:start(dir, _, callback)
      if closed then
        return nil, "EINVAL: invalid argument"
      end
      if refused[dir] then
        return nil, refused[dir]
      end
      local stat = vim.uv.fs_stat(dir)
      if not (stat and stat.type == "directory") then
        return nil, "ENOENT: no such file or directory: " .. dir
      end
      started[self] = { dir = dir, callback = callback }
      counts.starts = counts.starts + 1
      return 0
    end
    function held:close()
      if closed then
        error(("handle %s is already closing"):format(tostring(self)))
      end
      closed = true
      counts.closes = counts.closes + 1
      started[self] = nil
    end
    return held
  end
end

local function release_fs_events()
  vim.uv.new_fs_event, vim.uv.new_timer = new_fs_event, new_timer
  timer_methods.start = timer_start
  ticks = {}
  started = {}
  refused = {}
  timers = {}
end

---Whether a timer the watcher made is armed: a debounced `checktime` or resync that has yet to run. A closed timer
---is not active, and a repeating one (the periodic check, armed while a session is attached) is no pending work.
---@return boolean
local function armed()
  return vim.iter(timers):any(function(timer)
    return not timer:is_closing() and timer:is_active() and timer:get_repeat() == 0
  end)
end

---The repeat intervals of the watcher's armed repeating timers: its periodic check, while a session is attached.
---@return integer[]
local function polls()
  return vim
    .iter(timers)
    :filter(function(timer)
      return not timer:is_closing() and timer:is_active() and timer:get_repeat() > 0
    end)
    :map(function(timer)
      return timer:get_repeat()
    end)
    :totable()
end

---Expect the periodic check armed, every POLL_MS, or not armed.
---@param on boolean
local function expect_polling(on)
  local intervals = polls()
  expect.equality(#intervals, on and 1 or 0)
  if on then
    expect.equality(intervals[1], watch.POLL_MS)
  end
end

---How long a row waits for what only the periodic check can do (a reload, a FileChangedShell or its Post): a
---hang bound, not the interval, which expect_polling pins, so a stalled loop cannot fail it. A row that expects nothing
---to happen waits three intervals instead: a stall only makes that wait see less.
local POLL_BOUND_MS = 10000

---The watcher's timers that are not closed.
---@return integer
local function live_timers()
  return #vim.tbl_filter(function(timer)
    return not timer:is_closing()
  end, timers)
end

---Wait until the watcher has nothing left to do: no timer armed, and the work a fired timer scheduled has run (which
---can arm another timer, so check again). The bound only turns a hang into a failure.
local function settle()
  repeat
    expect.equality(
      vim.wait(3000, function()
        return not armed()
      end, 1),
      true
    )
    flush()
  until not armed()
end

---Change the file under its buffer, as the agent does, with no file event. `checktime` sees a change by the file's
---mtime only (fileio.c time_differs: the nanoseconds differ, or on Linux and Windows the seconds are more than 1 apart;
---the size is not compared), and two writes within one kernel timestamp tick share an mtime (159 of 2000 back-to-back
---pairs in ubuntu:26.04, 0 of 2000 on macOS). So the change sets the mtime itself, 2 s past the one before, in whole
---seconds: every change is one `checktime` sees, on every OS, and a row that expects no reload fails if one happens.
---@param path string
---@param text string the new first line
local function change(path, text)
  local before = assert(vim.uv.fs_stat(path))
  vim.fn.writefile({ text, "more" }, path)
  local mtime = before.mtime.sec + 2
  assert(vim.uv.fs_utime(path, mtime, mtime))
end

---Change the file under its buffer (`change`) and deliver the change to every open handle on its directory, as the
---OS would.
---@param path string
---@param text string the new first line
---@return integer delivered the number of handles that got the event
local function edit(path, text)
  change(path, text)
  local delivered = 0
  for _, watcher in pairs(started) do
    if watcher.dir == vim.fs.dirname(path) then
      delivered = delivered + 1
      watcher.callback(nil, vim.fs.basename(path), { change = true })
    end
  end
  return delivered
end

---Whether the buffer that shows `path` reloads after the file is edited under it. The watcher gets the event once;
---the wait is for its debounce timer and the scheduled `checktime`, the bound only turns a hang into a failure.
---@param path string
---@param text string
---@return boolean
local function reloads(path, text)
  expect.equality(edit(path, text), 1)
  return vim.wait(3000, function()
    return first_line(path) == text
  end, 1)
end

---Edit the file under its buffer and check nothing reloads it: `delivered` handles get the event (0 when none watches
---its directory, 1 when a detached watcher keeps its handle). Then every timer the watcher armed (a resync a reload
---left behind) runs out and its scheduled work runs; the bound only turns a hang into a failure. The buffer keeps its
---text.
---@param path string
---@param delivered integer
local function expect_no_reload(path, delivered)
  local before = first_line(path)
  expect.equality(edit(path, "unseen"), delivered)
  settle()
  expect.equality(first_line(path), before)
end

---The number of fs_event handles the watcher opened and has not closed: it holds one per watched directory.
---@return integer
local function fs_event_handles()
  return vim.tbl_count(started)
end

describe("watch", function()
  local dir_a, dir_b, file_a, file_b

  ---@param path string
  local function open(path)
    vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  end

  before_each(function()
    hold_fs_events()
    fake.reset({ claude = { cmd = fake.INSTALLED } })
    local root = vim.fn.resolve(vim.fn.tempname())
    dir_a, dir_b = root .. "/a", root .. "/b"
    vim.fn.mkdir(dir_a, "p")
    vim.fn.mkdir(dir_b, "p")
    file_a, file_b = dir_a .. "/one.txt", dir_b .. "/two.txt"
    vim.fn.writefile({ "one" }, file_a)
    vim.fn.writefile({ "two" }, file_b)
    -- Rows about the periodic check set its interval themselves.
    watch.POLL_MS = NO_POLL_MS
  end)
  after_each(function()
    registry.reset()
    watch.setup(false)
    vim.cmd("silent! %bwipeout!")
    release_fs_events()
    watch.POLL_MS = POLL_MS
    pcall(vim.api.nvim_del_augroup_by_name, "watch-spec-shell")
  end)

  it("reloads a buffer when the agent edits its file, from the first attach to the last detach", function()
    open(file_a)
    expect_no_reload(file_a, 0)
    registry.attach(fake.session("herdr", "claude", 1))
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect.equality(reloads(file_a, "first"), true)
    registry.detach("herdr:claude1")
    flush()
    expect.equality(reloads(file_a, "second"), true)
    registry.detach("herdr:claude2")
    flush()
    expect_no_reload(file_a, 1)
  end)

  it("never reloads when the watch option is false", function()
    fake.reset({ claude = { cmd = fake.INSTALLED } }, { watch = false })
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect_no_reload(file_a, 0)
  end)

  it("follows the option it was set up with, not the stored configuration", function()
    watch.setup(false)
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect_no_reload(file_a, 0)
    watch.setup(true)
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect.equality(reloads(file_a, "enabled"), true)
  end)

  it("reloads the buffers of files opened after the watcher started", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    vim.cmd("split")
    open(file_b)
    -- The watcher picks up the new buffer after its resync debounce. It names the directory as vim.fs.dirname does
    -- (forward slashes on Windows), so compare in that form, as edit() does.
    expect.equality(
      vim.wait(3000, function()
        return vim.iter(vim.tbl_values(started)):any(function(watcher)
          return watcher.dir == vim.fs.dirname(file_b)
        end)
      end, 1),
      true
    )
    expect.equality(reloads(file_b, "later"), true)
    expect.equality(reloads(file_a, "earlier"), true)
  end)

  it("reloads a change made to a file before its directory was watched", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    -- The attach's own check runs first, so only the handle start can reload b.
    settle()
    vim.cmd("split")
    open(file_b)
    -- The watcher starts on b only after its resync debounce: this change reaches no handle.
    expect.equality(edit(file_b, "before"), 0)
    expect.equality(
      vim.wait(3000, function()
        return first_line(file_b) == "before"
      end, 1),
      true
    )
  end)

  it("watches one directory per file buffer, and closes a handle when no buffer needs its directory", function()
    local base = fs_event_handles()
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(fs_event_handles(), base + 2)
    vim.cmd("silent bwipeout! " .. vim.fn.bufnr(file_b))
    expect.equality(
      vim.wait(3000, function()
        return fs_event_handles() == base + 1
      end, 20),
      true
    )
  end)

  -- libuv keeps one FSEventStream per process on macOS and rebuilds it on every handle close, from "now": what is written
  -- in the other watched directories meanwhile is never reported (2 of 100 edits lost on 0.13.0 when another handle
  -- changed right before the edit). So a close while attached checks every buffer, as a start does.
  it("checks every buffer when it closes a handle while attached", function()
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    expect.equality(fs_event_handles(), 2)
    -- Changed while the stream is rebuilt: no handle reports it.
    change(file_a, "unreported")
    vim.cmd("silent bwipeout! " .. vim.fn.bufnr(file_b))
    expect.equality(
      vim.wait(3000, function()
        return fs_event_handles() == 1
      end, 1),
      true
    )
    expect.equality(armed(), true)
    settle()
    expect.equality(first_line(file_a), "unreported")
  end)

  it("closes a handle the OS refused to start, watches the other directories, and checks the refused one", function()
    watch.POLL_MS = POLL_MS
    local base = fs_event_handles()
    -- Keyed as the watcher names the directory: vim.fs.dirname's form, forward slashes on Windows.
    refused[vim.fs.dirname(file_a)] = "ENOSPC: no space left on device"
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(fs_event_handles(), base + 1)
    expect.equality(reloads(file_b, "watched"), true)
    -- No handle reports a's change; the periodic check reloads it.
    expect.equality(edit(file_a, "checked"), 0)
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return first_line(file_a) == "checked"
      end, 10),
      true
    )
  end)

  it("follows its buffers again on the next attach after its autocommand group was deleted", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    vim.api.nvim_del_augroup_by_name("sidekick-ultra-watch")
    registry.detach("herdr:claude1")
    flush()
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    vim.cmd("split")
    open(file_b)
    expect.equality(
      vim.wait(3000, function()
        return fs_event_handles() == 2
      end, 1),
      true
    )
    expect.equality(reloads(file_b, "followed"), true)
  end)

  it("closes no handle on detach, and reuses it on the next attach", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    local handles = vim.tbl_keys(started)
    expect.equality(#handles, 1)
    local before = vim.deepcopy(counts)
    registry.detach("herdr:claude1")
    flush()
    expect.equality(counts.closes, before.closes)
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect.equality(counts, before)
    expect.equality(vim.tbl_keys(started), handles)
    expect.equality(reloads(file_a, "reused"), true)
  end)

  it("reloads on the next attach a change made while no session was attached", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    registry.detach("herdr:claude1")
    flush()
    expect_no_reload(file_a, 1)
    registry.attach(fake.session("herdr", "claude", 2))
    expect.equality(
      vim.wait(3000, function()
        return first_line(file_a) == "unseen"
      end, 1),
      true
    )
  end)

  it("closes the handle of a directory whose last buffer goes while no session is attached", function()
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(fs_event_handles(), 2)
    registry.detach("herdr:claude1")
    flush()
    vim.cmd("silent bwipeout! " .. vim.fn.bufnr(file_b))
    expect.equality(
      vim.wait(3000, function()
        return fs_event_handles() == 1
      end, 1),
      true
    )
    expect.equality(counts.closes, 1)
    expect_no_reload(file_a, 1)
  end)

  it("starts no handle and reloads nothing for a buffer opened while no session is attached", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    registry.detach("herdr:claude1")
    flush()
    local before = vim.deepcopy(counts)
    -- Changed with no event: only a checktime would show it.
    change(file_a, "changed")
    vim.cmd("split")
    open(file_b)
    settle()
    expect.equality(counts, before)
    expect.equality(fs_event_handles(), 1)
    expect.equality(first_line(file_a), "one")
  end)

  it("keeps the same three timers across attach and detach cycles", function()
    open(file_a)
    for i = 1, 3 do
      registry.attach(fake.session("herdr", "claude", i))
      flush()
      registry.detach("herdr:claude" .. i)
      flush()
      expect.equality(live_timers(), 3)
    end
  end)

  -- The OS can report an edit late or never: macOS FSEvents took up to 47 s on a loaded host, and libuv's one
  -- FSEventStream per process is rebuilt on every handle start or close anywhere in Neovim (LSP file watchers too),
  -- losing what is written meanwhile. While a session is attached the watcher checks every buffer each POLL_MS as well.
  it("reloads a change the OS never reports, by its periodic check while a session is attached", function()
    watch.POLL_MS = POLL_MS
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    change(file_a, "unreported")
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return first_line(file_a) == "unreported"
      end, 10),
      true
    )
    expect_polling(true)
  end)

  it("runs its periodic check only while a session is attached, and closes it on setup", function()
    watch.POLL_MS = POLL_MS
    open(file_a)
    local handles = fs_event_handles()
    expect_polling(false)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect_polling(true)
    registry.detach("herdr:claude1")
    flush()
    expect_polling(false)
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect_polling(true)
    expect.equality(fs_event_handles(), handles + 1)
    watch.setup(false)
    expect_polling(false)
    expect.equality(live_timers(), 0)
    expect.equality(fs_event_handles(), handles)
  end)

  it("checks no buffer for longer than its periodic interval after the last detach", function()
    -- A short interval, so the wait below spans three of them.
    watch.POLL_MS = 200
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    -- Changed with no event: only a check reloads it. Attached, the same wait sees one.
    change(file_a, "attached")
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return first_line(file_a) == "attached"
      end, 10),
      true
    )
    registry.detach("herdr:claude1")
    flush()
    change(file_a, "detached")
    expect.equality(
      vim.wait(3 * watch.POLL_MS, function()
        return first_line(file_a) ~= "attached"
      end, 10),
      false
    )
  end)

  -- checktime runs FileChangedShell on every call for a buffer whose file is gone (fileio.c keeps looking for the file
  -- again), and the user's autocommands with it. The periodic check runs one only when a file changed since its last.
  it("runs the user's FileChangedShell once for a deleted file, not on every periodic check", function()
    watch.POLL_MS = 200
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    local shell = 0
    vim.api.nvim_create_autocmd("FileChangedShell", {
      group = vim.api.nvim_create_augroup("watch-spec-shell", { clear = true }),
      callback = function()
        shell = shell + 1
      end,
    })
    assert(os.remove(file_a))
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return shell > 0
      end, 10),
      true
    )
    expect.equality(
      vim.wait(3 * watch.POLL_MS, function()
        return shell > 1
      end, 10),
      false
    )
    -- Once the file is back, the check sees it again.
    vim.fn.writefile({ "back", "more" }, file_a)
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return first_line(file_a) == "back"
      end, 10),
      true
    )
  end)

  it("runs the user's FileChangedShell once for a file deleted before the attach", function()
    watch.POLL_MS = 200
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    registry.detach("herdr:claude1")
    flush()
    local shell = 0
    vim.api.nvim_create_autocmd("FileChangedShell", {
      group = vim.api.nvim_create_augroup("watch-spec-shell", { clear = true }),
      callback = function()
        shell = shell + 1
      end,
    })
    assert(os.remove(file_a))
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    -- The attach's own check reports it; the looks after it see nothing new.
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return shell > 0
      end, 10),
      true
    )
    expect.equality(
      vim.wait(3 * watch.POLL_MS, function()
        return shell > 1
      end, 10),
      false
    )
  end)

  -- checktime sees a change by the mtime to the nanosecond and by the mode (fileio.c buf_check_timestamp); the periodic
  -- check must see the same. change() moves the mtime by whole seconds, so these rows make the other two changes.
  it("reloads by its periodic check a rewrite in the same second at the same size", function()
    watch.POLL_MS = 200
    local second = os.time() - 100
    assert(vim.uv.fs_utime(file_a, second + 0.25, second + 0.25))
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    local before = assert(vim.uv.fs_stat(file_a))
    vim.fn.writefile({ "new" }, file_a)
    assert(vim.uv.fs_utime(file_a, second + 0.5, second + 0.5))
    local after = assert(vim.uv.fs_stat(file_a))
    expect.equality({ after.mtime.sec, after.size }, { before.mtime.sec, before.size })
    expect.equality(
      vim.wait(POLL_BOUND_MS, function()
        return first_line(file_a) == "new"
      end, 10),
      true
    )
  end)

  it("runs the user's FileChangedShellPost by its periodic check when only the file's mode changed", function()
    watch.POLL_MS = 200
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    local post = 0
    vim.api.nvim_create_autocmd("FileChangedShellPost", {
      group = vim.api.nvim_create_augroup("watch-spec-shell", { clear = true }),
      callback = function()
        post = post + 1
      end,
    })
    -- Read-only: a mode change Windows makes too. With 'autoread', checktime reloads the buffer for it, with no
    -- FileChangedShell, and runs FileChangedShellPost.
    assert(vim.uv.fs_chmod(file_a, tonumber("444", 8)))
    local waited = vim.wait(POLL_BOUND_MS, function()
      return post > 0
    end, 10)
    assert(vim.uv.fs_chmod(file_a, tonumber("644", 8)))
    expect.equality(waited, true)
  end)

  -- A tick that fired before the detach stopped its timer still runs its scheduled look after it.
  it("checks nothing for a periodic tick that runs after the detach", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    settle()
    local tick = vim.tbl_values(ticks)
    expect.equality(#tick, 1)
    registry.detach("herdr:claude1")
    flush()
    change(file_a, "detached")
    tick[1]()
    flush()
    settle()
    expect.equality(first_line(file_a), "one")
  end)

  it("leaves no autocommands or timers behind a detach when no handle was started", function()
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(live_timers() > 0, true)
    registry.detach("herdr:claude1")
    flush()
    expect.equality(vim.fn.exists("#sidekick-ultra-watch"), 0)
    expect.equality(live_timers(), 0)
  end)

  it("closes every handle on setup", function()
    open(file_a)
    vim.cmd("split")
    open(file_b)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    registry.detach("herdr:claude1")
    flush()
    expect.equality(fs_event_handles(), 2)
    watch.setup(true)
    expect.equality(fs_event_handles(), 0)
    expect.equality(armed(), false)
  end)

  -- A real handle can still run its callback after close: seen on macOS in 10 of 20 runs on 0.12.7 and 20 of 20 on
  -- 0.11.2. setup() closes every handle; an event that arrives after it must change nothing.
  it("ignores an event the OS delivers to a handle after setup closed it", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    local late = vim.tbl_map(function(watcher)
      return watcher.callback
    end, vim.tbl_values(started))
    expect.equality(#late, 1)
    watch.setup(true)
    change(file_a, "late")
    late[1](nil, vim.fs.basename(file_a), { change = true })
    flush()
    expect.equality(armed(), false)
    expect.equality(first_line(file_a), "one")
  end)

  it("leaves no buffer autocommands or timers behind once no handle is left", function()
    local function buffer_autocmds()
      return #vim.api.nvim_get_autocmds({ event = { "BufAdd", "BufDelete", "BufWipeout", "BufReadPost" } })
    end
    local before = buffer_autocmds()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(buffer_autocmds() > before, true)
    registry.detach("herdr:claude1")
    flush()
    vim.cmd("silent bwipeout! " .. vim.fn.bufnr(file_a))
    expect.equality(
      vim.wait(3000, function()
        return fs_event_handles() == 0
      end, 1),
      true
    )
    expect.equality(buffer_autocmds(), before)
    expect.equality(
      vim.iter(timers):all(function(timer)
        return timer:is_closing()
      end),
      true
    )
  end)
end)
