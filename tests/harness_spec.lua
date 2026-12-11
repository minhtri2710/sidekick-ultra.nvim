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

  -- A killed suite (a lane stopped, the 300 s alarm) runs no finally, so a program a row started would outlive it. A
  -- stand-in suite, run by a copy of scripts/test, starts a program that stays 10 s, then kills itself. The program must
  -- be gone within the bound, well before its own 10 s. Until its exit is reaped it still answers signal 0, hence the
  -- wait. Unix only: on Windows the suite's PATH has no git, which scripts/test.ps1 runs; its job object shows in CI.
  if not HOST_WINDOWS then
    it("leaves no program of a killed suite running", function()
      local run = vim.fn.tempname()
      local pid
      MiniTest.finally(function()
        if pid and vim.uv.kill(pid, 0) == 0 then
          vim.uv.kill(pid, "sigkill")
        end
        vim.fn.delete(run, "rf")
      end)
      for _, sub in ipairs({ "scripts", "tests", ".tests" }) do
        vim.fn.mkdir(run .. "/" .. sub, "p")
      end
      expect.equality(vim.uv.fs_copyfile(root .. "/scripts/test", run .. "/scripts/test"), true)
      expect.equality(vim.uv.fs_symlink(root .. "/.tests/deps", run .. "/.tests/deps"), true)
      vim.fn.writefile({
        "local _, pid = vim.uv.spawn(vim.v.progpath, {",
        '  args = { "--headless", "--clean", "-n", "-i", "NONE", "-c", "sleep 10", "-c", "qa!" },',
        "}, function() end)",
        "vim.fn.writefile({ tostring(pid) }, vim.env.SKU_STAYS)",
        'vim.uv.kill(vim.uv.os_getpid(), "sigkill")',
      }, run .. "/tests/minit.lua")
      local res = vim
        .system({ "sh", run .. "/scripts/test" }, {
          env = { NVIM = vim.v.progpath, SKU_STAYS = run .. "/stays" },
          text = true,
          timeout = 20000,
        })
        :wait()
      -- The stand-in really started the program, then died by its SIGKILL: 128 + 9.
      pid = tonumber(vim.fn.readfile(run .. "/stays")[1])
      expect.equality({ res.code, type(pid) }, { 137, "number" })
      expect.equality(
        vim.wait(exec.DEFAULT_TIMEOUT_MS, function()
          return vim.uv.kill(pid, 0) ~= 0
        end, 10),
        true
      )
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
