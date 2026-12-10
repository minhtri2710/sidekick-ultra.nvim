---Reload files the agent edits: watch the directories of the open file buffers from the first attach, and run
---`checktime` when anything in them changes while a session is attached. A detach closes no handle: on macOS each close
---blocks the loop while libuv rebuilds its FSEvents stream from the paths left. The handles stay open while no session
---is attached and their events are ignored; a handle closes when no open buffer needs its directory, attached or not,
---and every handle closes on setup(). Neovim frees what is left when it exits.
---The OS can report a change late or never (macOS FSEvents: up to 47 s late under load; libuv rebuilds its one stream per
---process on every handle start or close and loses what is written meanwhile), so while a session is attached the
---watcher also runs `checktime` after each handle it starts or closes, and every POLL_MS when a file changed since the
---last look. Only then: `checktime` runs FileChangedShell on every call for a buffer whose file is gone.
local registry = require("sidekick-ultra.registry")

local M = {}

local DEBOUNCE_MS = 100
---How often the watcher looks at its files while a session is attached, for changes no file event reported.
M.POLL_MS = 2000
local GROUP = "sidekick-ultra-watch"
local SUBSCRIPTION = "sidekick-ultra-watch-sessions"
local EVENTS = { "BufAdd", "BufDelete", "BufWipeout", "BufReadPost" }

---@class sidekick_ultra.WatchState
---@field handles table<string, uv.uv_fs_event_t> watched directory -> handle
---@field timers uv.uv_timer_t[] debounce timers
---@field checktime? fun() debounced `checktime`, set while running
---@field checktime_timer? uv.uv_timer_t the timer behind `checktime`
---@field poll? uv.uv_timer_t looks at the files every POLL_MS while attached
---@field looked? table<string, string|false> what the last look saw: file -> its mtime, mode and size, false when gone
---@field resync? fun() debounced `sync`, set while running
---@field running boolean the buffer autocommands and timers exist
---@field attached boolean a session is attached: events run `checktime`
local state = { handles = {}, timers = {}, running = false, attached = false }

---@param fn fun()
---@return fun() debounced
---@return uv.uv_timer_t timer
local function debounce(fn)
  local timer = assert(vim.uv.new_timer())
  table.insert(state.timers, timer)
  return function()
    timer:stop()
    timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(fn))
  end, timer
end

---The files of the loaded, listed file buffers, each with what `checktime` compares (mtime, mode) and its size, or false
---when it does not exist.
---@return table<string, string|false>
local function files()
  local found = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        local stat = vim.uv.fs_stat(name)
        found[name] = stat and ("%d.%d %d %d"):format(stat.mtime.sec, stat.mtime.nsec, stat.mode, stat.size) or false
      end
    end
  end
  return found
end

---@return table<string, true>
local function wanted()
  local dirs = {}
  for name, stat in pairs(files()) do
    if stat then
      dirs[vim.fs.dirname(name)] = true
    end
  end
  return dirs
end

---The periodic look: check every buffer when a file changed, appeared or went since the last look.
local function look()
  if not state.attached then
    return
  end
  local now = files()
  if not vim.deep_equal(now, state.looked) then
    state.looked = now
    state.checktime()
  end
end

---Close every handle and timer and remove the buffer autocommands. Safe to call when not running.
local function teardown()
  for _, timer in ipairs(state.timers) do
    timer:stop()
    timer:close()
  end
  for _, handle in pairs(state.handles) do
    handle:close()
  end
  state = { handles = {}, timers = {}, running = false, attached = false }
  -- Deleting a group that is gone raises.
  if vim.fn.exists("#" .. GROUP) == 1 then
    vim.api.nvim_del_augroup_by_name(GROUP)
  end
end

local function sync()
  if not state.running then
    return
  end
  local dirs = wanted()
  local changed = false
  for dir, handle in pairs(state.handles) do
    if not dirs[dir] then
      handle:close()
      state.handles[dir] = nil
      changed = true
    end
  end
  if not state.attached then
    -- Detached: only close. With nothing left to watch, stop following the buffers too.
    if next(state.handles) == nil then
      teardown()
    end
    return
  end
  for dir in pairs(dirs) do
    if not state.handles[dir] then
      local handle = vim.uv.new_fs_event()
      if
        handle
        and handle:start(dir, {}, function()
            if state.attached then
              state.checktime()
            end
          end)
          == 0
      then
        state.handles[dir] = handle
        changed = true
      elseif handle then
        handle:close()
      end
    end
  end
  -- A file can change before its directory is watched, and a start or close rebuilds libuv's FSEvents stream on macOS,
  -- losing what is written meanwhile in every watched directory; no event reports those changes.
  if changed then
    state.checktime()
  end
end

local function attach()
  if state.attached then
    return
  end
  if not state.running then
    state.running = true
    state.checktime, state.checktime_timer = debounce(function()
      vim.cmd("silent! checktime")
    end)
    state.resync = debounce(sync)
    state.poll = assert(vim.uv.new_timer())
    table.insert(state.timers, state.poll)
  end
  -- Made again on each attach: someone may have deleted it.
  local group = vim.api.nvim_create_augroup(GROUP, { clear = true })
  vim.api.nvim_create_autocmd(EVENTS, { group = group, callback = state.resync })
  state.attached = true
  sync()
  -- Events that came while detached were ignored: check every buffer once. The looks compare against what is on disk
  -- now; this check covers it.
  state.looked = files()
  state.checktime()
  state.poll:start(M.POLL_MS, M.POLL_MS, vim.schedule_wrap(look))
end

---Stop reacting to file events, keeping the handles. Safe to call when not attached.
local function detach()
  if not state.attached then
    return
  end
  state.attached = false
  state.poll:stop()
  -- A reload the last attached event scheduled would run detached.
  state.checktime_timer:stop()
  if next(state.handles) == nil then
    teardown()
  end
end

---Start from a stopped state and, when `enabled` (the `watch` option) is true, follow the attach and detach events:
---react to file changes while a session is attached.
---@param enabled boolean
function M.setup(enabled)
  teardown()
  local group = vim.api.nvim_create_augroup(SUBSCRIPTION, { clear = true })
  if not enabled then
    return
  end
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { registry.ATTACH, registry.DETACH },
    callback = function()
      if #registry.attached() > 0 then
        attach()
      else
        detach()
      end
    end,
  })
end

return M
