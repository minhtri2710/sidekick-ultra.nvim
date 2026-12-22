local exec = require("sidekick-ultra.exec")
local expect = MiniTest.expect
local readme = require("tests.helpers.readme")
local tools = require("sidekick-ultra.tools")

describe("tools", function()
  before_each(function()
    tools.setup()
  end)
  after_each(function()
    tools.setup()
  end)

  ---@param name string
  ---@param cmd string
  local function matches(name, cmd)
    return tools.get(name).is_proc({ pid = 1, cmd = cmd })
  end

  describe("built-ins", function()
    -- The README's list is what users override or turn off in setup(), so it is read, not copied here.
    it("has the tools the README lists", function()
      local names = vim.tbl_keys(tools.all())
      table.sort(names)
      expect.equality(names, readme.names("^Built%-in tools: "))
      expect.equality(
        vim.tbl_map(function(t)
          return t.name
        end, tools.list()),
        names
      )
    end)

    it("carries cmd, url, env, location style and mux_focus", function()
      expect.equality(tools.get("copilot").cmd, { "copilot", "--banner" })
      expect.equality(tools.get("amazon_q").cmd, { "q" })
      expect.equality(tools.get("cursor").cmd, { "cursor-agent" })
      expect.equality(tools.get("claude").url, "https://github.com/anthropics/claude-code")
      expect.equality(tools.get("opencode").env, { OPENCODE_THEME = "system" })
      expect.equality(tools.get("claude").location, "claude")
      expect.equality(tools.get("gemini").location, "escaped")
      expect.equality(tools.get("qwen").location, "escaped")
      expect.equality(tools.get("codex").location, "plain")
      expect.equality(tools.get("qwen").mux_focus, true)
      expect.equality(tools.get("claude").mux_focus, false)
    end)
  end)

  describe("process match", function()
    local windows
    before_each(function()
      -- A name matches differently on Windows: a row sets exec.WINDOWS to take Windows's rule.
      windows, exec.WINDOWS = exec.WINDOWS, false
    end)
    after_each(function()
      exec.WINDOWS = windows
    end)

    -- A send goes to whatever runs in the pane once it passes this test, so a near name is a different program.
    it("matches the whole program name, not a word of it", function()
      expect.equality(matches("claude", "claude"), true)
      expect.equality(matches("claude", "claude-helper"), false)
      expect.equality(matches("claude", "my-claude"), false)
      expect.equality(matches("claude", "claude.sh"), false)
      expect.equality(matches("claude", "claudex"), false)
      expect.equality(matches("claude", "Claude"), false)
      expect.equality(matches("claude", "node"), false)
      expect.equality(matches("pi", "pip"), false)
      expect.equality(matches("cursor", "cursor-agent"), true)
      expect.equality(matches("cursor", "cursor"), false)
      expect.equality(matches("gemini", "gemini-cli"), false)
    end)

    it("launches Rovo CLI and matches either of its program names", function()
      expect.equality(tools.get("rovo").cmd, { "rovo" })
      expect.equality(matches("rovo", "rovo"), true)
      expect.equality(matches("rovo", "atlassian_cli_rovodev"), true)
      expect.equality(matches("rovo", "acli"), false)
      expect.equality(matches("rovo", "rovo-helper"), false)
      expect.equality(matches("rovo", "atlassian_cli_rovodev.exe"), false)
      exec.WINDOWS = true
      expect.equality(matches("rovo", "ROVO.EXE"), true)
      expect.equality(matches("rovo", "atlassian_cli_rovodev.exe"), true)
    end)

    -- On Windows an executable extension names the same program; elsewhere it is part of the name.
    -- Windows names ignore case: Claude.exe is claude, and a shim MyTool.cmd runs mytool (herdr lowercases it).
    it("drops an executable extension and ignores case, on either side, on Windows only", function()
      for _, on in ipairs({ true, false }) do
        exec.WINDOWS = on
        tools.setup({ review = { cmd = { "review.cmd" } }, mine = { cmd = { "MyTool.cmd" } } })
        expect.equality({
          on,
          matches("claude", "claude.exe"),
          matches("claude", "claude.CMD"),
          matches("claude", "claude.bat"),
          matches("claude", "claude-helper.cmd"),
          matches("claude", "claude.exe.exe"),
          matches("review", "review.cmd"),
          matches("review", "review.exe"),
          matches("review", "review"),
          matches("claude", "Claude.exe"),
          matches("claude", "CLAUDE"),
          matches("mine", "mytool"),
          matches("mine", "MYTOOL.EXE"),
          matches("mine", "MyTool.cmd"),
        }, { on, on, on, on, false, false, true, on, on, on, on, on, on, true })
      end
    end)

    it("takes a name with punctuation literally", function()
      tools.setup({ cpp = { cmd = { "/usr/bin/c++" } }, dot = { cmd = { ".tool" } } })
      expect.equality(matches("cpp", "c++"), true)
      expect.equality(matches("cpp", "c++-cli"), false)
      expect.equality(matches("cpp", "cxx"), false)
      expect.equality(matches("dot", ".tool"), true)
      expect.equality(matches("dot", "x.tool"), false)
    end)

    it("matches nothing for a command whose basename is empty", function()
      tools.setup({ root = { cmd = { "/" } } })
      expect.equality(matches("root", "claude"), false)
      expect.equality(matches("root", ""), false)
    end)

    it("matches amazon_q on qchat, not q", function()
      expect.equality(matches("amazon_q", "qchat"), true)
      expect.equality(matches("amazon_q", "q"), false)
      expect.equality(matches("amazon_q", "qchat-helper"), false)
    end)

    it("does not take the copilot language server for copilot", function()
      expect.equality(matches("copilot", "copilot"), true)
      expect.equality(matches("copilot", "copilot-language-server"), false)
    end)
  end)

  describe("setup", function()
    it("merges a user entry field by field, and a user env replaces the built-in's whole", function()
      tools.setup({ claude = { cmd = { "claude", "--x" }, env = { A = "1" } }, opencode = { env = { B = "2" } } })
      expect.equality(tools.get("claude").cmd, { "claude", "--x" })
      expect.equality(tools.get("claude").url, "https://github.com/anthropics/claude-code")
      expect.equality(tools.get("claude").location, "claude")
      expect.equality(tools.get("claude").env, { A = "1" })
      expect.equality(tools.get("opencode").env, { B = "2" })
      expect.equality(matches("claude", "claude"), true)
      -- What the Windows env error asks for: it clears opencode's OPENCODE_THEME.
      tools.setup({ opencode = { env = {} } })
      expect.equality(tools.get("opencode").env, {})
    end)

    it("keeps a built-in's own program as its match when cmd is overridden", function()
      tools.setup({ claude = { cmd = { "/opt/bin/wrapper", "--x" } }, mine = { cmd = { "/opt/bin/wrapper" } } })
      expect.equality(tools.get("claude").cmd, { "/opt/bin/wrapper", "--x" })
      expect.equality(matches("claude", "claude"), true)
      expect.equality(matches("claude", "wrapper"), false)
      expect.equality(matches("mine", "wrapper"), true)
    end)

    it("removes a tool with false", function()
      tools.setup({ aider = false })
      expect.equality(tools.get("aider"), nil)
    end)

    it("adds a tool whose default match is its command basename", function()
      tools.setup({ mine = { cmd = { "/opt/bin/my.tool", "--a" } } })
      local tool = tools.get("mine")
      expect.equality(tool.name, "mine")
      expect.equality(tool.location, "plain")
      expect.equality(tool.mux_focus, false)
      expect.equality(tool.env, {})
      expect.equality(matches("mine", "my.tool"), true)
      expect.equality(matches("mine", "myXtool"), false)
    end)

    it("takes is_proc as a Vim regex or a function", function()
      tools.setup({
        claude = { is_proc = "foo\\d" },
        mine = {
          cmd = { "mine" },
          is_proc = function(proc)
            return proc.pid == 42
          end,
        },
      })
      expect.equality(matches("claude", "foo1"), true)
      expect.equality(matches("claude", "claude"), false)
      expect.equality(tools.get("mine").is_proc({ pid = 42, cmd = "x" }), true)
      expect.equality(tools.get("mine").is_proc({ pid = 1, cmd = "mine" }), false)
    end)

    it("setup() with nothing restores the built-ins", function()
      tools.setup({ aider = false, extra = { cmd = { "extra" } } })
      tools.setup()
      expect.equality(tools.get("aider").name, "aider")
      expect.equality(tools.get("extra"), nil)
    end)
  end)

  describe("check", function()
    it("accepts a built-in entry without cmd, false, and a complete new tool", function()
      expect.equality(tools.check("claude", { env = { A = "1" } }), nil)
      expect.equality(tools.check("claude", false), nil)
      expect.equality(tools.check("mine", { cmd = { "mine" }, is_proc = "\\<mine\\>", location = "claude" }), nil)
    end)

    it("names the path and what was expected", function()
      expect.equality(tools.check("mine", {}), {
        path = "tools.mine.cmd",
        expected = "non-empty list of strings (required for a new tool)",
      })
      expect.equality(tools.check("claude", { mux_focus = "yes" }), {
        path = "tools.claude.mux_focus",
        expected = "boolean",
        got = "yes",
      })
      expect.equality(tools.check("claude", { location = "md" }), {
        path = "tools.claude.location",
        expected = "one of: plain, claude, escaped",
        got = "md",
      })
      expect.equality(tools.check("claude", { is_proc = "\\(" }), {
        path = "tools.claude.is_proc",
        expected = "valid Vim regex",
        got = "\\(",
      })
    end)

    it("lists the allowed fields for an unknown key", function()
      expect.equality(tools.check("claude", { nope = "x" }), {
        path = "tools.claude.nope",
        allowed = { "cmd", "env", "is_proc", "location", "mux_focus", "url" },
      })
    end)
  end)

  describe("installed", function()
    it("checks that cmd[1] is executable", function()
      -- A bare name is looked up on PATH, where the suite puts the stubs.
      expect.equality(tools.installed({ cmd = { "herdr" } }), true)
      expect.equality(tools.installed({ cmd = { "sku-no-such-binary" } }), false)
    end)
  end)
end)
