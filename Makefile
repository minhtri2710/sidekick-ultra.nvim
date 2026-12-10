.PHONY: fmt lint typecheck test test-floor check

fmt:
	stylua --check lua tests

# shellcheck at its default level on every shell script: any note fails, info and style included. A note that does not
# apply is disabled on its line with the reason beside it; scripts/shellcheck-reasons fails a directive without one.
# -x follows the live scripts' source of tests/live/shq.bash.
SHELL_SCRIPTS = scripts/nvim-floor scripts/shellcheck-reasons scripts/test tests/bin/herdr tests/bin/rex tests/bin/tmux \
  tests/bin/zellij tests/live/*.sh tests/live/shq.bash

# The live scripts are bash, one way for all: each starts with #!/usr/bin/env bash and refuses sh. shq-check reads the
# quoting they type into pane shells back under this host's /bin/sh (dash on Ubuntu).
lint:
	selene lua tests
	shellcheck -x $(SHELL_SCRIPTS)
	scripts/shellcheck-reasons $(SHELL_SCRIPTS)
	for f in tests/live/*.sh; do \
	  [ "$$(head -n 1 "$$f")" = '#!/usr/bin/env bash' ] || { echo "$$f: the first line must be #!/usr/bin/env bash" >&2; exit 1; }; \
	done
	tests/live/shq-check.sh

# lua-language-server checks the LuaCATS annotations of lua/ against the runtime of the nvim on PATH; any warning
# fails. Not $NVIM: inside :terminal Neovim sets it to its own server address.
typecheck:
	rt=$$(nvim --clean --headless -c 'lua io.write(vim.env.VIMRUNTIME)' -c q) || exit 1; \
	  VIMRUNTIME="$$rt" lua-language-server --check=lua --configpath="$$PWD/.luarc.json" --checklevel=Warning --logpath=.tests/luals

# The acceptance lanes ignore SKU_SPEC (the dev filter in tests/minit.lua).
test:
	env -u SKU_SPEC scripts/test

# Without NVIM_FLOOR, scripts/nvim-floor fetches the floor Neovim (health.lua's NVIM_FLOOR) into .tests/.
test-floor:
	nvim='$(NVIM_FLOOR)'; [ -n "$$nvim" ] || nvim=$$(scripts/nvim-floor) || exit 1; env -u SKU_SPEC NVIM="$$nvim" scripts/test

check: fmt lint test
