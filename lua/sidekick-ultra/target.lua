---Choosing the session an action acts on: states (sessions and not-started tools), filters, sort order, the picker,
---the "with target" rule, and attaching or starting a chosen state. It never focuses: `actions` decides that.
local errors = require("sidekick-ultra.errors")
local registry = require("sidekick-ultra.registry")
local tools = require("sidekick-ultra.tools")

local M = {}

---One row of the listing: a running session, or a configured tool without one.
---@class sidekick_ultra.State
---@field name string tool name
---@field tool sidekick_ultra.Tool
---@field session? sidekick_ultra.Session
---@field installed boolean
---@field started boolean
---@field attached boolean
---@field cwd boolean the session runs in nvim's cwd (always true for a not-started tool)
---@field backend? string

---The state of a session: what an action acts on.
---@class sidekick_ultra.Target: sidekick_ultra.State
---@field session sidekick_ultra.Session

---All fields optional; they combine with AND.
---@class sidekick_ultra.Filter
---@field name? string tool name
---@field session? string session id
---@field attached? boolean
---@field started? boolean
---@field installed? boolean
---@field cwd? boolean
---@field backend? string

---@param path string
---@return string
local function normalize(path)
  return (vim.fs.normalize(path):gsub("(.)/+$", "%1"))
end

---@param session sidekick_ultra.Session
---@param attached boolean
---@return sidekick_ultra.Target
local function session_state(session, attached)
  return {
    name = session.tool,
    tool = tools.get(session.tool),
    session = session,
    installed = true,
    started = true,
    attached = attached,
    cwd = normalize(session.cwd) == normalize(vim.fn.getcwd()),
    backend = session.backend,
  }
end

---@param tool sidekick_ultra.Tool
---@return sidekick_ultra.State
local function tool_state(tool)
  return {
    name = tool.name,
    tool = tool,
    installed = tools.installed(tool),
    started = false,
    attached = false,
    cwd = true,
  }
end

---@param state sidekick_ultra.State
---@param filter? sidekick_ultra.Filter
---@return boolean
local function matches(state, filter)
  filter = filter or {}
  if filter.name ~= nil and filter.name ~= state.name then
    return false
  end
  if filter.session ~= nil and (not state.session or state.session.id ~= filter.session) then
    return false
  end
  if filter.backend ~= nil and filter.backend ~= state.backend then
    return false
  end
  for _, key in ipairs({ "attached", "started", "installed", "cwd" }) do
    if filter[key] ~= nil and filter[key] ~= state[key] then
      return false
    end
  end
  return true
end

---Installed first, then states without a session or in nvim's cwd, then started, then tool name, then id.
---@param states sidekick_ultra.State[]
---@return sidekick_ultra.State[]
local function sort(states)
  local function rank(state)
    return {
      state.installed and 0 or 1,
      state.cwd and 0 or 1,
      state.started and 0 or 1,
      state.name,
      state.session and state.session.id or "",
    }
  end
  table.sort(states, function(a, b)
    local ra, rb = rank(a), rank(b)
    for i = 1, #ra do
      if ra[i] ~= rb[i] then
        return ra[i] < rb[i]
      end
    end
    return false
  end)
  return states
end

---Discover sessions once and list them with every configured tool, filtered and sorted.
---@param filter? sidekick_ultra.Filter
---@return sidekick_ultra.State[]
function M.states(filter)
  local sessions = registry.discover()
  local attached = {}
  for _, session in ipairs(registry.attached()) do
    attached[session.id] = true
  end
  local ret = {}
  local function add(state)
    if matches(state, filter) then
      table.insert(ret, state)
    end
  end
  for _, session in ipairs(sessions) do
    add(session_state(session, attached[session.id] == true))
  end
  for _, tool in ipairs(tools.list()) do
    add(tool_state(tool))
  end
  return sort(ret)
end

---@param filter? sidekick_ultra.Filter
---@return sidekick_ultra.State[]
local function attached_states(filter)
  registry.check()
  local ret = {}
  for _, session in ipairs(registry.attached()) do
    local state = session_state(session, true)
    if matches(state, filter) then
      table.insert(ret, state)
    end
  end
  return sort(ret)
end

---@param state sidekick_ultra.State
---@return string
local function label(state)
  local icon = state.attached and "◉" or state.started and "●" or state.installed and "○" or "✗"
  local text = icon .. " " .. state.name
  if state.session then
    text = ("%s [%s] %s"):format(text, state.session.backend, vim.fn.fnamemodify(state.session.cwd, ":~"))
  end
  return text
end

---Pick one of `states` with `vim.ui.select`. With `opts.auto` and exactly one state it is chosen directly; with none
---the `no_match` warning is shown. Cancelling does nothing.
---@param states sidekick_ultra.State[]
---@param opts? { auto?: boolean }
---@param cb fun(state: sidekick_ultra.State)
function M.pick(states, opts, cb)
  if #states == 0 then
    errors.notify(errors.new("no_match", "no matching tool or session"))
    return
  end
  if #states == 1 and opts and opts.auto then
    cb(states[1])
    return
  end
  vim.ui.select(states, { prompt = "sidekick-ultra", format_item = label }, function(choice)
    if choice then
      cb(choice)
    end
  end)
end

local function no_match()
  errors.notify(errors.new("no_match", "no attached session matches"))
end

---Whether `id` is an attached session.
---@param id string
---@return boolean
local function is_attached(id)
  for _, session in ipairs(registry.attached()) do
    if session.id == id then
      return true
    end
  end
  return false
end

---A state a picker returned some time after it was listed, as it is now: a `setup` that ran while the picker was open
---can have removed the session's backend or the tool. Needs the session's backend registered and the tool configured.
---Reports the reason when it fails.
---@param state sidekick_ultra.State
---@return sidekick_ultra.State? fresh `state` with the tool's current spec
local function refreshed(state)
  local session = state.session
  if session and not registry.backend(session.backend) then
    errors.notify(errors.new("backend_error", "backend not registered: " .. session.backend))
    return nil
  end
  local tool = tools.get(state.name)
  if not tool then
    errors.notify(errors.new("no_match", "tool no longer configured: " .. state.name))
    return nil
  end
  return session and session_state(session, state.attached) or tool_state(tool)
end

---The check every callback runs that acts on a picked attached session without attaching it: `refreshed`, and the
---session must still be attached, as a `setup` that ran while the picker was open detaches them. Reports the reason
---when it fails.
---@param state sidekick_ultra.State an attached session's state
---@return sidekick_ultra.Target? current nil when `state` is no longer current
function M.current(state)
  local fresh = refreshed(state)
  if fresh and not is_attached(state.session.id) then
    no_match()
    return nil
  end
  -- `state` has a session, so `refreshed` returns its session state.
  return fresh --[[@as sidekick_ultra.Target?]]
end

---Attach the chosen state, starting its tool first when it has no session. A state that is not `refreshed` is refused
---with a notification; one that was attached and has been detached since is attached again. A missing tool is
---`not_installed` (its url is opened when it has one).
---@param state sidekick_ultra.State
---@return sidekick_ultra.Session? session
---@return boolean? started the session was started by this call
function M.attach_state(state)
  local current = refreshed(state)
  if not current then
    return nil
  end
  if not current.installed then
    errors.notify(errors.new("not_installed", current.name .. " is not installed"))
    if current.tool.url then
      local obj, err = vim.ui.open(current.tool.url)
      if obj then
        errors.info("Opened " .. current.tool.url)
      else
        errors.message(vim.log.levels.WARN, ("Could not open %s: %s"):format(current.tool.url, tostring(err)))
      end
    end
    return nil
  end
  local session, started = current.session, false
  if not session then
    local err
    session, err = registry.start(current.tool)
    if not session then
      ---@cast err -nil
      errors.notify(err)
      return nil
    end
    started = true
  end
  if registry.attach(session) then
    errors.info("Attached to " .. session.tool)
  end
  return session, started
end

---Pick one of the attached `matching` states (the only one without UI) and pass its current state to `cb`.
---@param matching sidekick_ultra.State[]
---@param cb fun(state: sidekick_ultra.Target)
local function pick_attached(matching, cb)
  M.pick(matching, { auto = true }, function(state)
    local current = M.current(state)
    if current then
      cb(current)
    end
  end)
end

---Resolve the one state an action acts on and pass it to `cb`: the attached match (the one chosen among several),
---or with no attached match a pick over every matching state, attached and started here.
---`cb` also gets `started`: true when this call started the tool of the state it passes.
---@param filter? sidekick_ultra.Filter
---@param cb fun(state: sidekick_ultra.Target, started?: boolean)
function M.with_target(filter, cb)
  local matching = attached_states(filter)
  if #matching > 0 then
    pick_attached(matching, cb)
    return
  end
  M.pick(M.states(filter), { auto = true }, function(state)
    local session, started = M.attach_state(state)
    if session then
      cb(session_state(session, true), started)
    end
  end)
end

---Pass the attached states that match `filter` to `cb`: every one, or with `opts.one` the one chosen among them.
---@param filter? sidekick_ultra.Filter
---@param opts { one?: boolean }
---@param cb fun(state: sidekick_ultra.State)
function M.with_attached(filter, opts, cb)
  local matching = attached_states(filter)
  if #matching == 0 then
    no_match()
  elseif opts.one then
    pick_attached(matching, cb)
  else
    for _, state in ipairs(matching) do
      cb(state)
    end
  end
end

return M
