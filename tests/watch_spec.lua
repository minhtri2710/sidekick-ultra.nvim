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

---The fs_event handles started while `hold_fs_events` is in place: handle -> its directory and callback.
---@type table<table, { dir: string, callback: function }>
local started = {}
local new_fs_event = vim.uv.new_fs_event

---Hold back the operating system's file events. Each handle stays a real one on its directory (so `vim.uv.walk` sees
---it), but what the OS reports never reaches its callback: `edit` delivers the event instead. The OS's delivery has
---no bound a spec can wait out (macOS FSEvents takes seconds under load) and can carry a write made before the handle
---started, so a spec that waits for it races the OS.
local function hold_fs_events()
  vim.uv.new_fs_event = function()
    local handle = new_fs_event()
    if not handle then
      return handle
    end
    local held = {}
    function held:start(dir, flags, callback)
      local rc = handle:start(dir, flags, function() end)
      if rc == 0 then
        started[self] = { dir = dir, callback = callback }
      end
      return rc
    end
    function held:close()
      started[self] = nil
      handle:close()
    end
    return held
  end
end

local function release_fs_events()
  vim.uv.new_fs_event = new_fs_event
  started = {}
end

---Edit the file under its buffer, as the agent does, and deliver the change to every open handle on its directory, as
---the OS would.
---@param path string
---@param text string the new first line
---@return integer delivered the number of handles that got the event
local function edit(path, text)
  vim.fn.writefile({ text, "more" }, path)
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

---Edit the file under its buffer and check the buffer keeps its text: no handle watches its directory, so no event
---reaches the watcher, and nothing it had scheduled reloads the buffer.
---@param path string
local function expect_no_reload(path)
  local before = first_line(path)
  expect.equality(edit(path, "unseen"), 0)
  flush()
  expect.equality(first_line(path), before)
end

---The number of open fs_event handles in the loop: the watcher holds one per watched directory.
---@return integer
local function fs_event_handles()
  local n = 0
  vim.uv.walk(function(handle)
    if handle:get_type() == "fs_event" and not handle:is_closing() then
      n = n + 1
    end
  end)
  return n
end

---The open timer handles in the loop.
---@return table<uv.uv_timer_t, true>
local function open_timers()
  local timers = {}
  vim.uv.walk(function(handle)
    if handle:get_type() == "timer" and not handle:is_closing() then
      timers[handle] = true
    end
  end)
  return timers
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
  end)
  after_each(function()
    registry.reset()
    watch.setup(false)
    vim.cmd("silent! %bwipeout!")
    release_fs_events()
  end)

  it("reloads a buffer when the agent edits its file, from the first attach to the last detach", function()
    open(file_a)
    expect_no_reload(file_a)
    registry.attach(fake.session("herdr", "claude", 1))
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect.equality(reloads(file_a, "first"), true)
    registry.detach("herdr:claude1")
    flush()
    expect.equality(reloads(file_a, "second"), true)
    registry.detach("herdr:claude2")
    flush()
    expect_no_reload(file_a)
  end)

  it("never reloads when the watch option is false", function()
    fake.reset({ claude = { cmd = fake.INSTALLED } }, { watch = false })
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect_no_reload(file_a)
  end)

  it("follows the option it was set up with, not the stored configuration", function()
    watch.setup(false)
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect_no_reload(file_a)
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
    registry.detach("herdr:claude1")
    flush()
    expect.equality(fs_event_handles(), base)
  end)

  it("closes its handles on the last detach even when its autocommand group was deleted, and starts again", function()
    local base = fs_event_handles()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    expect.equality(fs_event_handles(), base + 1)
    vim.api.nvim_del_augroup_by_name("sidekick-ultra-watch")
    registry.detach("herdr:claude1")
    -- The flush delivers the detach event. Deleting the group a second time raises out of the detach autocommand; run
    -- through `:lua`, that is an exception for pcall to take, so the error does not reach the log. The test does not
    -- ask whether it raised, only what stop() left behind.
    pcall(vim.fn.execute, "lua require('tests.helpers.fake').flush()")
    expect.equality(fs_event_handles(), base)
    registry.attach(fake.session("herdr", "claude", 2))
    flush()
    expect.equality(fs_event_handles(), base + 1)
    expect.equality(reloads(file_a, "again"), true)
  end)

  it("ignores a file event that reaches it after the last detach", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    local callbacks = vim.tbl_map(function(watcher)
      return watcher.callback
    end, vim.tbl_values(started))
    expect.equality(#callbacks, 1)
    registry.detach("herdr:claude1")
    flush()
    -- stop() closed the handle, and libuv runs no callback of a closed handle; this delivers to it anyway. stop() left
    -- no checktime behind, so the callback must drop the event rather than call one.
    expect.no_error(callbacks[1], nil, vim.fs.basename(file_a), { change = true })
  end)

  it("stops and closes its debounce timers on the last detach", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    -- Run the watcher's own attach subscription now, not the scheduled event: no other code runs between the two
    -- walks, so the timers that appear are the ones start() made.
    local before = open_timers()
    vim.api.nvim_exec_autocmds("User", { group = "sidekick-ultra-watch-sessions", pattern = registry.ATTACH })
    local made = vim.tbl_filter(function(timer)
      return not before[timer]
    end, vim.tbl_keys(open_timers()))
    expect.equality(#made > 0, true)
    flush()
    registry.detach("herdr:claude1")
    flush()
    local still_open = open_timers()
    for _, timer in ipairs(made) do
      expect.equality(still_open[timer], nil)
    end
  end)

  it("leaves no buffer autocommands behind after the last detach", function()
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
    expect.equality(buffer_autocmds(), before)
  end)
end)
