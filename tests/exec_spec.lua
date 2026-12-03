local exec = require("sidekick-ultra.exec")

local expect = MiniTest.expect

local CHILD = vim.fs.dirname(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))) .. "/helpers/child.lua"
local NVIM = vim.v.progpath

---The argv of tests/helpers/child.lua run by this nvim, so every platform runs the same child.
local function child(...)
  return { NVIM, "--clean", "--headless", "-l", CHILD, ... }
end

describe("exec", function()
  it("returns code, stdout and stderr", function()
    local res = exec.run(child("exit", "3", "out", "err"))
    expect.equality(res, { code = 3, stdout = "out\n", stderr = "err\n" })
  end)

  it("passes stdin", function()
    local res = exec.run(child("cat"), { stdin = "hello" })
    expect.equality(res.stdout, "hello")
  end)

  it(
    "maps a non-zero exit to backend_error with its code and the first stderr line, as data and in the text",
    function()
      local res, err = exec.check(child("exit", "4", "", "first", "second"))
      expect.equality(res, nil)
      expect.equality(
        { err.id, err.code, err.stderr, err.msg },
        { "backend_error", 4, "first", NVIM .. " exited with 4: first" }
      )
      _, err = exec.check(child("exit", "4", ""))
      expect.equality({ err.code, err.stderr, err.msg }, { 4, "", NVIM .. " exited with 4" })
      _, err = exec.check({ "/nonexistent/sku-binary" })
      expect.equality({ err.code, err.stderr }, { nil, nil })
    end
  )

  it("words a failed result under the head a caller gives it", function()
    local res = { code = 3, stdout = "x", stderr = "boom\nmore\n" }
    local err = exec.result_error({ "tool" }, res, "tool broke")
    expect.equality({ err.id, err.code, err.stderr, err.msg }, { "backend_error", 3, "boom", "tool broke: boom" })
  end)

  it("decodes JSON text, turning null into nil, and says when the text is not JSON", function()
    expect.equality({ exec.decode('{"a":null,"b":[1]}') }, { true, { b = { 1 } } })
    expect.equality((exec.decode("null")), true)
    expect.equality((exec.decode("not json")), false)
    expect.equality((exec.decode("")), false)
  end)

  describe("env_prefix", function()
    local windows = exec.WINDOWS
    after_each(function()
      exec.WINDOWS = windows
    end)

    it("words variables as K=V with the keys sorted, and puts them in front of a command after /usr/bin/env", function()
      exec.WINDOWS = false
      local vars = { SKU_B = "2", SKU_A = "a=1" }
      expect.equality(exec.env_pairs(vars), { "SKU_A=a=1", "SKU_B=2" })
      expect.equality(exec.env_pairs({}), {})
      expect.equality(exec.env_prefix(vars, "mine"), { "/usr/bin/env", "SKU_A=a=1", "SKU_B=2" })
      expect.equality(exec.env_prefix({}, "mine"), {})
    end)

    -- Windows has no /usr/bin/env (ENOENT on windows-latest, PR #57).
    it("is a backend_error naming the tool for a non-empty env on Windows, and nothing for an empty one", function()
      exec.WINDOWS = true
      local words, err = exec.env_prefix({ SKU_A = "1" }, "mine")
      expect.equality({ words, err.id, err.msg:find("tool mine", 1, true) ~= nil }, { nil, "backend_error", true })
      expect.equality({ exec.env_prefix({}, "mine") }, { {} })
    end)
  end)

  it("keeps no output: no module holds what a command or a process line printed", function()
    local secret = require("tests.helpers.backend").SECRET
    -- Every backend and proc are loaded, so the scan below sees them in a narrowed run too.
    for _, name in ipairs(require("sidekick-ultra.backends").names()) do
      require("sidekick-ultra.backends." .. name)
    end
    local res = exec.run(child("exit", "0", secret))
    expect.equality(res.stdout, secret .. "\n")
    -- A `ps` line with the secret goes through proc, which parses it.
    local orig = exec.run
    MiniTest.finally(function()
      exec.run = orig
    end)
    exec.run = function()
      return { code = 0, stdout = "node /x/bin/pi --api-key " .. secret .. "\n", stderr = "" }
    end
    local pi = {
      is_proc = function()
        return false
      end,
    }
    require("sidekick-ultra.proc").tool_of({ pi = pi }, 1, { "node" })
    for name, mod in pairs(package.loaded) do
      if type(name) == "string" and name:find("^sidekick%-ultra") then
        expect.equality({ name, vim.inspect(mod):find(secret, 1, true) }, { name, nil })
      end
    end
    expect.equality(vim.fn.execute("messages"):find(secret, 1, true), nil)
  end)

  it("maps a timeout to backend_error when the child exits by itself on SIGTERM", function()
    -- nvim exits 1 from its own handler ("Caught deadly signal"): no signal and no 124 tell it is a timeout, only the
    -- SIGTERM that was sent. 500 ms, so the handler is in place. Windows has no handler: TerminateProcess ends it.
    local res, err = exec.run(child("wait"), { timeout_ms = 500 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", NVIM .. " timed out after 500 ms" })
  end)

  it("maps a timeout to backend_error when the child ignores SIGTERM and is killed with SIGKILL", function()
    -- The child dies by a signal (SIGKILL, or SIGTERM before nvim's handler is in place), not by an exit code.
    local res, err = exec.run(child("block"), { timeout_ms = 100 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", NVIM .. " timed out after 100 ms" })
  end)

  -- A reaped child's pid may already belong to another process: vim.system's wait() sends SIGKILL to it when the output
  -- is still open at its deadline (neovim 0.11.2 and 0.12.6), so exec never lets wait() run out.
  it(
    "maps a timeout to backend_error, and signals nothing, when the child has exited but left its output open",
    function()
      local system, grace = vim.system, exec.KILL_GRACE_MS
      local late = {}
      MiniTest.finally(function()
        vim.system, exec.KILL_GRACE_MS = system, grace
      end)
      exec.KILL_GRACE_MS = 200
      vim.system = function(...)
        local obj = system(...)
        local kill = obj.kill
        obj.kill = function(self, signal)
          if self:is_closing() then
            table.insert(late, signal)
          end
          return kill(self, signal)
        end
        return obj
      end
      -- The child is gone (and reaped) at the deadline; what it left holds the output open for 2 s.
      local res, err = exec.run(child("orphan"), { timeout_ms = 300 })
      expect.equality(res, nil)
      expect.equality({ err.id, err.msg, late }, { "backend_error", NVIM .. " timed out after 300 ms", {} })
    end
  )

  it("keeps a child's own exit 124 before the timeout as its result", function()
    local res = exec.run(child("exit", "124", ""))
    expect.equality(res, { code = 124, stdout = "", stderr = "" })
    -- Late in its time too: only a SIGTERM the timer sent makes a timeout.
    res = exec.run(child("late", "1000", "124"), { timeout_ms = 2000 })
    expect.equality(res, { code = 124, stdout = "", stderr = "" })
  end)

  it("kills the child and reports an interrupt (Ctrl-C) during the wait, not a result", function()
    local wait, system = vim.wait, vim.system
    local obj
    MiniTest.finally(function()
      vim.wait, vim.system = wait, system
    end)
    vim.system = function(...)
      obj = system(...)
      return obj
    end
    vim.wait = function()
      vim.wait = wait
      return false, -2
    end
    local res, err = exec.run(child("wait"), { timeout_ms = 3000 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", NVIM .. " was interrupted" })
    expect.equality(obj:is_closing(), true)
  end)

  it("maps a missing executable to backend_error", function()
    local res, err = exec.run({ "/nonexistent/sku-binary" })
    expect.equality(res, nil)
    expect.equality(err.id, "backend_error")
  end)

  it("decodes JSON output", function()
    local data = exec.json(child("exit", "0", '{"a":[1,2]}'))
    expect.equality(data, { a = { 1, 2 } })
  end)

  it("maps invalid JSON and empty output to backend_error, and marks empty output", function()
    local _, err = exec.json(child("exit", "0", "not-json"))
    expect.equality({ err.id, err.msg, err.empty }, { "backend_error", NVIM .. " printed invalid JSON", nil })
    _, err = exec.json(child("exit", "0", ""))
    expect.equality({ err.id, err.msg, err.empty }, { "backend_error", NVIM .. " printed invalid JSON", true })
    _, err = exec.json(child("exit", "0", "  "))
    expect.equality(err.empty, true)
  end)

  it("maps a failing command to backend_error before decoding", function()
    local _, err = exec.json(child("exit", "2", "{}"))
    expect.equality({ err.id, err.code }, { "backend_error", 2 })
  end)
end)
