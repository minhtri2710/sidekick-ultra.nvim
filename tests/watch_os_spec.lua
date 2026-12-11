local fake = require("tests.helpers.fake")
local registry = require("sidekick-ultra.registry")
local watch = require("sidekick-ultra.watch")

local expect = MiniTest.expect

-- The spec starts the watcher's real handles (inotify, FSEvents, ReadDirectoryChangesW) and checks what a user sees: an
-- edit reloads its buffer within the watcher's periodic check, whether the OS reports the edit at once, late or never.
-- No wait here depends on when the OS reports anything: macOS FSEvents reported edits up to 47 s late on a loaded host
-- and loses what is written while libuv rebuilds its stream, and no bound is safe above that. How the watcher reacts to
-- an event is pinned in watch_spec, with held handles.
-- Waiting for the watcher's own timers has this bound only to turn a hang into a failure.
local BOUND_MS = 60000
-- An edit reloads within watch.POLL_MS plus this: the debounce (100 ms) and the main loop getting to the callbacks.
local SLACK_MS = 1000

local new_fs_event, new_timer = vim.uv.new_fs_event, vim.uv.new_timer

---Directories the watcher started a handle on.
---@type table<string, true>
local seen = {}
---The timers created while the spies are in place: the watcher's debounce timers.
---@type uv.uv_timer_t[]
local timers = {}

---Spy on the watcher's handles and timers without changing them: each fs_event handle is the real one, with the
---watcher's own callback; the spy notes which directories it started on.
local function spy()
  vim.uv.new_fs_event = function()
    local handle = new_fs_event()
    if not handle then
      return handle
    end
    local spied = {}
    function spied:start(dir, flags, callback)
      local rc = handle:start(dir, flags, callback)
      if rc == 0 then
        seen[dir] = true
      end
      return rc
    end
    function spied:close()
      handle:close()
    end
    return spied
  end
  vim.uv.new_timer = function()
    local timer = new_timer()
    table.insert(timers, timer)
    return timer
  end
end

---Run what the watcher has pending: wait until each debounce timer has fired, then flush the callbacks they scheduled
---(the `checktime`), which run before the flush's own. The periodic check repeats while a session is attached and is no
---pending work.
local function settle()
  expect.equality(
    vim.wait(BOUND_MS, function()
      return vim.iter(timers):all(function(timer)
        return timer:is_closing() or not timer:is_active() or timer:get_repeat() > 0
      end)
    end, 1),
    true
  )
  fake.flush()
end

---Write `path` and expect its buffer to reload within one periodic check.
---@param path string
local function edit_reloads(path)
  vim.fn.writefile({ "edited", "more" }, path)
  expect.equality(
    vim.wait(watch.POLL_MS + SLACK_MS, function()
      return vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, 1, false)[1] == "edited"
    end, 10),
    true
  )
end

describe("watch, on the operating system's file events", function()
  local file

  before_each(function()
    seen, timers = {}, {}
    spy()
    fake.reset({ claude = { cmd = fake.INSTALLED } })
    -- The directory by its long name. On Windows tempname() can sit under an 8.3 short name (C:\Users\RUNNER~1) that
    -- resolve() keeps, and on a handle started on such a path libuv (Neovim 0.12) names a file by the long path cut at
    -- the short path's length ("88\one.txt"). The watcher ignores the name.
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = assert(vim.uv.fs_realpath(dir))
    file = dir .. "/one.txt"
    vim.fn.writefile({ "one" }, file)
  end)
  after_each(function()
    registry.reset()
    watch.setup(false)
    vim.cmd("silent! %bwipeout!")
    vim.uv.new_fs_event, vim.uv.new_timer = new_fs_event, new_timer
  end)

  it("reloads an edited file within one periodic check, while its directory is watched", function()
    vim.cmd("silent edit " .. vim.fn.fnameescape(file))
    registry.attach(fake.session("herdr", "claude"))
    fake.flush()
    -- One handle, on the file's directory, named as vim.fs.dirname names it (forward slashes on Windows).
    expect.equality(vim.tbl_keys(seen), { vim.fs.dirname(file) })
    -- Run the checktime the watch start scheduled, then edit.
    settle()
    edit_reloads(file)
  end)

  -- A user's path can hold an 8.3 short name (C:\Users\RUNNER~1), and the watcher then starts its handle on it. libuv
  -- names a file under such a handle by the long path cut at the short path's length ("88\one.txt"); the watcher ignores
  -- the name, so the file must still reload. 8.3 names exist only on Windows.
  if vim.fn.has("win32") == 1 then
    it("reloads an edited file opened under an 8.3 short path within one periodic check", function()
      -- The short form of the long directory, from cmd's %~s (GetShortPathName), whatever TEMP looks like. Not
      -- fnamemodify(":8"): on Neovim 0.12.6 it gave no 8.3 component on windows-latest (run 48249694254).
      local long = vim.fs.dirname(file):gsub("/", "\\")
      local short =
        vim.trim(vim.fn.system({ "cmd.exe", "/d", "/c", ('for %%I in ("%s") do @echo %%~sI'):format(long) }))
      expect.equality(vim.v.shell_error, 0)
      local sfile = short .. "/one.txt"
      -- The path opened really is a short one: a component is an 8.3 alias, and it is not the file's real name.
      expect.equality(
        vim.iter(vim.split(vim.fs.normalize(sfile), "/")):any(function(part)
          return part:find("~%d") ~= nil
        end),
        true
      )
      expect.no_equality(vim.fs.normalize(assert(vim.uv.fs_realpath(sfile))), vim.fs.normalize(sfile))
      vim.cmd("silent edit " .. vim.fn.fnameescape(sfile))
      registry.attach(fake.session("herdr", "claude"))
      fake.flush()
      -- The handle is on the short directory.
      expect.equality(vim.tbl_keys(seen), { vim.fs.dirname(sfile) })
      settle()
      edit_reloads(sfile)
    end)
  end
end)
