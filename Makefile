NVIM ?= nvim
LUALS ?= lua-language-server

.PHONY: test coverage deps fmt fmt-check typecheck check hooks

deps/mini.test:
	git clone --filter=blob:none --depth 1 https://github.com/nvim-mini/mini.test deps/mini.test

deps: deps/mini.test

# state and cache go to a throwaway directory, so the suite never touches the
# developer's own recent-projects list or download cache
test: deps
	@tmp=$$(mktemp -d) && mkdir -m 700 $$tmp/run && \
	XDG_STATE_HOME=$$tmp/state XDG_CACHE_HOME=$$tmp/cache XDG_RUNTIME_DIR=$$tmp/run \
	$(NVIM) --headless -u tests/minimal_init.lua -l scripts/test.lua; \
	code=$$?; rm -rf $$tmp; exit $$code

# line coverage of lua/ and plugin/ by the test suite; details in coverage.txt
coverage: deps
	@OUTPOST_COVERAGE=1 $(MAKE) --no-print-directory test

fmt:
	stylua lua plugin remote scripts tests

fmt-check:
	stylua --check lua plugin remote scripts tests

# type check with lua-language-server, against the annotations of $(NVIM)'s
# own runtime; any warning fails
typecheck:
	@log=$$(mktemp -d) && \
	VIMRUNTIME=$$($(NVIM) --clean --headless -c 'lua io.stdout:write(vim.env.VIMRUNTIME)' -c q 2>&1) \
	$(LUALS) --check . --checklevel=Warning --logpath=$$log --metapath=$$log/meta; \
	code=$$?; rm -rf $$log; exit $$code

# what the pre-commit hook runs
check: fmt-check typecheck

# run `make check` before every commit in this clone
hooks:
	git config core.hooksPath .githooks
