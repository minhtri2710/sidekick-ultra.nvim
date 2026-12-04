---File locations in sent text. Sources build `Location` records; they are written in the target tool's style, and
---relative to the target session's directory, only when the text is sent (`format`), so a source knows neither. This
---module owns the record, its kinds, the styles, and what makes a buffer a file worth naming.

---@alias sidekick_ultra.LocationStyle "plain"|"claude"|"escaped"

---@class sidekick_ultra.Location
---@field path string the file's absolute name (or `NO_NAME`); `text` writes it relative to the target's directory
---@field kind "file"|"line"|"position"
---@field r1? integer 1-based first row (line and position kinds)
---@field c1? integer 1-based first column (position kind)
---@field r2? integer
---@field c2? integer

local M = {}

---@type sidekick_ultra.LocationStyle[]
M.styles = { "plain", "claude", "escaped" }
M.DEFAULT_STYLE = "plain"
M.NO_NAME = "[No Name]"

local KINDS = { file = true, line = true, position = true }

---Whether `segment` is a record `text` can write: a string path, a known kind, and the integer rows and columns that
---kind needs (`r1` for line, `r1` and `c1` for position); `r2` and `c2` are optional.
---@param segment table
---@return boolean
function M.is_location(segment)
  local function int(v)
    return type(v) == "number" and v % 1 == 0
  end
  local kind = segment.kind
  if type(segment.path) ~= "string" or not KINDS[kind] then
    return false
  end
  for _, field in ipairs({ "r1", "c1", "r2", "c2" }) do
    local needed = (field == "r1" and kind ~= "file") or (field == "c1" and kind == "position")
    if segment[field] == nil and needed or segment[field] ~= nil and not int(segment[field]) then
      return false
    end
  end
  return true
end

---A file record: the path alone.
---@param path string
---@return sidekick_ultra.Location
function M.file(path)
  return { path = path, kind = "file" }
end

---A line record from a 1-based first and last row.
---@param path string
---@param r1 integer
---@param r2 integer
---@return sidekick_ultra.Location
function M.line(path, r1, r2)
  return { path = path, kind = "line", r1 = r1, r2 = r2 }
end

---A position record from 1-based start and optional end. The end defaults to the start; on one row it is never
---before the start column, and on a later row it is at least column 1.
---@param path string
---@param r1 integer
---@param c1 integer
---@param r2? integer
---@param c2? integer
---@return sidekick_ultra.Location
function M.position(path, r1, c1, r2, c2)
  r2 = r2 or r1
  c2 = math.max(c2 or c1, r2 == r1 and c1 or 1)
  return { path = path, kind = "position", r1 = r1, c1 = c1, r2 = r2, c2 = c2 }
end

---@param buf integer
---@return boolean
function M.is_file(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted then
    return false
  end
  local buftype = vim.bo[buf].buftype
  if buftype ~= "" and buftype ~= "help" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and vim.fn.filereadable(name) == 1
end

---@param name string
---@param dir string
---@return string?
local function relative(name, dir)
  -- Normalized, so a Windows name (`D:\w\a.lua`) compares with its cwd (`d:\w\`); a `$` in a name stays literal.
  local opts = { expand_env = false }
  name, dir = vim.fs.normalize(name, opts), vim.fs.normalize(dir, opts)
  local prefix = dir:sub(-1) == "/" and dir or dir .. "/"
  if name:sub(1, #prefix) == prefix then
    return name:sub(#prefix + 1)
  end
end

---The buffer's path for a record: its absolute name.
---@param buf integer
---@return string
function M.path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and name or M.NO_NAME
end

---`path` as written after `@`: relative to `cwd` when under it, else as it is. Without a `cwd` (a target whose
---directory is unknown) it stays absolute rather than relative to a guessed directory. NO_NAME is a marker, never a
---file to resolve.
---@param path string
---@param cwd? string
---@return string
local function shown(path, cwd)
  if not cwd or path == M.NO_NAME then
    return path
  end
  local rel = relative(path, cwd)
  if rel then
    return rel
  end
  -- /tmp vs /private/tmp: compare again with symlinks resolved.
  local real_path, real_cwd = vim.uv.fs_realpath(path), vim.uv.fs_realpath(cwd)
  return real_path and real_cwd and relative(real_path, real_cwd) or path
end

local SAFE = "[^A-Za-z0-9/_.-]"
-- Bytes >= 0x80 belong to a multibyte character; a backslash before one would split it.
local ESCAPE = "[^A-Za-z0-9/_.\128-\255-]"

---@param loc sidekick_ultra.Location
---@return string rows
local function rows(loc)
  if not loc.r2 or loc.r2 == loc.r1 then
    return "L" .. loc.r1
  end
  return ("L%d-L%d"):format(loc.r1, loc.r2)
end

---@param loc sidekick_ultra.Location
---@return string
local function plain_suffix(loc)
  if loc.kind == "file" then
    return ""
  elseif loc.kind == "line" then
    return " :" .. rows(loc)
  end
  local r2, c2 = loc.r2 or loc.r1, loc.c2 or loc.c1
  if r2 == loc.r1 and c2 == loc.c1 then
    return (" :L%d:C%d"):format(loc.r1, loc.c1)
  elseif r2 == loc.r1 then
    return (" :L%d:C%d-C%d"):format(loc.r1, loc.c1, c2)
  end
  return (" :L%d:C%d-L%d:C%d"):format(loc.r1, loc.c1, r2, c2)
end

---Write a location the way `style` wants it in sent text.
---  plain:   `@path :L10-L20`, `@path :L10:C5`, `@path :L10:C5-C8`, `@path :L1:C2-L3:C4`
---  claude:  `@path#L10-20`, `@path#L10 :C5`, `@path#L10 :C5-C8`; a multi-line position keeps only its rows
---           (`#L1-3`); a path with unusual characters is double-quoted
---  escaped: plain, with every unusual path character backslash-escaped
---@param loc sidekick_ultra.Location
---@param style? sidekick_ultra.LocationStyle
---@param cwd? string the target's directory
---@return string
function M.text(loc, style, cwd)
  style = style or M.DEFAULT_STYLE
  local path = shown(loc.path, cwd)
  if style == "escaped" then
    return "@" .. path:gsub(ESCAPE, "\\%0") .. plain_suffix(loc)
  elseif style == "plain" then
    return "@" .. path .. plain_suffix(loc)
  end

  local text = "@" .. (path:find(SAFE) and ('"' .. path .. '"') or path)
  if loc.kind == "file" then
    return text
  end
  local r2 = loc.r2 or loc.r1
  local range = r2 == loc.r1 and tostring(loc.r1) or ("%d-%d"):format(loc.r1, r2)
  text = text .. "#L" .. range
  if loc.kind == "position" and r2 == loc.r1 then
    local c2 = loc.c2 or loc.c1
    text = text .. (c2 == loc.c1 and (" :C%d"):format(loc.c1) or (" :C%d-C%d"):format(loc.c1, c2))
  end
  return text
end

---Text of rendered output: strings as they are, location records written in `style`. Every control byte except tab
---and LF is written in Vim's caret notation (`^` and the byte XOR 0x40: `^@`, `^M`, `^[`, `^?` for DEL), which is
---also what Vim draws, two columns each: a backend would take the raw byte as a key (CR submits, ESC is a key) or
---cannot carry it (argv cuts at NUL).
---@param segments (string|sidekick_ultra.Location)[]
---@param style? sidekick_ultra.LocationStyle
---@param cwd? string the target's directory (see `text`)
---@return string
function M.format(segments, style, cwd)
  local out = {}
  for i, segment in ipairs(segments) do
    if type(segment) == "string" then
      out[i] = segment
    else
      out[i] = M.text(segment, style, cwd)
    end
  end
  return (
    table.concat(out):gsub("[%z\1-\8\11-\31\127]", function(c)
      return "^" .. (c == "\127" and "?" or string.char(c:byte() + 64))
    end)
  )
end

return M
