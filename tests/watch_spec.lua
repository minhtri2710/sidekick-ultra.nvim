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
local new_fs_event = vim.uv.new_fs_event

---Stand in for the operating system's file events: each handle is a table, not a libuv handle, and `edit` delivers
---the event. The OS has no bound a spec can wait out, in either direction: its delivery (macOS FSEvents takes seconds
---under load) can also carry a write made before the handle started, and closing a real handle on macOS blocks the
---loop until FSEvents lets go of it (measured up to 363 ms under load), inside the wait of whatever flush follows.
---A held handle keeps what libuv enforces on 0.11 and 0.12: a second close raises, and a closed handle does not start.
---A real one still starts right after close and refuses from the next loop turn on; the held one refuses at once, which
---can only fail a watcher that restarts a handle it closed.
local function hold_fs_events()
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
      return 0
    end
    function held:close()
      if closed then
        error(("handle %s is already closing"):format(tostring(self)))
      end
      closed = true
      started[self] = nil
    end
    return held
  end
end

local function release_fs_events()
  vim.uv.new_fs_event = new_fs_event
  started = {}
  refused = {}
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

  it("closes a handle the OS refused to start, and watches the other directories", function()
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
    expect_no_reload(file_a)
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

  -- A real handle can still run its callback for a change made just before it was closed: seen on macOS in 10 of 20
  -- runs on 0.12.7 and 20 of 20 on 0.11.2. The event arrives after stop(), and must change nothing.
  it("ignores an event the OS delivers to a handle after the last detach closed it", function()
    open(file_a)
    registry.attach(fake.session("herdr", "claude"))
    flush()
    local late = vim.tbl_map(function(watcher)
      return watcher.callback
    end, vim.tbl_values(started))
    expect.equality(#late, 1)
    registry.detach("herdr:claude1")
    flush()
    vim.fn.writefile({ "late", "more" }, file_a)
    late[1](nil, vim.fs.basename(file_a), { change = true })
    flush()
    expect.equality(first_line(file_a), "one")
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
