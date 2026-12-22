########################################################################################################################
#
# Configuration
#
# makefile-profile: app

ifneq ($(firstword $(sort 4.0 $(MAKE_VERSION))),4.0)
$(error GNU Make 4+ required (found $(MAKE_VERSION)); install GNU Make 4+ and run gmake or /opt/bin/make)
endif

MAKEFLAGS += --no-builtin-rules --no-builtin-variables --warn-undefined-variables
.DELETE_ON_ERROR:
.SUFFIXES:
.DEFAULT_GOAL := help

SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -eu -o pipefail -c

DESTDIR ?=
PREFIX ?= /usr/local
BINDIR := $(PREFIX)/bin
LIBDIR := $(PREFIX)/lib/restic-fleet

CONFIG ?=
WORKDIR ?= $(CURDIR)
TOOLS_DIR ?= $(CURDIR)/.tools
TEST_FILTER ?=
BATS_JOBS ?=

BIN_SCRIPTS := $(sort $(wildcard src/bin/*))
LIB_SCRIPTS := $(sort $(wildcard src/lib/*.sh))
HELPER_SCRIPTS := $(sort $(wildcard build/*.sh scripts/*.sh scripts/units/*.sh))
TEST_HELPERS := $(sort $(wildcard tests/helpers/*.sh tests/helpers/*.bash))
EXAMPLE_CONFIGS := $(sort $(wildcard \
	docs/examples/*/.env.*.example \
	docs/examples/*/.conf.backup.* \
	docs/examples/*/.conf.restic-fleet))
TEST_BATS := $(sort $(wildcard tests/test_*.bats))
SHELL_FILES := $(strip $(BIN_SCRIPTS) $(LIB_SCRIPTS) \
	$(HELPER_SCRIPTS) $(TEST_HELPERS) $(EXAMPLE_CONFIGS))

INSTALL_DIRS := $(DESTDIR)$(BINDIR) $(DESTDIR)$(LIBDIR)
BIN_TARGETS := $(patsubst src/bin/%,$(DESTDIR)$(BINDIR)/%,$(BIN_SCRIPTS))
LIB_TARGETS := $(patsubst src/lib/%.sh,$(DESTDIR)$(LIBDIR)/%.sh,$(LIB_SCRIPTS))

UNIT_ACTIONS := install uninstall check enable disable status

# Lazily evaluated test runner knobs so non-test targets pay zero subshell cost
BATS_BIN = $(shell [ -x "$(TOOLS_DIR)/bin/bats" ] && printf '%s' "$(TOOLS_DIR)/bin/bats" \
	|| command -v bats 2>/dev/null || true)
DETECTED_JOBS = $(shell nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null \
	|| getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
EFFECTIVE_BATS_JOBS = $(if $(strip $(BATS_JOBS)),$(strip $(BATS_JOBS)),$(DETECTED_JOBS))
HAS_LOCK = $(shell (command -v flock || command -v shlock) >/dev/null 2>&1 && echo 1 || true)
HAS_GNU_PARALLEL = $(shell command -v parallel >/dev/null 2>&1 \
	&& parallel --version 2>/dev/null | grep -q 'GNU parallel' && echo 1 || true)
HAS_RUSH = $(shell command -v rush >/dev/null 2>&1 && echo 1 || true)
BATS_PARALLEL_ARGS = $(strip $(if $(and $(HAS_LOCK),$(filter-out 0 1,$(EFFECTIVE_BATS_JOBS))), \
	$(if $(HAS_GNU_PARALLEL),-j $(EFFECTIVE_BATS_JOBS), \
	$(if $(HAS_RUSH),-j $(EFFECTIVE_BATS_JOBS) --parallel-binary-name rush))))
BATS_FILTER_ARGS = $(if $(TEST_FILTER),-f '$(subst ','\'',$(TEST_FILTER))')

########################################################################################################################
#
# Functions
#

define unit-target
$(eval _action := $(strip $(1)))
.PHONY: $(_action)-units
$(_action)-units: scripts/manage-units.sh
	@$$(if $$(CONFIG),,$$(error CONFIG=<path/to/.conf.restic-fleet> is required))
	./$$< $(_action) --config "$$(CONFIG)" --workdir "$$(WORKDIR)" --prefix "$$(PREFIX)" --destdir "$$(DESTDIR)"
endef

########################################################################################################################
#
# Toolchain
#
##@ Build

.PHONY: bootstrap-bats
bootstrap-bats: build/bootstrap-bats.sh ## Install pinned bats-core and helper libraries into .tools/
	@./$< --prefix "$(TOOLS_DIR)"

########################################################################################################################
#
# Packages & Services
#
##@ Build

$(INSTALL_DIRS):
	@install -d "$@"

$(BIN_TARGETS): $(DESTDIR)$(BINDIR)/%: src/bin/% | $(DESTDIR)$(BINDIR)
	@cmp -s "$<" "$@" 2>/dev/null || install -m 0755 "$<" "$@"

$(LIB_TARGETS): $(DESTDIR)$(LIBDIR)/%.sh: src/lib/%.sh | $(DESTDIR)$(LIBDIR)
	@cmp -s "$<" "$@" 2>/dev/null || install -m 0644 "$<" "$@"

.PHONY: install-scripts
install-scripts: $(BIN_TARGETS) $(LIB_TARGETS) ## Install restic-fleet scripts and libraries into PREFIX
	@if [ -z "$(DESTDIR)" ] && command -v restorecon >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
		restorecon -RF "$(DESTDIR)$(BINDIR)" "$(DESTDIR)$(LIBDIR)" 2>/dev/null || true
	fi

install-units: ## Render, validate, and install scheduler units from CONFIG
uninstall-units: ## Disable and remove managed scheduler units for CONFIG

########################################################################################################################
#
# Verification
#
##@ Verification

.PHONY: lint
lint: $(SHELL_FILES) ## Run shellcheck across repository shell scripts
	@$(if $(strip $^),,$(error no shell scripts found to lint))
	shellcheck -x $^

.PHONY: fmt-check
fmt-check: $(SHELL_FILES) ## Verify shell script formatting with shfmt
	@$(if $(strip $^),,$(error no shell scripts found to format-check))
	shfmt -d $^

.PHONY: check-pii
check-pii: build/check-pii.sh ## Scan repository files for PII, internal domains, and secrets
	@./$<

.PHONY: test
test: $(TEST_BATS) ## Run isolated unit test suite
	@$(if $(strip $^),,$(error no .bats test files found under tests/))
	$(if $(BATS_BIN),,$(error bats missing; run 'make bootstrap-bats' (prefix $(TOOLS_DIR)) or install on PATH))
	$(if $(BATS_JOBS),$(if $(shell printf '%s\n' '$(subst ','\'',$(BATS_JOBS))' \
		| grep -Eq '^[1-9][0-9]*$$' && echo ok),,$(error BATS_JOBS must be a positive integer)))
	printf '==> %s\n' "$(BATS_BIN)"
	if [ -d "$(TOOLS_DIR)/lib" ]; then
		export BATS_LIB_PATH="$(TOOLS_DIR)/lib$${BATS_LIB_PATH:+:$${BATS_LIB_PATH}}"
	fi
	"$(BATS_BIN)" $(BATS_PARALLEL_ARGS) $(BATS_FILTER_ARGS) $^

check-units: ## Verify installed binaries and scheduler units match CONFIG

########################################################################################################################
#
# Lifecycle
#
##@ Lifecycle

enable-units: ## Enable and start declared scheduler timers and triggers
disable-units: ## Stop and disable declared scheduler timers and triggers
status-units: ## Show active status and schedule of managed units

$(foreach action,$(UNIT_ACTIONS),$(eval $(call unit-target,$(action))))

########################################################################################################################
#
# Main Targets
#
##@ Bootstrap & General

install: install-scripts ## Install restic-fleet scripts and libraries

uninstall: $(if $(CONFIG),uninstall-units) ## Remove installed restic-fleet files and optional managed units
	@$(if $(BIN_TARGETS),rm -f -- $(BIN_TARGETS))
	if [ -n "$(PREFIX)" ]; then
		rm -rf -- "$(DESTDIR)$(LIBDIR)"
	fi

check: lint fmt-check check-pii test ## Run all non-mutating lint, formatting, PII, and test checks

help: ## Display this help message
	@awk -F ':.*## ' ' \
		BEGIN { printf "Usage:\n  make \033[36m<target>\033[0m\n" } \
		FNR == 1 { sec = "General" } \
		/^##@ / { sec = substr($$0, 5) } \
		!/^[a-zA-Z0-9_.-]+:([^=].*)?## / { next } \
		!(sec in help) { secs[++n] = sec } \
		{ help[sec] = help[sec] sprintf("  \033[36m%-26s\033[0m %s\n", $$1, $$2) } \
		END { for (i = 1; i <= n; i++) printf "\n\033[1m%s\033[0m\n%s", secs[i], help[secs[i]] }' \
		$(MAKEFILE_LIST)

print-vars: ## Print effective Makefile configuration variables
	@printf 'DESTDIR=%s\n' "$(DESTDIR)"
	printf 'PREFIX=%s\n' "$(PREFIX)"
	printf 'BINDIR=%s\n' "$(BINDIR)"
	printf 'LIBDIR=%s\n' "$(LIBDIR)"
	printf 'CONFIG=%s\n' "$(CONFIG)"
	printf 'WORKDIR=%s\n' "$(WORKDIR)"
	printf 'TOOLS_DIR=%s\n' "$(TOOLS_DIR)"
	printf 'TEST_FILTER=%s\n' "$(TEST_FILTER)"
	printf 'BATS_JOBS=%s\n' "$(BATS_JOBS)"
	printf 'EXAMPLE_CONFIGS=%s\n' "$(strip $(EXAMPLE_CONFIGS))"
	printf 'SHELL_FILES=%s\n' "$(strip $(SHELL_FILES))"
	printf 'TEST_BATS=%s\n' "$(strip $(TEST_BATS))"

.PHONY: install uninstall check help print-vars
