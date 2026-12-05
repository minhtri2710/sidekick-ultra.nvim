local errors = require("sidekick-ultra.errors")
local notify = require("tests.helpers.notify")

local expect = MiniTest.expect

describe("errors", function()
  local cap
  before_each(function()
    cap = notify.capture()
  end)
  after_each(function()
    cap.restore()
  end)

  -- The README's list is the user contract (notifiers filter on these ids), so it is read, not copied here.
  it("knows exactly the ids the README documents", function()
    local root = vim.fs.dirname(vim.fs.dirname(vim.uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))))
    local line = vim.iter(vim.fn.readfile(root .. "/README.md")):find(function(l)
      return l:find("stable error id:", 1, true) ~= nil
    end)
    expect.no_equality(line, nil)
    local documented = {}
    for id in line:match("stable error id:(.*)$"):gmatch("`([%w_]+)`") do
      table.insert(documented, id)
    end
    table.sort(documented)
    local got = vim.tbl_keys(errors.ids)
    table.sort(got)
    expect.equality(got, documented)
  end)

  it("builds structured values and rejects unknown ids", function()
    local err = errors.new("backend_error", "boom", { code = 1 })
    expect.equality(err, { id = "backend_error", msg = "boom", code = 1 })
    expect.error(function()
      errors.new("nope", "x")
    end)
  end)

  it("notifies with the plugin title and the id", function()
    errors.notify(errors.new("not_in_mux", "m"))
    expect.equality(cap.calls[1].title, "sidekick-ultra")
    expect.equality(cap.calls[1].id, "not_in_mux")
    expect.equality(cap.calls[1].level, vim.log.levels.ERROR)
  end)

  it("reports no_match and nothing_to_send as warnings", function()
    errors.notify(errors.new("no_match", "m"))
    errors.notify(errors.new("nothing_to_send", "m"))
    expect.equality(cap.calls[1].level, vim.log.levels.WARN)
    expect.equality(cap.calls[2].level, vim.log.levels.WARN)
  end)

  it("sends info messages without an id", function()
    errors.info("hello")
    expect.equality(cap.calls[1].level, vim.log.levels.INFO)
    expect.equality(cap.calls[1].id, nil)
  end)
end)
