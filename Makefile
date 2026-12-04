.PHONY: fmt lint test test-floor check

fmt:
	stylua --check lua tests

lint:
	selene lua tests

# The acceptance lanes ignore SKU_SPEC (the dev filter in tests/minit.lua).
test:
	env -u SKU_SPEC scripts/test

# Without NVIM_FLOOR, scripts/nvim-floor fetches Neovim 0.11.2 into .tests/.
test-floor:
	nvim='$(NVIM_FLOOR)'; [ -n "$$nvim" ] || nvim=$$(scripts/nvim-floor) || exit 1; env -u SKU_SPEC NVIM="$$nvim" scripts/test

check: fmt lint test
