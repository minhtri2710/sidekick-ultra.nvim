local exec = require("sidekick-ultra.exec")

local expect = MiniTest.expect

describe("exec", function()
  it("returns code, stdout and stderr", function()
    local res = exec.run({ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" })
    expect.equality(res, { code = 3, stdout = "out\n", stderr = "err\n" })
  end)

  it("passes stdin", function()
    local res = exec.run({ "/bin/cat" }, { stdin = "hello" })
    expect.equality(res.stdout, "hello")
  end)

  it(
    "maps a non-zero exit to backend_error with its code and the first stderr line, as data and in the text",
    function()
      local res, err = exec.check({ "/bin/sh", "-c", "echo first >&2; echo second >&2; exit 4" })
      expect.equality(res, nil)
      expect.equality(
        { err.id, err.code, err.stderr, err.msg },
        { "backend_error", 4, "first", "/bin/sh exited with 4: first" }
      )
      _, err = exec.check({ "/bin/sh", "-c", "exit 4" })
      expect.equality({ err.code, err.stderr, err.msg }, { 4, "", "/bin/sh exited with 4" })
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
    local res = exec.run({ "/bin/sh", "-c", "echo " .. secret })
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

  it("maps a timeout to backend_error", function()
    local res, err = exec.run({ "/bin/sleep", "5" }, { timeout_ms = 100 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", "/bin/sleep timed out after 100 ms" })
  end)

  it("maps a timeout to backend_error when the child ignores SIGTERM and is killed with SIGKILL", function()
    local res, err = exec.run({ "/bin/sh", "-c", "trap '' TERM; exec /bin/sleep 5" }, { timeout_ms = 100 })
    expect.equality(res, nil)
    expect.equality(err.id, "backend_error")
  end)

  it("maps a timeout to backend_error when the child exits by itself on SIGTERM", function()
    -- Exit 0 from its own handler: no signal and no 124 tell it is a timeout, only the SIGTERM that was sent.
    local res, err = exec.run({ "/bin/sh", "-c", "trap 'exit 0' TERM; while :; do /bin/sleep 0.01; done" }, {
      timeout_ms = 100,
    })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", "/bin/sh timed out after 100 ms" })
  end)

  it("maps a timeout to backend_error when the child has exited but left its output open", function()
    -- sh is gone (and reaped) at the deadline, so nothing is signalled; the output is still not complete.
    local res, err = exec.run({ "/bin/sh", "-c", "/bin/sleep 2 & exit 0" }, { timeout_ms = 300 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", "/bin/sh timed out after 300 ms" })
  end)

  it("keeps a child's own exit 124 before the timeout as its result", function()
    local res = exec.run({ "/bin/sh", "-c", "exit 124" })
    expect.equality(res, { code = 124, stdout = "", stderr = "" })
    -- Late in its time too: only a SIGTERM the timer sent makes a timeout.
    res = exec.run({ "/bin/sh", "-c", "/bin/sleep 0.3; exit 124" }, { timeout_ms = 500 })
    expect.equality(res, { code = 124, stdout = "", stderr = "" })
  end)

  -- A reaped child's pid may already belong to another process: vim.system's wait() sends SIGKILL to it when the output
  -- is still open at its deadline (neovim 0.11.2 and 0.12.6), so exec never lets wait() run out.
  it("never signals a child that has exited, while what it left keeps the output open", function()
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
    local res, err = exec.run({ "/bin/sh", "-c", "/bin/sleep 3 & exit 0" }, { timeout_ms = 200 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg, late }, { "backend_error", "/bin/sh timed out after 200 ms", {} })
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
    local res, err = exec.run({ "/bin/sleep", "5" }, { timeout_ms = 3000 })
    expect.equality(res, nil)
    expect.equality({ err.id, err.msg }, { "backend_error", "/bin/sleep was interrupted" })
    expect.equality(obj:is_closing(), true)
  end)

  it("maps a missing executable to backend_error", function()
    local res, err = exec.run({ "/nonexistent/sku-binary" })
    expect.equality(res, nil)
    expect.equality(err.id, "backend_error")
  end)

  it("decodes JSON output", function()
    local data = exec.json({ "/bin/sh", "-c", [[echo '{"a":[1,2]}']] })
    expect.equality(data, { a = { 1, 2 } })
  end)

  it("maps invalid JSON and empty output to backend_error, and marks empty output", function()
    local _, err = exec.json({ "/bin/sh", "-c", "echo not-json" })
    expect.equality({ err.id, err.msg, err.empty }, { "backend_error", "/bin/sh printed invalid JSON", nil })
    _, err = exec.json({ "/bin/sh", "-c", "true" })
    expect.equality({ err.id, err.msg, err.empty }, { "backend_error", "/bin/sh printed invalid JSON", true })
    _, err = exec.json({ "/bin/sh", "-c", "echo '  '" })
    expect.equality(err.empty, true)
  end)

  it("maps a failing command to backend_error before decoding", function()
    local _, err = exec.json({ "/bin/sh", "-c", "echo '{}'; exit 2" })
    expect.equality({ err.id, err.code }, { "backend_error", 2 })
  end)
end)
