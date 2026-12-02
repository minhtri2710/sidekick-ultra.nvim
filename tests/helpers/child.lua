-- A child process every platform can run, for the specs that need a real one:
-- nvim --clean --headless -l child.lua exit <code> <stdout> [stderr lines...]  -- print, then exit with <code>
-- nvim --clean --headless -l child.lua cat                                    -- copy stdin to stdout
-- nvim --clean --headless -l child.lua late <ms> <code>                       -- sleep <ms>, then exit with <code>
-- nvim --clean --headless -l child.lua orphan                                 -- exit 0, leaving a child that holds
--                                                                                stdout open for 2 s
-- nvim --clean --headless -l child.lua wait|block                             -- sleep 5 s; wait ends on SIGTERM,
--                                                                                block (event loop held) does not
-- fs_write, not io.write: on Windows the C runtime would turn each NL into CR NL.
local mode = arg[1]
if mode == "exit" then
  if arg[3] ~= "" then
    vim.uv.fs_write(1, arg[3] .. "\n")
  end
  for i = 4, #arg do
    vim.uv.fs_write(2, arg[i] .. "\n")
  end
  os.exit(tonumber(arg[2]))
elseif mode == "cat" then
  vim.uv.fs_write(1, io.read("a"))
elseif mode == "late" then
  vim.uv.sleep(tonumber(arg[2]))
  os.exit(tonumber(arg[3]))
elseif mode == "orphan" then
  local self = debug.getinfo(1, "S").source:sub(2)
  vim.uv.spawn(vim.v.progpath, {
    args = { "--clean", "--headless", "-l", self, "late", "2000", "0" },
    stdio = { nil, 1, 2 },
    detached = true,
  }, function() end)
  os.exit(0)
elseif mode == "wait" then
  vim.wait(5000)
elseif mode == "block" then
  vim.uv.sleep(5000)
end
