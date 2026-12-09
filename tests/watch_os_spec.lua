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

-- DIAG(windows): temporary, removed before merge.
local diag_n = 0
local function diag(fmt, ...)
  vim.uv.fs_write(2, ("DIAG " .. fmt .. "\n"):format(...))
end
local function diag_cb(label)
  return function(err, filename, events)
    diag_n = diag_n + 1
    if diag_n <= 60 then
      diag(
        "cb[%s] #%d err=%s filename=%s events=%s",
        label,
        diag_n,
        tostring(err),
        vim.inspect(filename),
        vim.inspect(events, { newline = " ", indent = "" })
      )
    end
  end
end
local diag_handles = {}

---Directories the watcher started a handle on -> file name -> how often the watcher's callback ran for it.
---@type table<string, table<string, integer>>
local seen = {}
---The timers created while the spies are in place: the watcher's debounce timers.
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
        diag_cb("watcher")(err, filename, events)
        callback(err, filename, events)
        if filename then
          seen[dir][filename] = (seen[dir][filename] or 0) + 1
        end
      end)
      diag("watcher start rc=%s dir=%q", tostring(rc), dir)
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
  vim.uv.new_timer = function()
    local timer = new_timer()
    table.insert(timers, timer)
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
    -- The directory by its long name. On Windows tempname() can sit under an 8.3 short name (C:\Users\RUNNER~1),
    -- which resolve() keeps; libuv reports a file under a handle on such a directory relative to the long name, cut at
    -- the short name's length ("88\probe.txt"), so the spy could not count it. The watcher ignores the name.
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    dir = assert(vim.uv.fs_realpath(dir))
    file, probe = dir .. "/one.txt", dir .. "/probe.txt"
    vim.fn.writefile({ "one" }, file)
    diag("TEMP=%s tempname-resolved=%q realpath=%s", tostring(vim.env.TEMP), dir, vim.inspect(vim.uv.fs_realpath(dir)))
    local forms = { backslash = (dir:gsub("/", "\\")), realpath = vim.uv.fs_realpath(dir) }
    for label, path in pairs(forms) do
      local h = new_fs_event()
      local rc, e = h:start(path, {}, diag_cb(label))
      diag("control %s start rc=%s err=%s path=%q", label, tostring(rc), tostring(e), path)
      table.insert(diag_handles, h)
    end
  end)
  after_each(function()
    for _, h in ipairs(diag_handles) do
      h:close()
    end
    diag_handles = {}
    diag("seen=%s", vim.inspect(seen, { newline = " ", indent = "" }))
    diag(
      "callbacks total=%d timers=%s",
      diag_n,
      vim.inspect(
        vim.tbl_map(function(t)
          return { active = t:is_active(), closing = t:is_closing() }
        end, timers),
        { newline = " ", indent = "" }
      )
    )
    registry.reset()
    watch.setup(false)
    vim.cmd("silent! %bwipeout!")
    vim.uv.new_fs_event, vim.uv.new_timer = new_fs_event, new_timer
  end)

  it("reloads a buffer when the OS reports an edit of its file", function()
    vim.cmd("silent edit " .. vim.fn.fnameescape(file))
    registry.attach(fake.session("herdr", "claude"))
    fake.flush()
    diag("bufname=%q dirname=%q", vim.api.nvim_buf_get_name(0), vim.fs.dirname(file))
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

  -- DIAG(windows): the product on the short-name form a user can have (resolve(tempname()) on the runner).
  it("DIAG reloads a buffer opened under the short-name path", function()
    local short = vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(short, "p")
    local sfile, sprobe = short .. "/one.txt", short .. "/probe.txt"
    vim.fn.writefile({ "one" }, sfile)
    vim.cmd("silent edit " .. vim.fn.fnameescape(sfile))
    registry.attach(fake.session("herdr", "claude"))
    fake.flush()
    local sdir = vim.fs.dirname(sfile)
    diag("short dir=%q handles=%s", sdir, vim.inspect(vim.tbl_keys(seen)))
    local before = diag_n
    local probed = vim.wait(BOUND_MS, function()
      if diag_n > before then
        return true
      end
      vim.fn.writefile({ "probe" }, sprobe)
      return false
    end, 20)
    diag("short probed=%s", tostring(probed))
    settle()
    vim.fn.writefile({ "edited", "more" }, sfile)
    local reloaded = vim.wait(BOUND_MS, function()
      return vim.api.nvim_buf_get_lines(vim.fn.bufnr(sfile), 0, 1, false)[1] == "edited"
    end, 1)
    diag("short reloaded=%s seen=%s", tostring(reloaded), vim.inspect(seen[sdir], { newline = " ", indent = "" }))
    expect.equality(reloaded, true)
  end)
end)
