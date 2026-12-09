local expect = MiniTest.expect

local root = vim.fs.dirname(vim.fs.dirname(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))))

describe("scripts/nvim-floor", function()
  -- scripts/nvim-floor is a sh script, and Windows runs the suite without sh: these rows are not registered there.
  if require("sidekick-ultra.exec").WINDOWS then
    return
  end

  local dir

  ---A copy of the script (with the health.lua it reads) run with PATH holding only `tools`, `uname` answering
  ---`system` and `machine`, and a curl that fails and leaves a mark: no row reaches the network.
  ---@param system string
  ---@param machine string
  ---@param tools string[] commands linked in from this host
  ---@param stubs? string[] commands present as stubs that fail if run
  ---@return vim.SystemCompleted result
  ---@return boolean curl_reached
  local function floor(system, machine, tools, stubs)
    dir = vim.fn.tempname()
    for _, sub in ipairs({ "/bin", "/tree/scripts", "/tree/lua/sidekick-ultra" }) do
      vim.fn.mkdir(dir .. sub, "p")
    end
    vim.uv.fs_copyfile(root .. "/scripts/nvim-floor", dir .. "/tree/scripts/nvim-floor")
    vim.uv.fs_copyfile(root .. "/lua/sidekick-ultra/health.lua", dir .. "/tree/lua/sidekick-ultra/health.lua")
    for _, tool in ipairs(tools) do
      local path = vim.fn.exepath(tool)
      assert(path ~= "", tool .. " is not on this host's PATH")
      vim.uv.fs_symlink(path, dir .. "/bin/" .. tool)
    end
    local function stub(name, body)
      vim.fn.writefile({ "#!/bin/sh", body }, dir .. "/bin/" .. name)
      vim.uv.fs_chmod(dir .. "/bin/" .. name, 493)
    end
    stub("uname", ('case "$1" in -s) echo %s ;; -m) echo %s ;; esac'):format(system, machine))
    stub("curl", ('%s "%s/curl-reached"; exit 22'):format(vim.fn.exepath("touch"), dir))
    for _, name in ipairs(stubs or {}) do
      stub(name, "exit 99")
    end
    -- env -i sets the whole environment: Neovim 0.11's vim.system drops an env PATH under clear_env.
    local res = vim
      .system({ "/usr/bin/env", "-i", "PATH=" .. dir .. "/bin", "/bin/sh", dir .. "/tree/scripts/nvim-floor" })
      :wait()
    return res, vim.uv.fs_stat(dir .. "/curl-reached") ~= nil
  end

  after_each(function()
    vim.fn.delete(dir, "rf")
  end)

  it("names the commands a fetch lacks before it fetches", function()
    -- Neither shasum nor sha256sum: the check falls back to naming sha256sum, as Fedora has no shasum.
    local res, curl = floor("Linux", "x86_64", { "sed", "dirname" }, { "perl" })
    expect.equality({ res.code, curl }, { 1, false })
    expect.equality(res.stderr:match("not on PATH:([^\n]*)"), " tar sha256sum")
  end)

  it("names a missing cygpath on Windows, with every other missing command, before it fetches", function()
    local res, curl = floor("MINGW64_NT-10.0-26100", "x86_64", { "sed", "dirname" }, { "shasum" })
    expect.equality({ res.code, curl }, { 1, false })
    expect.equality(res.stderr:match("not on PATH:([^\n]*)"), " perl cygpath")
  end)

  it("fetches once every command is there", function()
    local res, curl = floor(
      "Linux",
      "x86_64",
      { "sed", "dirname", "mkdir", "mktemp", "rm" },
      { "perl", "shasum", "tar" }
    )
    expect.equality({ res.code ~= 0, curl }, { true, true })
  end)
end)
