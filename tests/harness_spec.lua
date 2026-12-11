local expect = MiniTest.expect
local exec = require("sidekick-ultra.exec")
local HOST_WINDOWS = exec.WINDOWS

local root = vim.fs.dirname(vim.fs.dirname(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))))

local MUXES = require("sidekick-ultra.backends").names()

describe("test harness", function()
  it("makes a stub that is reached exit 97 and leave a marker in HOME", function()
    -- The run's own HOME carries the marker that fails the suite, so these deliberate calls use another one.
    local home = vim.fn.tempname()
    vim.fn.mkdir(home, "p")
    MiniTest.finally(function()
      vim.fn.delete(home, "rf")
    end)
    for _, name in ipairs(MUXES) do
      vim.fn.delete(home .. "/.sku-stub-reached")
      local res = require("sidekick-ultra.exec").run({ name, "anything" }, { env = { HOME = home } })
      expect.equality(res.code, 97)
      expect.equality(res.stderr:find("stub reached", 1, true) ~= nil, true)
      expect.equality(vim.uv.fs_stat(home .. "/.sku-stub-reached") ~= nil, true)
    end
    expect.equality(vim.uv.fs_stat(vim.env.HOME .. "/.sku-stub-reached"), nil)
  end)

  it("runs with the mux environment cleared", function()
    for _, var in ipairs({
      "HERDR_ENV",
      "HERDR_PANE_ID",
      "HERDR_TAB_ID",
      "HERDR_WORKSPACE_ID",
      "HERDR_SESSION",
      "HERDR_SOCKET_PATH",
      "HERDR_CLIENT_SOCKET_PATH",
      "HERDR_BIN_PATH",
      "HERDR_CONFIG_PATH",
      "REX_SERVER",
      "REX_BLOCK",
      "REX_BIN_DIR",
      "REX_CLIENT",
      "TERM_PROGRAM",
      "TMUX",
      "TMUX_PANE",
      "TMUX_TMPDIR",
      "ZELLIJ",
      "ZELLIJ_PANE_ID",
      "ZELLIJ_SESSION_NAME",
      "ZELLIJ_SOCKET_DIR",
    }) do
      expect.equality(vim.env[var], nil)
    end
  end)

  -- A killed suite (a lane stopped, the 300 s alarm) runs no finally, so a program a row started would outlive it. These
  -- rows run a copy of scripts/test with a stand-in suite that starts a program staying 10 s and writes "<suite pid>
  -- <program pid>". The program must be gone within the bound, well before its own 10 s. Until a process is reaped it
  -- still answers signal 0, hence the waits. Unix only: on Windows the suite's PATH has no git, which scripts/test.ps1
  -- runs; its job object shows in CI.
  if not HOST_WINDOWS then
    local STAYS = '  args = { "--headless", "--clean", "-n", "-i", "NONE", "-c", "sleep 10", "-c", "qa!" },'

    ---A copy of scripts/test in a fresh directory, running a stand-in suite made of `minit` (Lua lines).
    ---@param minit string[]
    ---@return string run
    local function stand_in(minit)
      local run = vim.fn.tempname()
      for _, sub in ipairs({ "scripts", "tests", ".tests" }) do
        vim.fn.mkdir(run .. "/" .. sub, "p")
      end
      expect.equality(vim.uv.fs_copyfile(root .. "/scripts/test", run .. "/scripts/test"), true)
      expect.equality(vim.uv.fs_symlink(root .. "/.tests/deps", run .. "/.tests/deps"), true)
      vim.fn.writefile(minit, run .. "/tests/minit.lua")
      return run
    end

    ---The pids the stand-in wrote, once it has.
    ---@param run string
    ---@return integer? suite, integer? program
    local function stays(run)
      local line = (vim.fn.filereadable(run .. "/stays") == 1 and vim.fn.readfile(run .. "/stays")[1]) or ""
      local suite, program = line:match("^(%d+) (%d+)$")
      return tonumber(suite), tonumber(program)
    end

    ---@param pids (integer?)[]
    ---@return boolean
    local function gone(pids)
      return (
        vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
          return vim.iter(pids):all(function(pid)
            return vim.uv.kill(pid, 0) ~= 0
          end)
        end, 10)
      )
    end

    it("leaves no program of a killed suite running", function()
      local run = stand_in({
        "local _, pid = vim.uv.spawn(vim.v.progpath, {",
        STAYS,
        "}, function() end)",
        'vim.fn.writefile({ vim.uv.os_getpid() .. " " .. pid }, vim.env.SKU_STAYS)',
        'vim.uv.kill(vim.uv.os_getpid(), "sigkill")',
      })
      local program
      MiniTest.finally(function()
        if program and vim.uv.kill(program, 0) == 0 then
          vim.uv.kill(program, "sigkill")
        end
        vim.fn.delete(run, "rf")
      end)
      local res = vim
        .system({ "sh", run .. "/scripts/test" }, {
          env = { NVIM = vim.v.progpath, SKU_STAYS = run .. "/stays" },
          text = true,
          timeout = 20000,
        })
        :wait()
      -- The stand-in really started the program, then died by its SIGKILL: 128 + 9.
      program = select(2, stays(run))
      expect.equality({ res.code, type(program) }, { 137, "number" })
      expect.equality(gone({ program }), true)
    end)

    -- A lane or a tool stops a command by signalling the process group it started it in (pi's killProcessTree sends
    -- SIGKILL to the group), so scripts/test may die with no chance to clean up. The suite's nvim, in a group of its
    -- own, and its program must go too, whatever signal it was: scripts/test ends by SIGKILL, or under TERM by the
    -- signal, 128 + 15. The stand-in suite waits once it has started its program.
    it("leaves no program running when the group that started the suite is signalled", function()
      for _, case in ipairs({ { "sigkill", { 0, 9 } }, { "sigterm", { 128 + 15, 0 } } }) do
        local sig, want = case[1], case[2]
        local run = stand_in({
          "local _, pid = vim.uv.spawn(vim.v.progpath, {",
          STAYS,
          "}, function() end)",
          'vim.fn.writefile({ vim.uv.os_getpid() .. " " .. pid }, vim.env.SKU_STAYS)',
          "vim.wait(20000)",
        })
        local env = vim.fn.environ()
        env.NVIM, env.SKU_STAYS = vim.v.progpath, run .. "/stays"
        local exited
        -- Detached: scripts/test starts a process group of its own, as a lane's or a tool's shell does.
        local handle, sh = vim.uv.spawn("/bin/sh", {
          args = { run .. "/scripts/test" },
          env = vim
            .iter(env)
            :map(function(k, v)
              return k .. "=" .. v
            end)
            :totable(),
          detached = true,
        }, function(code, signal)
          exited = { code, signal }
        end)
        local suite, program
        MiniTest.finally(function()
          for _, pid in ipairs({ program, suite }) do
            if vim.uv.kill(pid, 0) == 0 then
              vim.uv.kill(pid, "sigkill")
            end
          end
          if handle and not handle:is_closing() then
            if not exited then
              vim.uv.kill(-sh, "sigkill")
            end
            handle:close()
          end
          vim.fn.delete(run, "rf")
        end)
        expect.equality(type(sh), "number")
        vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
          suite, program = stays(run)
          return program ~= nil
        end, 10)
        expect.equality({ sig, type(suite), type(program) }, { sig, "number", "number" })
        expect.equality(vim.uv.kill(-sh, sig), 0)
        expect.equality({ sig, gone({ suite, program }) }, { sig, true })
        vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
          return exited ~= nil
        end, 10)
        expect.equality({ sig, exited }, { sig, want })
      end
    end)
  end

  it("aborts minit before any spec when the stubs are not first on PATH", function()
    local res = vim
      .system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", root .. "/tests/minit.lua" }, {
        env = { PATH = "/usr/bin:/bin" },
        text = true,
        timeout = 20000,
      })
      :wait()
    expect.equality(res.code, 2)
    expect.equality(res.stderr:find("refusing to run", 1, true) ~= nil, true)
  end)

  it("fails a run that collects no case", function()
    local res = vim
      .system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", root .. "/tests/minit.lua" }, {
        env = { SKU_SPEC = "sku-no-such-spec" },
        text = true,
        timeout = 20000,
      })
      :wait()
    expect.equality(res.code, 1)
    expect.equality(res.stderr:find("collected no case", 1, true) ~= nil, true)
  end)
end)
