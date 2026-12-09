#!/bin/sh
# Live run of the tmux backend's foreground rule, on macOS or Linux, against a private tmux server and stub programs.
# Not part of make check. Needs SKU_LIVE=1, SKU_NODE (the absolute path of a node binary, with npx beside it or on PATH),
# SKU_BASH (the absolute path of a bash binary that still runs when copied: macOS kills a copy of /bin/bash, so give it
# Homebrew's there) and SKU_FISH (the absolute path of a fish binary). SKU_LIVE_LANG, when set, is the LANG of every
# tmux client and of nvim (one word); unset, they get no LANG, LC_ALL or LC_CTYPE.
#
# A pane is a session only while the matched process is the pane's foreground program. tmux names a pane's program
# differently per platform (on Linux argv[0] of the foreground group's leader, cut at the first space; on macOS the
# kernel's 15-byte name), so the rows include programs whose names differ between tmux, ps and nvim:
#   own        the stub plainstub is the pane's own process                                   a session
#   typed      plainstub typed into a shell, in the foreground                                a session
#   background plainstub typed into a shell with &                                            not a session
#   suspended  plainstub typed into a shell, then C-z: a session before, refused send after   not a session
#   inner      plainstub inside script(1), so on a terminal of its own                        not a session
#   nojc       plainstub typed with & into a shell without job control (set +m): it joins
#              the shell's foreground group with stdin /dev/null, but the shell leads it and
#              reads the terminal                                                             not a session
#   again      plainstub typed, suspended with C-z, then typed again: the second copy         a session, the 2nd pid
#   long       the stub averyverylongtoolname (21 bytes) is the pane's own process             a session
#   aliased    the stub aliasstub run by bash's exec -a foo                                   a session
#   titled     a node script that sets process.title to "titled tool"                         a session
#   started    the plugin's own start of a one-word tool, with dash as tmux's default shell
#              (dash forks a bare -c word): the tool is a session and a send reaches it      a session
#   fishnojc   plainstub typed with & into fish with job-control none: fish leads the group
#              and reads the terminal, the job's stdin is the terminal too                    not a session, send refused
#   bashtty    plainstub typed with <&2 & into bash with set +m: the same shape in bash       not a session, send refused
#   npx        npx runs a local node bin; npm leads the group and waits (unsupported)         not a session
#   wrapped    sh -c "plainstub ...; :" forks plainstub and waits (unsupported)               not a session
#   startpath  the stub startpathstub, the pane's own process, started with -c $R/startdir, moves to a directory tmux
#              cannot read, so #{pane_current_path} is empty and the list's last field is #{pane_start_path}: on
#              macOS a disk image it cd's into is force-detached (the cwd vnode is dead, proc_pidinfo answers no
#              path); on Linux it chdirs to $R/elsewhere and makes itself non-dumpable (prctl PR_SET_DUMPABLE 0),
#              so tmux's readlink of /proc/<pid>/cwd fails (needs a run without CAP_SYS_PTRACE, as in a default
#              container)                                                                    a session, cwd $R/startdir
# The bash stubs are copies of SKU_BASH running a loop of builtins that prints "got:<line>" for each line it reads, so
# a stub stays its own process and never runs what it reads. The node stub does the same.
#
# tmux must be 3.7 or later (the plugin's floor: paste-buffer -S); Ubuntu 26.04 ships 3.6, so a Linux run builds 3.8.
#
# Every tmux call names the private socket /tmp/sku-live-tmux-fg/tmux.sock with -S (own HOME, TMPDIR and TMUX_TMPDIR,
# -f /dev/null), and the run ends with kill-server and rm -rf of that literal root. The run records each process it
# starts (the tmux server and every process below it, by pid and start time) and fails if any of them outlives the
# teardown.
set -eu

[ "${SKU_LIVE:-}" = 1 ] || {
  echo "refusing: set SKU_LIVE=1 to run the live tmux foreground test" >&2
  exit 2
}

R=/tmp/sku-live-tmux-fg
here=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$here/../.." && pwd -P)
case "$REPO" in
  *[!A-Za-z0-9/._-]*)
    echo "refusing: repo path has characters that cannot be typed into a pane shell safely: $REPO" >&2
    exit 2
    ;;
esac

say() { printf '+ %s\n' "$*" >&2; }
die() {
  echo "FATAL: $*" >&2
  exit 1
}

TMUX_BIN=$(command -v tmux) || die "tmux is not on PATH"
NVIM=$(command -v nvim) || die "nvim is not on PATH"
NODE_BIN=${SKU_NODE:-}
BASH_BIN=${SKU_BASH:-}
case "$NODE_BIN" in /*) ;; *) die "preflight: set SKU_NODE to the absolute path of a node binary" ;; esac
case "$BASH_BIN" in /*) ;; *) die "preflight: set SKU_BASH to the absolute path of a bash binary" ;; esac
[ -x "$NODE_BIN" ] || die "preflight: $NODE_BIN is not executable"
NPX_BIN=$(dirname "$NODE_BIN")/npx
[ -x "$NPX_BIN" ] || NPX_BIN=$(command -v npx) || die "preflight: no npx beside $NODE_BIN or on PATH"
[ -x "$BASH_BIN" ] || die "preflight: $BASH_BIN is not executable"
FISH_BIN=${SKU_FISH:-}
case "$FISH_BIN" in /*) ;; *) die "preflight: set SKU_FISH to the absolute path of a fish binary" ;; esac
[ -x "$FISH_BIN" ] || die "preflight: $FISH_BIN is not executable"
[ -x /usr/bin/script ] || die "preflight: /usr/bin/script is not executable"
[ -x /usr/bin/perl ] || die "preflight: /usr/bin/perl is not executable"
[ -x /bin/dash ] || die "preflight: /bin/dash is not executable"
OS=$(uname -s)
if [ "$OS" = Darwin ]; then
  [ -x /usr/bin/hdiutil ] || die "preflight: /usr/bin/hdiutil is not executable"
fi
[ -e "$R" ] && die "$R already exists; remove it yourself after looking at it"

CREATED=0
MNT=
SOCK="$R/tmux.sock"
ISO_PATH="$R/bin:/usr/bin:/bin"
USER_NAME=$(id -un)
# npm runs offline from its own cache under the root: the npx row runs a bin from $R/work/node_modules only.
# No UTF-8 locale on purpose: no LANG, or LANG=$SKU_LIVE_LANG when that is set (C, say). A tmux client whose locale is
# not UTF-8 prints every tab of a list as "_" unless it is given -u, which the backend passes; the run checks that too.
LANG_WORD=
[ -z "${SKU_LIVE_LANG:-}" ] || LANG_WORD="LANG=$SKU_LIVE_LANG"
TM_ENV="-i HOME=$R/home TMPDIR=$R/tmp TMUX_TMPDIR=$R/tmp PATH=$ISO_PATH $LANG_WORD TERM=xterm-256color
  SHELL=/bin/sh USER=$USER_NAME LOGNAME=$USER_NAME npm_config_cache=$R/npmcache npm_config_offline=true
  npm_config_update_notifier=false"

tm_env() {
  # shellcheck disable=SC2086
  env $TM_ENV "$@"
}

tm() {
  say tmux -S "$SOCK" -f /dev/null "$@"
  tm_env "$TMUX_BIN" -S "$SOCK" -f /dev/null "$@"
}

# The processes the run started, as pid=start-time words: the start time tells a reused pid apart.
STARTED=
started_at() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' '_'; }
record_pid() {
  at=$(started_at "$1")
  [ -n "$at" ] || return 0
  case " $STARTED " in *" $1=$at "*) ;; *) STARTED="$STARTED $1=$at" ;; esac
}
record_tree() {
  for c in $(pgrep -P "$1"); do
    record_pid "$c"
    record_tree "$c"
  done
}
# The tmux server and every process below it now.
record_started() {
  srv=$(tm display-message -p '#{pid}' 2>/dev/null) || return 0
  case "$srv" in [0-9]*) ;; *) return 0 ;; esac
  record_pid "$srv"
  record_tree "$srv"
}
# The recorded processes still running.
still_running() {
  for w in $STARTED; do
    if [ "$(started_at "${w%%=*}")" = "${w#*=}" ]; then echo "$w"; fi
  done
}
# The processes below npm in the npx row (toolstub), as pid=start-time words. kill-server does not end them on macOS:
# npm, the pane's session leader, gets the hangup and stays stuck exiting (state E) while toolstub, in npm's group,
# keeps running. So the teardown ends them itself, before kill-server.
NPX_TOOL=
P_NPX=
record_npx_tool() {
  [ -z "$NPX_TOOL" ] && [ -n "$P_NPX" ] || return 0
  npm_pid=$(tm display-message -p -t "$P_NPX" '#{pane_pid}' 2>/dev/null) || return 0
  case "$npm_pid" in [0-9]*) ;; *) return 0 ;; esac
  saved=$STARTED
  STARTED=
  record_tree "$npm_pid"
  NPX_TOOL=$STARTED
  STARTED=$saved
}
# TERM the npx row's tool by its recorded pid and wait up to 5s for it to end; FAIL past that.
end_npx_tool() {
  record_npx_tool
  for w in $NPX_TOOL; do
    if [ "$(started_at "${w%%=*}")" = "${w#*=}" ]; then
      say kill -TERM "${w%%=*}"
      kill -TERM "${w%%=*}" 2>/dev/null || true
    fi
  done
  for w in $NPX_TOOL; do
    n=0
    while kill -0 "${w%%=*}" 2>/dev/null && [ "$(started_at "${w%%=*}")" = "${w#*=}" ]; do
      if [ "$n" -ge 50 ]; then
        echo "FAIL teardown: the npx row's tool, pid ${w%%=*}, did not end within 5s of TERM"
        return 1
      fi
      sleep 0.1
      n=$((n + 1))
    done
  done
}

cleanup() {
  status=$?
  trap - EXIT INT TERM
  if [ "$CREATED" = 1 ]; then
    record_started
    if ! end_npx_tool; then [ "$status" != 0 ] || status=1; fi
    tm kill-server 2>/dev/null || true
    # Wait up to 5s for every recorded process to end; each one still running then fails the run.
    n=0
    left=$(still_running)
    while [ -n "$left" ] && [ "$n" -lt 50 ]; do
      sleep 0.1
      n=$((n + 1))
      left=$(still_running)
    done
    for w in $left; do
      echo "FAIL teardown: pid ${w%%=*} the run started is still running: $(ps -o stat=,command= -p "${w%%=*}")"
      [ "$status" != 0 ] || status=1
    done
    if [ -n "$MNT" ]; then
      say hdiutil detach -force "$MNT"
      /usr/bin/hdiutil detach -force "$MNT" >/dev/null 2>&1 || true
    fi
    say rm -rf /tmp/sku-live-tmux-fg
    rm -rf /tmp/sku-live-tmux-fg
  fi
  exit "$status"
}
trap cleanup EXIT INT TERM

say mkdir "$R"
mkdir "$R"
CREATED=1
mkdir "$R/bin" "$R/home" "$R/tmp" "$R/work" "$R/out" "$R/startdir" "$R/elsewhere"
ln -s "$TMUX_BIN" "$R/bin/tmux"
ln -s "$NODE_BIN" "$R/bin/node"
ln -s "$NPX_BIN" "$R/bin/npx"

cat >"$R/loop.sh" <<'LOOP'
while IFS= read -r line; do printf 'got:%s\n' "$line"; done
LOOP
cat >"$R/idle.sh" <<'IDLE'
while :; do sleep 60; done
IDLE
cat >"$R/titled.js" <<'NODE'
process.title = "titled tool";
let rest = "";
process.stdin.on("data", (chunk) => {
  const lines = (rest + chunk).split("\n");
  rest = lines.pop();
  for (const line of lines) process.stdout.write("got:" + line + "\n");
});
NODE
# The npx row's package: a local bin that prints "got:<line>" for each line it reads. npx is not supported; the row
# checks that the tool under it is not found.
mkdir -p "$R/work/node_modules/toolstub" "$R/work/node_modules/.bin"
printf '{"name":"toolstub","version":"1.0.0","bin":{"toolstub":"cli.js"}}\n' >"$R/work/node_modules/toolstub/package.json"
{
  echo '#!/usr/bin/env node'
  sed -n '2,$p' "$R/titled.js"
} >"$R/work/node_modules/toolstub/cli.js"
chmod 755 "$R/work/node_modules/toolstub/cli.js"
ln -s ../toolstub/cli.js "$R/work/node_modules/.bin/toolstub"
printf '{"name":"work","version":"1.0.0"}\n' >"$R/work/package.json"
for name in plainstub averyverylongtoolname aliasstub; do
  cp "$BASH_BIN" "$R/bin/$name"
  "$R/bin/$name" -c 'exit 0' </dev/null || die "preflight: a copy of $BASH_BIN does not run (on macOS give SKU_BASH a Homebrew bash)"
done
# plainstub on a terminal of its own, through script(1), whose arguments differ between macOS and util-linux.
if [ "$(uname -s)" = Linux ]; then
  printf '#!/bin/sh\nexec /usr/bin/script -q -c "%s %s" /dev/null\n' "$R/bin/plainstub" "$R/loop.sh" >"$R/bin/inner"
else
  printf '#!/bin/sh\nexec /usr/bin/script -q /dev/null %s %s\n' "$R/bin/plainstub" "$R/loop.sh" >"$R/bin/inner"
fi
chmod 755 "$R/bin/inner"
# The one-word command the started row runs: a script that execs plainstub on the loop, so the pid stays the same.
printf '#!/bin/sh\nexec %s %s\n' "$R/bin/plainstub" "$R/loop.sh" >"$R/bin/startstub"
chmod 755 "$R/bin/startstub"
# The startpath row's stub: on macOS a copy of SKU_BASH that cd's to its first argument, on Linux a copy of perl that
# chdirs there and makes itself non-dumpable; both then print "got:<line>" for each line they read.
if [ "$OS" = Linux ]; then
  cp /usr/bin/perl "$R/bin/startpathstub"
  cat >"$R/startpath.pl" <<'PERL'
chdir $ARGV[0] or die "chdir: $!";
require "syscall.ph";
syscall(&SYS_prctl, 4, 0, 0, 0, 0) == 0 or die "prctl: $!";
$| = 1;
while (my $line = <STDIN>) { print "got:$line"; }
PERL
else
  cp "$BASH_BIN" "$R/bin/startpathstub"
  {
    # shellcheck disable=SC2016 # the stub's own $1
    echo 'cd "$1" || exit 1'
    cat "$R/loop.sh"
  } >"$R/startpath.sh"
fi

cat >"$R/drive.lua" <<'EOF'
-- Driver run by headless nvim outside the mux. Environment: SKU_REPO, SKU_OUT, SKU_SOCK, SKU_PANES (name=pane pairs),
-- SKU_AGAIN_FIRST (the pid of the suspended first copy in the "again" row), SKU_MAIN_PANE (the first window's pane),
-- SKU_JOBS (name=pid pairs: the plainstub job of the fishnojc and bashtty rows), SKU_START_DIR (the startpath row's -c).
local repo, out, sock = os.getenv("SKU_REPO"), os.getenv("SKU_OUT"), os.getenv("SKU_SOCK")
vim.opt.rtp:prepend(repo)

local function log(line)
  local file = assert(io.open(out, "a"))
  file:write(line .. "\n")
  file:close()
end
local function check(name, ok, detail)
  log((ok and "PASS " or "FAIL ") .. name .. (ok and "" or (": " .. vim.inspect(detail))))
end
local function observe(name, value)
  log("OBSERVE " .. name .. " = " .. vim.inspect(value))
end
local function tmux(...)
  local res = vim.system({ "tmux", "-S", sock, "-f", "/dev/null", ... }, { text = true }):wait()
  return vim.trim(res.stdout or ""), res.code
end
local function screen(pane)
  return (tmux("capture-pane", "-p", "-J", "-t", pane))
end
local function format(pane, fmt)
  return (tmux("display-message", "-p", "-t", pane, fmt))
end

local panes = {}
for pair in (os.getenv("SKU_PANES") or ""):gmatch("%S+") do
  local name, id = pair:match("^(%w+)=(%%%d+)$")
  panes[name] = id
end

local function run()
  require("sidekick-ultra").setup({
    herdr = { enabled = false },
    rex = { enabled = false },
    zellij = { enabled = false },
    tmux = { socket = sock },
    tools = {
      plain = { cmd = { "plainstub" } },
      -- The default is_proc: the whole name, which the kernel cuts at 15 bytes on Linux; proc.name reads argv0 there.
      long = { cmd = { "averyverylongtoolname" } },
      -- proc.name reads argv0 (foo) on macOS and on Linux.
      aliased = { cmd = { "aliasstub" }, is_proc = "^foo$" },
      titled = { cmd = { "titled" }, is_proc = "^titled tool$" },
      started = { cmd = { "startstub" }, is_proc = "^plainstub$" },
      npxtool = { cmd = { "npx", "toolstub" }, is_proc = "^toolstub$" },
      startpath = { cmd = { "startpathstub" } },
    },
  })
  local registry = require("sidekick-ultra.registry")
  local backend = registry.backend("tmux")
  check("tmux backend registered", backend ~= nil)
  if not backend then
    return
  end

  local function listed()
    local by_pane = {}
    for _, s in ipairs(registry.discover()) do
      by_pane[s.pane] = s
    end
    return by_pane
  end

  -- What tmux, ps and nvim say about each row, for the log.
  local rows = { "own", "typed", "background", "suspended", "inner", "nojc", "again", "long", "aliased", "titled" }
  for _, name in ipairs(vim.list_extend(rows, { "fishnojc", "bashtty", "npx", "wrapped", "startpath" })) do
    local pane = panes[name]
    observe(name .. " #{pane_tty} #{pane_current_command}", format(pane, "#{pane_tty} #{pane_current_command}"))
  end

  local before = listed()
  local front = before[panes.suspended]
  check("the suspended row is a session while it is in front", front ~= nil and front.tool == "plain", before)
  if front then
    local term = vim.system({ "ps", "-o", "pgid=", "-o", "tpgid=", "-o", "tty=", "-p", tostring(front.pid) }, { text = true }):wait()
    observe("suspended row in front: ps pgid tpgid tty", term.stdout)
  end

  tmux("send-keys", "-t", panes.suspended, "C-z")
  vim.wait(1500)
  if front then
    local term = vim.system({ "ps", "-o", "pgid=", "-o", "tpgid=", "-o", "tty=", "-p", tostring(front.pid) }, { text = true }):wait()
    observe("suspended row after C-z: ps pgid tpgid tty", term.stdout)
  end
  local after = listed()
  for _, name in ipairs({ "own", "typed", "again", "long", "aliased", "titled", "startpath" }) do
    check(name .. " is a session", after[panes[name]] ~= nil, after)
  end
  for _, name in ipairs({ "background", "suspended", "inner", "nojc", "fishnojc", "bashtty", "npx", "wrapped" }) do
    check(name .. " is not a session", after[panes[name]] == nil, after[panes[name]])
  end
  local n = 0
  for _ in pairs(after) do
    n = n + 1
  end
  check("nothing else is a session", n == 7, after)

  -- The startpath row: tmux cannot read the program's directory, so the list's last field is the pane's start path.
  local start_dir = os.getenv("SKU_START_DIR")
  observe(
    "startpath #{pane_current_path} | #{pane_start_path}",
    format(panes.startpath, "[#{pane_current_path}] | [#{pane_start_path}]")
  )
  check("tmux prints no current path for the startpath pane", format(panes.startpath, "#{pane_current_path}") == "")
  local from_start = after[panes.startpath]
  observe("startpath session cwd", from_start and from_start.cwd)
  local cwd_ok = from_start ~= nil and from_start.cwd == start_dir
  check("the startpath session's cwd is the pane's start path", cwd_ok, from_start)

  -- A send to the job of a shell without job control, as if an attached session still named it, is refused and puts
  -- nothing on the shell's prompt.
  local jobs = {}
  for pair in (os.getenv("SKU_JOBS") or ""):gmatch("%S+") do
    local name, pid = pair:match("^(%w+)=(%d+)$")
    jobs[name] = tonumber(pid)
  end
  for _, name in ipairs({ "fishnojc", "bashtty" }) do
    local pid = jobs[name]
    local term = vim.system({ "ps", "-o", "pgid=", "-o", "tpgid=", "-o", "tty=", "-p", tostring(pid) }, { text = true }):wait()
    observe(name .. ": job pid, ps pgid tpgid tty", { pid, term.stdout })
    local ok, err = backend.send({ pane = panes[name], pid = pid }, name .. "-probe")
    check("a send to the " .. name .. " job is refused", ok == nil and err ~= nil and err.id == "backend_error", err)
    vim.wait(500)
    check("the " .. name .. " shell's prompt got nothing", screen(panes[name]):find(name .. "-probe", 1, true) == nil, screen(panes[name]))
  end
  local again = after[panes.again]
  if again then
    -- The pane runs two copies: the first suspended, the second in front. The session must be the second.
    local first = tonumber(os.getenv("SKU_AGAIN_FIRST"))
    observe("again: first (suspended) pid, session pid", { first, again.pid })
    check("again is the copy in front, not the suspended one", again.pid ~= first, { first = first, session = again.pid })
  end

  if front then
    local ok, err = backend.send(front, "late-live")
    check("a send to the suspended tool is refused", ok == nil and err ~= nil and err.id == "backend_error", err)
    observe("refusal", err and err.msg)
    vim.wait(500)
    check("the suspended pane got nothing", screen(panes.suspended):find("late-live", 1, true) == nil, screen(panes.suspended))
  end
  for _, name in ipairs({ "own", "typed", "again", "long", "aliased", "titled" }) do
    local session = after[panes[name]]
    if session then
      local text = name .. "-live"
      local ok, err = backend.send(session, text)
      check("send to " .. name, ok ~= nil, err)
      ok, err = backend.submit(session)
      check("submit to " .. name, ok ~= nil, err)
      local got = vim.wait(1500, function()
        return screen(panes[name]):find("got:" .. text, 1, true) ~= nil
      end, 100)
      check(name .. " read the text", got, screen(panes[name]))
    end
  end
  check("no paste buffer is left", tmux("list-buffers") == "", tmux("list-buffers"))

  -- The started row: the plugin's own start, as if nvim ran in the first window's pane of the private server. tmux runs
  -- the one-word command through its default shell, which the run set to dash.
  vim.env.TMUX, vim.env.TMUX_PANE = sock .. ",0,0", os.getenv("SKU_MAIN_PANE")
  check("inside() with TMUX naming the private server", backend.inside() == true)
  observe("default-shell", (tmux("show-options", "-gv", "default-shell")))
  local started, start_err = registry.start(require("sidekick-ultra.tools").get("started"))
  check("start a one-word tool", started ~= nil, start_err)
  if started then
    local session
    vim.wait(3000, function()
      session = listed()[started.pane]
      return session ~= nil
    end, 100)
    check("the started tool is a session", session ~= nil, listed())
    if session then
      observe("started: root pid, session pid", { started.pid, session.pid })
      check("the shell exec'd the tool: it is the pane's own process", session.pid == started.pid, session)
      local ok, err = backend.send(session, "started-live")
      check("send to started", ok ~= nil, err)
      ok, err = backend.submit(session)
      check("submit to started", ok ~= nil, err)
      local got = vim.wait(1500, function()
        return screen(started.pane):find("got:started-live", 1, true) ~= nil
      end, 100)
      check("started read the text", got, screen(started.pane))
    end
  end
end

local ok, err = pcall(run)
if not ok then
  log("FAIL driver error: " .. tostring(err))
end
log("DONE")
vim.cmd("qa!")
EOF

# --- server and panes ----------------------------------------------------------------------------------------------
# The first window is a plain shell that holds the session; each row is a window of its own. default-command keeps the
# typed windows non-login, so no profile puts host directories in front of the stubs.
MAIN_PANE=$(tm new-session -d -s main -x 200 -y 50 -c "$R/work" -P -F '#{pane_id}' /bin/sh)
tm set-option -g default-command /bin/sh
tm set-option -g default-shell /bin/dash
own_window() { tm new-window -d -t main: -c "$R/work" -P -F '#{pane_id}' -- "$@"; }
typed_window() {
  p=$(tm new-window -d -t main: -c "$R/work" -P -F '#{pane_id}')
  tm send-keys -t "$p" -l "$1"
  tm send-keys -t "$p" Enter
  echo "$p"
}
P_OWN=$(own_window "$R/bin/plainstub" "$R/loop.sh")
P_TYPED=$(typed_window "plainstub $R/loop.sh")
P_BG=$(typed_window "plainstub $R/idle.sh & sleep 600")
P_SUSP=$(typed_window "plainstub $R/loop.sh")
P_INNER=$(typed_window "inner")
P_NOJC=$(typed_window "set +m; plainstub $R/idle.sh & sleep 600")
P_AGAIN=$(typed_window "plainstub $R/loop.sh")
sleep 1
tm send-keys -t "$P_AGAIN" C-z
sleep 1
# The suspended copy's pid, for the driver: the one plainstub below the pane's shell so far.
AGAIN_ROOT=$(tm display-message -p -t "$P_AGAIN" '#{pane_pid}')
AGAIN_FIRST=$(pgrep -P "$AGAIN_ROOT" | head -n 1)
case "$AGAIN_FIRST" in [0-9]*) ;; *) die "could not read the suspended copy's pid in $P_AGAIN" ;; esac
tm send-keys -t "$P_AGAIN" -l "plainstub $R/loop.sh"
tm send-keys -t "$P_AGAIN" Enter
P_LONG=$(own_window "$R/bin/averyverylongtoolname" "$R/loop.sh")
P_ALIASED=$(own_window "$BASH_BIN" -c "exec -a foo $R/bin/aliasstub $R/loop.sh")
P_TITLED=$(own_window "$NODE_BIN" "$R/titled.js")
# A shell without job control with a job typed with & that reads the terminal, left at its prompt. The shell gets two
# words (-i), so tmux runs it as argv and it is the pane's own process: one word would go through dash's -c, which forks.
shell_window() {
  p=$(tm new-window -d -t main: -c "$R/work" -P -F '#{pane_id}' -- "$1" -i)
  sleep 2
  tm send-keys -t "$p" -l "$2"
  tm send-keys -t "$p" Enter
  echo "$p"
}
P_FISHNOJC=$(shell_window "$FISH_BIN" "status job-control none; plainstub $R/loop.sh &")
P_BASHTTY=$(shell_window "$BASH_BIN" "set +m; plainstub $R/loop.sh <&2 &")
P_NPX=$(own_window "$R/bin/npx" toolstub)
P_WRAPPED=$(own_window /bin/sh -c "plainstub $R/loop.sh; :")
if [ "$OS" = Linux ]; then
  P_STARTPATH=$(tm new-window -d -t main: -c "$R/startdir" -P -F '#{pane_id}' -- \
    "$R/bin/startpathstub" "$R/startpath.pl" "$R/elsewhere")
else
  /usr/bin/hdiutil create -quiet -size 4m -fs HFS+ -volname skulive "$R/tmp/startpath.dmg" || die "hdiutil create failed"
  MNT=$(/usr/bin/hdiutil attach -nobrowse -mountrandom "$R" "$R/tmp/startpath.dmg" 2>/dev/null |
    awk -F '\t' '$NF ~ /dmg\./ { print $NF }' | tail -n 1)
  case "$MNT" in /*/dmg.*) ;; *) die "could not read the disk image's mount point: '$MNT'" ;; esac
  P_STARTPATH=$(tm new-window -d -t main: -c "$R/startdir" -P -F '#{pane_id}' -- \
    "$R/bin/startpathstub" "$R/startpath.sh" "$MNT")
  sleep 2
  say hdiutil detach -force "$MNT"
  /usr/bin/hdiutil detach -force "$MNT" >/dev/null 2>&1 || die "hdiutil detach failed"
  MNT=
fi
PANES="own=$P_OWN typed=$P_TYPED background=$P_BG suspended=$P_SUSP inner=$P_INNER nojc=$P_NOJC again=$P_AGAIN"
PANES="$PANES long=$P_LONG aliased=$P_ALIASED titled=$P_TITLED fishnojc=$P_FISHNOJC bashtty=$P_BASHTTY npx=$P_NPX"
PANES="$PANES wrapped=$P_WRAPPED startpath=$P_STARTPATH"
for pair in main=$MAIN_PANE $PANES; do
  case "${pair#*=}" in %[0-9]*) ;; *) die "could not read a pane id from tmux: '$pair'" ;; esac
done
echo "platform: $(uname -sr), $("$TMUX_BIN" -V), $("$NVIM" --version | head -n 1), node $("$NODE_BIN" --version)"
echo "locale: LANG=${SKU_LIVE_LANG:-(unset)}, no LC_ALL or LC_CTYPE"
echo "panes: $PANES"
sleep 4
# The job of each shell row: the plainstub below the pane's shell.
JOBS=""
for row in fishnojc=$P_FISHNOJC bashtty=$P_BASHTTY; do
  root=$(tm display-message -p -t "${row#*=}" '#{pane_pid}')
  job=$(pgrep -P "$root" | head -n 1)
  case "$job" in [0-9]*) ;; *) die "could not read the job's pid in ${row%%=*}" ;; esac
  [ "$(ps -o pgid= -p "$job" | tr -d ' ')" = "$(ps -o pgid= -p "$root" | tr -d ' ')" ] || die "the job of ${row%%=*} is not in its shell's group"
  JOBS="$JOBS ${row%%=*}=$job"
done
record_started
record_npx_tool
[ -n "$NPX_TOOL" ] || die "could not read the npx row's tool below npm"

say nvim "(headless, output $R/out/drive.txt)"
tm_env SKU_REPO="$REPO" SKU_OUT="$R/out/drive.txt" SKU_SOCK="$SOCK" SKU_PANES="$PANES" SKU_AGAIN_FIRST="$AGAIN_FIRST" \
  SKU_MAIN_PANE="$MAIN_PANE" SKU_JOBS="$JOBS" SKU_START_DIR="$R/startdir" \
  /usr/bin/perl -e 'alarm 120; exec @ARGV' -- "$NVIM" --headless -u NONE -i NONE -l "$R/drive.lua" || true

fail=0
cat "$R/out/drive.txt" 2>/dev/null || {
  echo "FAIL no output"
  fail=1
}
if grep -q '^FAIL' "$R/out/drive.txt" 2>/dev/null; then fail=1; fi
grep -q '^DONE' "$R/out/drive.txt" 2>/dev/null || fail=1
if [ "$fail" = 0 ]; then
  echo "LIVE tmux foreground: all checks passed"
else
  echo "LIVE tmux foreground: FAILED"
fi
exit "$fail"
