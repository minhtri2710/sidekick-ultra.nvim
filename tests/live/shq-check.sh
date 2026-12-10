#!/usr/bin/env bash
# Checks tests/live/shq.bash against each POSIX sh given (default /bin/sh; dash on Ubuntu, bash in posix mode on
# macOS): every value comes back from the quoted text as the same word, and as the value of a NAME=value assignment.
# The values hold what a path or an argument can: spaces, $ and command substitutions, single quotes, newlines in the
# middle and at the end. A control proves the comparison can fail: a value in double quotes, where sh expands $HOME.
# Part of make lint.
case "${BASH_VERSION:-}:${SHELLOPTS:-}" in
  :* | *posix*)
    echo "refusing: run tests/live/shq-check.sh as a file or with bash, not with sh" >&2
    exit 2
    ;;
esac
set -o posix
set -eu

here=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source-path=SCRIPTDIR source=shq.bash
. "$here/shq.bash"

[ $# -gt 0 ] || set -- /bin/sh
nl=$'\n'
values=(plain "two words" "  lead and trail  " "it's" "a'b''c" "''" "mid${nl}line" "ends with a newline${nl}"
  "${nl}" "" "-n" "x=y" 'back\slash' "*" "tab	x" "semi;colon&amp|pipe" "!bang")
# shellcheck disable=SC2016 # these are the literal values: the $ must reach sh unexpanded
values+=('dollar $HOME' 'subst $(echo no) and `echo no`' '${nl}' '"double" quotes')
fail=0 text='' assign=''
for sh in "$@"; do
  for value in "${values[@]}"; do
    shq text "$value" "V=$value"
    shq assign "V=$value"
    if shq_same "$sh" "$text" "$value" "V=$value" &&
      [ "$("$sh" -c "$assign; printf '%s' \"\$V\"" | od -An -tx1)" = "$(printf '%s' "$value" | od -An -tx1)" ]; then
      echo "PASS $sh: $(printf '%q' "$value")"
    else
      echo "FAIL $sh: $(printf '%q' "$value") was quoted as: $text"
      fail=1
    fi
  done
  # Control: double quotes leave $HOME to sh, so the word read back differs.
  # shellcheck disable=SC2016 # the $HOME is for sh to expand
  if shq_same "$sh" '"dollar $HOME"' 'dollar $HOME'; then
    echo "FAIL $sh: control: a double-quoted \$HOME compared equal, so the comparison cannot fail"
    fail=1
  else
    echo "PASS $sh: control: a double-quoted \$HOME does not read back"
  fi
done
[ "$fail" = 0 ] && echo "shq-check: PASS" || echo "shq-check: FAIL"
exit "$fail"
