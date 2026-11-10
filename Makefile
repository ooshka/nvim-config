NVIM ?= nvim
SPECS ?= tests

.PHONY: test
test:
	$(NVIM) --headless --noplugin -u tests/minimal_init.lua \
		-c "PlenaryBustedDirectory $(SPECS) {minimal_init = 'tests/minimal_init.lua', sequential = true}"
