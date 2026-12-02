local expect = MiniTest.expect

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
      "REX_SESSION",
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
