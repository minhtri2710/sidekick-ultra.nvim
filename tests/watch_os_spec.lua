local fake = require("tests.helpers.fake")
local registry = require("sidekick-ultra.registry")
local watch = require("sidekick-ultra.watch")

local expect = MiniTest.expect

-- The spec lets the OS's file events through to the watcher (inotify, FSEvents, ReadDirectoryChangesW) and waits on
-- conditions, never on elapsed time: the watcher's own callback having run for a file, and its debounce timers having
-- fired. Each wait has this bound only to turn a hang into a failure. Reaching it means the OS kept an event from the
-- watcher for a minute, so a user would not see the reload either.
local BOUND_MS = 60000

local new_fs_event, new_timer = vim.uv.new_fs_event, vim.uv.new_timer

---Directories the watcher started a handle on -> file name -> how often the watcher's callback ran for it.
---@type table<string, table<string, integer>>
local seen = {}
---The timers watch.lua created while the spies are in place: the watcher's debounce timers.
---@type uv.uv_timer_t[]
local timers = {}

---Spy on the watcher's handles and timers without changing them: each fs_event handle is the real one, and its
---callback runs the watcher's own callback first, then counts the event.
local function spy()
  vim.uv.new_fs_event = function()
    local handle = new_fs_event()
    if not handle then
      return handle
    end
    local spied = {}
    function spied:start(dir, flags, callback)
      local rc = handle:start(dir, flags, function(err, filename, events)
        callback(err, filename, events)
        if filename then
          seen[dir][filename] = (seen[dir][filename] or 0) + 1
        end
      end)
      if rc == 0 then
        seen[dir] = {}
      end
      return rc
    end
    function spied:close()
      handle:close()
    end
    return spied
  end
  -- Only a timer made in watch.lua: on 0.13 vim.wait is Lua and makes its own timer through the same function.
  vim.uv.new_timer = function()
    local timer = new_timer()
    if debug.getinfo(2, "S").source:match("[/\\]sidekick%-ultra[/\\]watch%.lua$") then
      table.insert(timers, timer)
    end
    return timer
  end
end

---Run what the watcher has pending: wait until each debounce timer has fired, then flush the callbacks they scheduled
---(the `checktime`), which run before the flush's own.
local function settle()
  expect.equality(
    vim.wait(BOUND_MS, function()
      return vim.iter(timers):all(function(timer)
        return timer:is_closing() or not timer:is_active()
      end)
    end, 1),
    true
  )
  fake.flush()
end

describe("watch, on the operating system's file events", function()
  local file, probe

  before_each(function()
    seen, timers = {}, {}
    spy()
    fake.reset({ claude = { cmd = fake.INSTALLED } })
    -- The directory by its long name. On Windows tempname() can sit under an 8.3 short name (C:\Users\RUNNER~1) that
    -- resolve() keeps, and on a handle started on such a path libuv (Neovim 0.12) names a file by the long path cut at
    -- the short path's length ("88\probe.txt"), so the spy would never count it. The watcher ignores the name.
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = assert(vim.uv.fs_realpath(dir))
    file, probe = dir .. "/one.txt", dir .. "/probe.txt"
    vim.fn.writefile({ "one" }, file)
  end)
  after_each(function()
    registry.reset()
    watch.setup(false)
    vim.cmd("silent! %bwipeout!")
    vim.uv.new_fs_event, vim.uv.new_timer = new_fs_event, new_timer
  end)

  it("reloads a buffer when the OS reports an edit of its file", function()
    vim.cmd("silent edit " .. vim.fn.fnameescape(file))
    registry.attach(fake.session("herdr", "claude"))
    fake.flush()
    -- One handle, on the file's directory, named as vim.fs.dirname names it (forward slashes on Windows).
    local dir = vim.fs.dirname(file)
    expect.equality(vim.tbl_keys(seen), { dir })
    local events = seen[dir]
    -- FSEvents arms a handle on its own thread after start() returns, and drops what is written before. Write another
    -- file until the watcher's callback has run for it: from then on the handle reports each write.
    expect.equality(
      vim.wait(BOUND_MS, function()
        if events["probe.txt"] then
          return true
        end
        vim.fn.writefile({ "probe" }, probe)
        return false
      end, 20),
      true
    )
    -- Run the checktime the watch start and the probe scheduled. The only write to one.txt so far came before the watch
    -- started; if the OS reports it at all, it reports it no later than the probe it precedes (a handle gets its
    -- directory's events in order), so from here on an event for one.txt is the edit's.
    settle()
    events["one.txt"] = nil
    vim.fn.writefile({ "edited", "more" }, file)
    expect.equality(
      vim.wait(BOUND_MS, function()
        return events["one.txt"] ~= nil
      end, 1),
      true
    )
    settle()
    expect.equality(vim.api.nvim_buf_get_lines(vim.fn.bufnr(file), 0, 1, false), { "edited" })
  end)

  -- A user's path can hold an 8.3 short name (C:\Users\RUNNER~1), and the watcher then starts its handle on it. libuv
  -- names a file under such a handle by the long path cut at the short path's length ("88\one.txt"); the watcher ignores
  -- the name, so the file must still reload. 8.3 names exist only on Windows.
  if vim.fn.has("win32") == 1 then
    it("reloads a buffer opened under an 8.3 short path when the OS reports an edit of its file", function()
      -- The short form of the long directory, from cmd's %~s (GetShortPathName), whatever TEMP looks like. Not
      -- fnamemodify(":8"): on Neovim 0.12.6 it gave no 8.3 component on windows-latest (run 48249694254).
      local long = vim.fs.dirname(file):gsub("/", "\\")
      local short =
        vim.trim(vim.fn.system({ "cmd.exe", "/d", "/c", ('for %%I in ("%s") do @echo %%~sI'):format(long) }))
      expect.equality(vim.v.shell_error, 0)
      local sfile, sprobe = short .. "/one.txt", short .. "/probe.txt"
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
      local dir = vim.fs.dirname(sfile)
      expect.equality(vim.tbl_keys(seen), { dir })
      local events = seen[dir]
      ---How often the watcher's callback ran for `name`, under the cut names libuv gives on this handle.
      local function count(name)
        local n = 0
        for reported, times in pairs(events) do
          if vim.fs.basename(reported) == name then
            n = n + times
          end
        end
        return n
      end
      expect.equality(
        vim.wait(BOUND_MS, function()
          if count("probe.txt") > 0 then
            return true
          end
          vim.fn.writefile({ "probe" }, sprobe)
          return false
        end, 20),
        true
      )
      settle()
      for reported in pairs(events) do
        events[reported] = nil
      end
      vim.fn.writefile({ "edited", "more" }, sfile)
      expect.equality(
        vim.wait(BOUND_MS, function()
          return count("one.txt") > 0
        end, 1),
        true
      )
      settle()
      expect.equality(vim.api.nvim_buf_get_lines(vim.fn.bufnr(sfile), 0, 1, false), { "edited" })
    end)
  end
end)
