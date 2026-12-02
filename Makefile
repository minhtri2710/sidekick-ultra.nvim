.PHONY: fmt lint test test-floor check

fmt:
	stylua --check lua tests

lint:
	selene lua tests

# The acceptance lanes ignore SKU_SPEC (the dev filter in tests/minit.lua).
test:
	env -u SKU_SPEC scripts/test

NVIM_FLOOR ?= $(CURDIR)/.tests/nvim-0.11/nvim-macos-arm64/bin/nvim

test-floor:
	env -u SKU_SPEC NVIM="$(NVIM_FLOOR)" scripts/test

check: fmt lint test
