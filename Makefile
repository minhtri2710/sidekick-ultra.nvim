.PHONY: fmt lint typecheck test test-floor check

fmt:
	stylua --check lua tests

# shellcheck at warning and above on every shell script: a real defect (as SC2337, a pipe's status under pipefail)
# fails, while its info notes stay out of the gate.
SHELL_SCRIPTS = scripts/nvim-floor scripts/test tests/bin/herdr tests/bin/rex tests/bin/tmux tests/bin/zellij tests/live/*.sh

lint:
	selene lua tests
	shellcheck -S warning $(SHELL_SCRIPTS)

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
