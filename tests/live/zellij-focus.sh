#!/usr/bin/env bash
# Live run of the zellij backend's focus across tabs, with a real client attached. Not part of `make check`. Needs
# SKU_LIVE=1.
#
# Why a script of its own: tests/live/zellij.sh runs with no client attached, so list-tabs flags no tab active and a
# switch of the visible tab cannot be seen there; a client attached there would also resize its tabs under its other
# checks. This one attaches exactly one client and checks what that client shows.
#
# What it does: creates a background zellij session under the literal root /tmp/sku-live-zellij-focus (own HOME, XDG
# dirs, config dir, data dir and ZELLIJ_SOCKET_DIR) from a layout:
#   tab "nvim":  pane sku-nvim (the default shell)
#   tab "stubs": panes sku-claude and sku-codex side by side (stub agents)
# then attaches one client on a pseudo-terminal from script(1), 40x140, whose keyboard is a FIFO. zellij 0.46.1 applies
# a CLI action such as focus-pane-id to the client that last sent keyboard input; a client that never typed is not moved
# (the action only flags the pane is_focused, as with no client). So the run observes that once, then types:
#   observe   the client has not typed; nvim outside zellij calls the backend's focus on the claude pane. Not gated.
#   inside    the client types an nvim command into sku-nvim; that nvim (inside the mux) discovers the codex stub and
#             calls the backend's focus on it
#   outside   the client is put back on tab "nvim"; nvim outside zellij does the same
# Before each gated focus the client must be on sku-nvim, tab "nvim" the only active one and the codex pane not flagged
# focused. After it: list-clients shows the client on the codex pane, list-tabs flags only "stubs" active, list-panes
# flags the codex pane focused, and the client's screen output after the call draws the frame title sku-codex (drawn only
# while tab "stubs" is visible: the layout has no tab bar).
#
# It never lists or touches another session: every zellij call runs under `env -i` with ZELLIJ_SOCKET_DIR under the
# root. It kills only the client pid it started and kill-session only its own session; never kill-all-sessions.
# Bash only, and not in POSIX mode (sh): refuse at once, before anything runs, rather than fail halfway.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in
  :* | *posix*)
    echo "refusing: run this script with bash, not sh" >&2
    exit 2
    ;;
esac
# POSIX mode on purpose: command substitutions then inherit set -e, as under sh (bash 3.2 has no inherit_errexit).
set -o posix
set -eu

[ "${SKU_LIVE:-}" = 1 ] || {
  echo "refusing: set SKU_LIVE=1 to run the live zellij focus test" >&2
  exit 2
}

R=/tmp/sku-live-zellij-focus
S=skufocus
here=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$here/../.." && pwd -P)
# shellcheck source-path=SCRIPTDIR source=shq.bash
. "$here/shq.bash"

say() { printf '+ %s\n' "$*" >&2; }
die() {
  echo "FATAL: $*" >&2
  exit 1
}

ZBIN=$(command -v zellij) || die "preflight: zellij is not on PATH"
NVIM=$(command -v nvim) || die "preflight: nvim is not on PATH"
SCRIPT=/usr/bin/script
case "$ZBIN" in */tests/bin/*) die "preflight: zellij resolves to a test stub: $ZBIN" ;; esac
[ -x "$SCRIPT" ] || die "preflight: $SCRIPT is not executable"
command -v pgrep >/dev/null || die "preflight: pgrep is not on PATH"
[ -e "$R" ] && die "preflight: $R already exists; remove it yourself after looking at it"

CREATED=0
CLIENT_PID=
ISO_PATH="$R/bin:/usr/bin:/bin"
USER_NAME=$(id -un) || die "preflight: id -un failed"
# A UTF-8 locale the system has: a minimal Linux has C.UTF-8 and not en_US.UTF-8; macOS has en_US.UTF-8.
case "$(uname -s)" in
  Linux) LOCALE=C.UTF-8 ;;
  *) LOCALE=en_US.UTF-8 ;;
esac
# The allowlist environment of every zellij call, the client and nvim, as in tests/live/zellij.sh: one array element
# per `env` argument.
Z_ENV=(-i HOME="$R/home" TMPDIR="$R/tmp" XDG_CONFIG_HOME="$R/xdg/config" XDG_DATA_HOME="$R/xdg/data"
  XDG_STATE_HOME="$R/xdg/state" XDG_CACHE_HOME="$R/xdg/cache" ZELLIJ_SOCKET_DIR="$R/sock" PATH="$ISO_PATH"
  USER="$USER_NAME" LOGNAME="$USER_NAME" LANG="$LOCALE" TERM=xterm-256color SHELL=/bin/sh)

z_env() {
  env "${Z_ENV[@]}" "$@"
}
Z() {
  say zellij "$@"
  z_env "$ZBIN" --config-dir "$R/config" --data-dir "$R/data" "$@"
}
ZA() {
  Z --session "$S" action "$@"
}

# shellcheck disable=SC2329 # run by the EXIT/INT/TERM trap below; shellcheck 0.12 misses a trap handler when the script ends in exit
cleanup() {
  status=$?
  trap - EXIT INT TERM
  if [ -n "$CLIENT_PID" ]; then
    say kill "$CLIENT_PID" "(the client this run started)"
    kill "$CLIENT_PID" 2>/dev/null || true
  fi
  exec 8>&-
  if [ "$CREATED" = 1 ]; then
    Z kill-session "$S" >/dev/null 2>&1 || true
    sleep 1
    say rm -rf "$R"
    rm -rf "$R"
  fi
  exit "$status"
}
trap cleanup EXIT INT TERM

say mkdir "$R"
mkdir "$R" || die "setup: mkdir $R"
CREATED=1
mkdir "$R/bin" "$R/home" "$R/tmp" "$R/work" "$R/out" "$R/sock" "$R/config" "$R/data" \
  "$R/xdg" "$R/xdg/config" "$R/xdg/data" "$R/xdg/state" "$R/xdg/cache" || die "setup: mkdir of the root's directories"
ln -s "$ZBIN" "$R/bin/zellij" || die "setup: link to zellij"

# Stub agents: the process is dd named after the tool, swallowing what it gets. Under the isolated PATH each name must
# resolve to its stub, so no real agent CLI can run.
for name in claude codex; do
  cat >"$R/bin/$name" <<EOF
#!/bin/bash
stty raw -echo 2>/dev/null
exec -a $name /bin/dd bs=1 of=/dev/null 2>/dev/null
EOF
  chmod +x "$R/bin/$name"
  found=$(
    PATH=$ISO_PATH
    command -v "$name"
  ) || found=
  if [ "$found" != "$R/bin/$name" ]; then
    echo "refusing: $name resolves to '$found' under PATH=$ISO_PATH, not to the stub" >&2
    exit 2
  fi
done

# show_setup_screen false: without it the first attach shows zellij's setup screen instead of the session.
printf 'show_startup_tips false\nshow_release_notes false\nsession_serialization false\nshow_setup_screen false\n' \
  >"$R/config/config.kdl"
cat >"$R/layout.kdl" <<EOF
layout {
    default_tab_template {
        children
    }
    tab name="nvim" {
        pane name="sku-nvim" cwd="$R/work"
    }
    tab name="stubs" split_direction="vertical" {
        pane name="sku-claude" command="$R/bin/claude" cwd="$R/work"
        pane name="sku-codex" command="$R/bin/codex" cwd="$R/work"
    }
}
EOF

# Reads list-panes or list-tabs JSON on stdin. Modes: `byname NAME` (id of the terminal pane titled NAME), `focused ID`
# (is_focused of terminal pane ID), `active` (the names of the tabs flagged active). Never prints a command line.
cat >"$R/zjson.lua" <<'EOF'
local ok, list = pcall(vim.json.decode, io.read("*a") or "")
if not ok or type(list) ~= "table" then
  io.stderr:write("FATAL zjson: input is not JSON\n")
  os.exit(3)
end
local mode, want = arg[1], arg[2]
if mode == "active" then
  local names = {}
  for _, tab in ipairs(list) do
    if tab.active == true then
      table.insert(names, tab.name)
    end
  end
  io.write(table.concat(names, " "))
  return
end
for _, pane in ipairs(list) do
  if not pane.is_plugin then
    if mode == "byname" and pane.title == want then
      io.write(tostring(pane.id))
    elseif mode == "focused" and tostring(pane.id) == want then
      io.write(tostring(pane.is_focused))
    end
  end
end
EOF

# Driver run by headless nvim: discovers the stub in SKU_PANE as SKU_TOOL and calls the backend's focus on it.
# Environment: SKU_REPO, SKU_OUT, SKU_PHASE, SKU_SESSION, SKU_PANE, SKU_TOOL.
cat >"$R/drive.lua" <<'EOF'
local out, phase = os.getenv("SKU_OUT"), os.getenv("SKU_PHASE")
vim.opt.rtp:prepend(os.getenv("SKU_REPO"))
local function log(line)
  local file = assert(io.open(out, "a"))
  file:write(line .. "\n")
  file:close()
end
local function check(name, ok, detail)
  log((ok and "PASS " or "FAIL ") .. phase .. ": " .. name .. (ok and "" or (": " .. vim.inspect(detail))))
end
local ok, err = pcall(function()
  require("sidekick-ultra").setup({ herdr = { enabled = false }, rex = { enabled = false }, tmux = { enabled = false } })
  local registry = require("sidekick-ultra.registry")
  local backend = assert(registry.backend("zellij"))
  check("inside() is " .. tostring(phase == "inside"), backend.inside() == (phase == "inside"))
  local id = ("zellij:%s:terminal_%s"):format(os.getenv("SKU_SESSION"), os.getenv("SKU_PANE"))
  local target
  for _, session in ipairs(registry.discover()) do
    if session.id == id then
      target = session
    end
  end
  check("discover finds the " .. os.getenv("SKU_TOOL") .. " stub", target ~= nil and target.tool == os.getenv("SKU_TOOL"), target)
  if target then
    local res, focus_err = backend.focus(target)
    check("backend focus returns success", res ~= nil, focus_err)
  end
end)
if not ok then
  log("FAIL " .. tostring(phase) .. ": driver error: " .. tostring(err))
end
log("DONE")
vim.cmd("qa!")
EOF

# --- session and client --------------------------------------------------------------------------------------------
Z --layout "$R/layout.kdl" attach --create-background "$S" || die "setup: creating the session"

# list-panes can answer empty (exit 0, nothing printed): asked again within a bound and printed, never read as no panes.
panes() {
  n=0
  while :; do
    ZA list-panes --all --json --state >"$R/out/panes.json" 2>/dev/null || true
    grep -q '[^[:space:]]' "$R/out/panes.json" && return 0
    n=$((n + 1))
    echo "EMPTY answer: list-panes (try $n of 10)" >&2
    [ "$n" -lt 10 ] || die "list-panes stayed empty"
    sleep 0.5
  done
}
jf() {
  z_env "$NVIM" -u NONE -i NONE --headless -l "$R/zjson.lua" "$@"
}
n=0
until panes && PANE_N=$(jf byname sku-nvim <"$R/out/panes.json") && PANE_A=$(jf byname sku-claude <"$R/out/panes.json") &&
  PANE_B=$(jf byname sku-codex <"$R/out/panes.json") && [ -n "$PANE_N" ] && [ -n "$PANE_A" ] && [ -n "$PANE_B" ]; do
  n=$((n + 1))
  [ "$n" -le 20 ] || die "setup: the layout's panes did not show in list-panes"
  sleep 0.5
done
echo "panes: nvim=terminal_$PANE_N claude=terminal_$PANE_A codex=terminal_$PANE_B"

# The client. script(1) gives it a pseudo-terminal; with a pipe on script's stdin the pty has no size, so stty sets one.
# Its keyboard is the FIFO, held open on fd 8 so that cat never reads end-of-file. script(1) takes its arguments in two
# forms: util-linux runs `$SHELL -c CMD` from -c and takes the file last, and needs -f to flush the typescript after
# each write (the checks read it while it grows); macOS (BSD) takes the file, then the command and its arguments.
# CLIENT_CMD is quoted by shq, so the one sh -c string serves both forms.
CLIENT_CMD=''
shq CLIENT_CMD env "${Z_ENV[@]}" "$ZBIN" --config-dir "$R/config" --data-dir "$R/data" attach "$S"
CLIENT_CMD="stty rows 40 cols 140; exec $CLIENT_CMD"
mkfifo "$R/keys"
if "$SCRIPT" --version 2>/dev/null | grep -q util-linux; then
  say script -q -f -c "..." "$R/out/screen" "(util-linux; zellij attach $S)"
  cat "$R/keys" | SHELL=/bin/sh "$SCRIPT" -q -f -c "$CLIENT_CMD" "$R/out/screen" >/dev/null 2>&1 &
else
  say script -q "$R/out/screen" /bin/sh -c "..." "(BSD; zellij attach $S)"
  cat "$R/keys" | "$SCRIPT" -q "$R/out/screen" /bin/sh -c "$CLIENT_CMD" >/dev/null 2>&1 &
fi
SCRIPT_PID=$!
exec 8>"$R/keys"
# "<client id> <pane>" per attached client.
clients() {
  ZA list-clients | awk 'NR > 1 && NF { print $1, $2 }'
}
n=0
until [ -n "$CLIENT_PID" ] && [ "$(clients | awk '{ print $2 }')" = "terminal_$PANE_N" ]; do
  n=$((n + 1))
  [ "$n" -le 20 ] || die "setup: the client did not attach on terminal_$PANE_N (script pid $SCRIPT_PID)"
  sleep 0.5
  CLIENT_PID=$(pgrep -P "$SCRIPT_PID" 2>/dev/null) || CLIENT_PID=
done
# argv[0] of the client, which env ran by its path. Not comm: on Linux that is the name cut to 15 bytes, not the path.
client_argv0() {
  ps -o args= -p "$CLIENT_PID" | awk '{ print $1 }'
}
[ "$(client_argv0)" = "$ZBIN" ] || die "setup: pid $CLIENT_PID under script is not $ZBIN"
echo "client: pid $CLIENT_PID (script pid $SCRIPT_PID)"

fail=0
pass() { echo "PASS $*"; }
flunk() {
  echo "FAIL $*"
  fail=1
}
screen_size() {
  wc -c <"$R/out/screen" | tr -d ' '
}
active_tabs() {
  ZA list-tabs --json --state | jf active
}
# Prints the state after a focus on pane $3 (titled $4); gates it unless $1 is "observe".
after_focus() { # <gate|observe> <phase> <pane> <title> <screen offset before the call>
  got_clients=$(clients | tr '\n' ';')
  got_active=$(active_tabs)
  panes
  got_focused=$(jf focused "$3" <"$R/out/panes.json")
  drawn=$(tail -c +"$(($5 + 1))" "$R/out/screen" | LC_ALL=C tr -c '[:print:]' ' ' | grep -c -- "$4" || true)
  echo "OBSERVE $2: list-clients [$got_clients] list-tabs active [$got_active] terminal_$3 is_focused [$got_focused]" \
    "$4 drawn after the call [$drawn]"
  [ "$1" = gate ] || return 0
  if [ "$got_clients" = "$(clients | awk '{ print $1 }') terminal_$3;" ]; then
    pass "$2: list-clients shows the one client on terminal_$3"
  else
    flunk "$2: list-clients is [$got_clients], not the one client on terminal_$3"
  fi
  if [ "$got_active" = stubs ]; then
    pass "$2: list-tabs flags only the stubs tab active"
  else
    flunk "$2: list-tabs flags [$got_active] active, not [stubs]"
  fi
  if [ "$got_focused" = true ]; then pass "$2: list-panes flags terminal_$3 focused"; else flunk "$2: terminal_$3 is_focused is [$got_focused]"; fi
  if [ "$drawn" -gt 0 ]; then
    pass "$2: the client drew the stubs tab after the call (frame title $4)"
  else
    flunk "$2: the client's screen output after the call has no frame title $4"
  fi
}
# The state a gated focus starts from: the client on sku-nvim, only tab "nvim" active, the codex pane not focused.
before_focus() { # <phase>
  got_clients=$(clients | awk '{ print $2 }' | tr '\n' ';')
  got_active=$(active_tabs)
  panes
  got_focused=$(jf focused "$PANE_B" <"$R/out/panes.json")
  echo "OBSERVE $1 before: client panes [$got_clients] list-tabs active [$got_active] codex is_focused [$got_focused]"
  if [ "$got_clients" = "terminal_$PANE_N;" ] && [ "$got_active" = nvim ] && [ "$got_focused" = false ]; then
    pass "$1: starts with the client on terminal_$PANE_N in tab nvim and the codex pane unfocused"
  else
    flunk "$1: does not start from the client on terminal_$PANE_N in tab nvim with the codex pane unfocused"
  fi
}
outside() { # <phase> <pane> <tool>
  say nvim "(headless, outside zellij, phase $1)"
  z_env SKU_REPO="$REPO" SKU_OUT="$R/out/$1.txt" SKU_PHASE="$1" SKU_SESSION="$S" SKU_PANE="$2" SKU_TOOL="$3" \
    /usr/bin/perl -e 'alarm 60; exec @ARGV' -- "$NVIM" --headless -u NONE -i NONE -l "$R/drive.lua" || true
}

# --- observe: the client has not typed ------------------------------------------------------------------------------
echo "OBSERVE observe before: list-clients [$(clients | tr '\n' ';')] list-tabs active [$(active_tabs)]"
off=$(screen_size)
outside observe "$PANE_A" claude
sleep 1
after_focus observe "observe (client has not typed)" "$PANE_A" sku-claude "$off"

# --- inside: typed at the client, which runs nvim inside the mux ------------------------------------------------------
before_focus inside
# The client types the command into the sku-nvim shell and presses Enter (CR); that shell expands the ZELLIJ variables.
ENV_WORDS='' REST_WORDS=''
shq ENV_WORDS env "${Z_ENV[@]}"
shq REST_WORDS SKU_REPO="$REPO" SKU_OUT="$R/out/inside.txt" SKU_PHASE=inside SKU_SESSION="$S" SKU_PANE="$PANE_B" \
  SKU_TOOL=codex "$NVIM" --headless -u NONE -i NONE -l "$R/drive.lua"
# shellcheck disable=SC2016 # the ZELLIJ variables are left for the pane's own shell to expand
CMD="$ENV_WORDS"' ZELLIJ="$ZELLIJ" ZELLIJ_SESSION_NAME="$ZELLIJ_SESSION_NAME" ZELLIJ_PANE_ID="$ZELLIJ_PANE_ID" '"$REST_WORDS"
off=$(screen_size)
say type the inside command at the client
printf '%s\r' "$CMD" >&8
n=0
until grep -q '^DONE' "$R/out/inside.txt" 2>/dev/null; do
  n=$((n + 1))
  if [ "$n" -gt 60 ]; then
    flunk "inside: the typed nvim did not finish within 30 s"
    break
  fi
  sleep 0.5
done
sleep 1
after_focus gate inside "$PANE_B" sku-codex "$off"

# --- outside: nvim outside zellij ---------------------------------------------------------------------------------
# Back to the start state; both actions move the client, which has typed by now.
ZA focus-pane-id "terminal_$PANE_A"
ZA go-to-tab-by-id 0
sleep 1
before_focus outside
off=$(screen_size)
outside outside "$PANE_B" codex
sleep 1
after_focus gate outside "$PANE_B" sku-codex "$off"

[ "$(client_argv0)" = "$ZBIN" ] || flunk "the client exited during the run"

# --- report ----------------------------------------------------------------------------------------------------
for phase in observe inside outside; do
  echo "== driver $phase"
  cat "$R/out/$phase.txt" 2>/dev/null || {
    echo "FAIL no driver output for $phase"
    fail=1
  }
  if grep -q '^FAIL' "$R/out/$phase.txt" 2>/dev/null; then fail=1; fi
  grep -q '^DONE' "$R/out/$phase.txt" 2>/dev/null || fail=1
done
if [ "$fail" = 0 ]; then
  echo "LIVE zellij focus: all checks passed"
else
  echo "LIVE zellij focus: FAILED"
fi
exit "$fail"
