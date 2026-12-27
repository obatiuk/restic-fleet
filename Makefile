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
EXTDIR := $(LIBDIR)/extensions
CMDDIR := $(LIBDIR)/commands
DATADIR ?= $(PREFIX)/share
BASHCOMPDIR := $(DATADIR)/bash-completion/completions
ZSHCOMPDIR := $(DATADIR)/zsh/site-functions
FISHCOMPDIR := $(DATADIR)/fish/vendor_completions.d

ALL_EXTENSIONS := hooks mqtt nm-online notify scheduler
EXTENSIONS ?= $(ALL_EXTENSIONS)

ALL_COMMANDS := units
COMMANDS ?= $(ALL_COMMANDS)

ALL_COMPLETIONS := bash zsh fish
COMPLETIONS ?= $(ALL_COMPLETIONS)

TOOLS_DIR ?= $(CURDIR)/.tools
TEST_FILTER ?=
BATS_JOBS ?=

RPMBUILD ?= rpmbuild
RPMLINT ?= rpmlint
FEDORA_REVIEW ?= fedora-review
COPR_CLI ?= copr-cli
COPR_CONFIG ?=
COPR_PROJECT ?=
SPEC_FILE ?= packaging/rpm/restic-fleet.spec
RPM_OUT_DIR ?= $(CURDIR)/.tmp/rpm

EXTENSION_FILES := $(sort $(wildcard src/lib/extensions/*.sh))

TEST_HELPERS := $(sort $(wildcard tests/helpers/*.sh tests/helpers/*.bash))

EXAMPLE_CONFIGS := $(sort $(wildcard \
	docs/examples/*/.env.restic.* \
	docs/examples/*/.env.mqtt.* \
	docs/examples/*/.conf.backup.* \
	docs/examples/*/.conf.restic-fleet))

TEST_BATS := $(sort $(wildcard tests/test_*.bats))

SHELL_FILES := $(sort src/bin/restic-fleet $(EXTENSION_FILES) \
	src/share/bash-completion/completions/restic-fleet \
	$(wildcard build/*.sh src/lib/commands/units/*.sh) $(TEST_HELPERS) $(EXAMPLE_CONFIGS))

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

define restorecon-dir
if [ -z "$(DESTDIR)" ] && [ -d "$(strip $(1))" ] && \
	command -v restorecon >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
	restorecon -RF "$(strip $(1))" 2>/dev/null || true
fi
endef

########################################################################################################################
#
# Toolchain
#
##@ Build

.PHONY: bootstrap-bats
bootstrap-bats: build/bootstrap-bats.sh ## Install pinned bats-core and helper libraries into .tools/
	@./$< --prefix "$(TOOLS_DIR)"

.PHONY: bootstrap-ast-grep
bootstrap-ast-grep: build/bootstrap-ast-grep.sh ## Install pinned ast-grep binary into .tools/bin/
	@./$< --prefix "$(TOOLS_DIR)"

########################################################################################################################
#
# Installation
#
##@ Build

.PHONY: install-core
install-core: src/bin/restic-fleet ## Install standalone restic-fleet binary into PREFIX/bin
	@_dst="$(DESTDIR)$(BINDIR)/restic-fleet"
	cmp -s "$<" "$${_dst}" 2>/dev/null \
		|| { install -d "$(DESTDIR)$(BINDIR)" && install -m 0755 "$<" "$${_dst}"; }
	$(call restorecon-dir,$(DESTDIR)$(BINDIR))

.PHONY: install-extensions
install-extensions: $(addprefix install-ext-,$(EXTENSIONS)) ## Install selected optional extensions
	@$(call restorecon-dir,$(DESTDIR)$(EXTDIR))

.PHONY: $(addprefix install-ext-,$(ALL_EXTENSIONS))
$(addprefix install-ext-,$(ALL_EXTENSIONS)): install-ext-%: src/lib/extensions/%.sh
	@_dst="$(DESTDIR)$(EXTDIR)/$*.sh"
	cmp -s "$<" "$${_dst}" 2>/dev/null \
		|| { install -d "$(DESTDIR)$(EXTDIR)" && install -m 0644 "$<" "$${_dst}"; }

.PHONY: install-commands
install-commands: $(addprefix install-cmd-,$(COMMANDS)) ## Install selected optional CLI commands
	@$(call restorecon-dir,$(DESTDIR)$(CMDDIR))

.PHONY: $(addprefix install-cmd-,$(ALL_COMMANDS))
$(addprefix install-cmd-,$(ALL_COMMANDS)): install-cmd-%: src/lib/commands/%
	@while IFS= read -r _f; do
		_dst="$(DESTDIR)$(CMDDIR)/$${_f#src/lib/commands/}"
		if [ -x "$${_f}" ]; then _mode=0755; else _mode=0644; fi
		cmp -s "$${_f}" "$${_dst}" 2>/dev/null \
			|| { install -d "$${_dst%/*}" && install -m "$${_mode}" "$${_f}" "$${_dst}"; }
	done < <(find "$<" -type f | sort)

.PHONY: install-completions
install-completions: $(addprefix install-comp-,$(COMPLETIONS)) ## Install selected optional shell completions

.PHONY: $(addprefix install-comp-,$(ALL_COMPLETIONS))
install-comp-bash: src/share/bash-completion/completions/restic-fleet
	@_dst="$(DESTDIR)$(BASHCOMPDIR)/restic-fleet"
	cmp -s "$<" "$${_dst}" 2>/dev/null \
		|| { install -d "$(DESTDIR)$(BASHCOMPDIR)" && install -m 0644 "$<" "$${_dst}"; }
	$(call restorecon-dir,$(DESTDIR)$(BASHCOMPDIR))

install-comp-zsh: src/share/zsh/site-functions/_restic-fleet
	@_dst="$(DESTDIR)$(ZSHCOMPDIR)/_restic-fleet"
	cmp -s "$<" "$${_dst}" 2>/dev/null \
		|| { install -d "$(DESTDIR)$(ZSHCOMPDIR)" && install -m 0644 "$<" "$${_dst}"; }
	$(call restorecon-dir,$(DESTDIR)$(ZSHCOMPDIR))

install-comp-fish: src/share/fish/vendor_completions.d/restic-fleet.fish
	@_dst="$(DESTDIR)$(FISHCOMPDIR)/restic-fleet.fish"
	cmp -s "$<" "$${_dst}" 2>/dev/null \
		|| { install -d "$(DESTDIR)$(FISHCOMPDIR)" && install -m 0644 "$<" "$${_dst}"; }
	$(call restorecon-dir,$(DESTDIR)$(FISHCOMPDIR))

########################################################################################################################
#
# Packaging
#
##@ Packaging

.PHONY: srpm
srpm: .copr/Makefile $(SPEC_FILE) ## Build source RPM into RPM_OUT_DIR using .copr/Makefile
	@if ! command -v "$(RPMBUILD)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(RPMBUILD)" >&2
		exit 1
	fi
	$(MAKE) -f "$<" srpm outdir="$(RPM_OUT_DIR)/SRPMS" spec="$(SPEC_FILE)" RPMBUILD="$(RPMBUILD)"

.PHONY: rpm-build
rpm-build: $(SPEC_FILE) ## Build source and binary RPMs into RPM_OUT_DIR
	@if ! command -v "$(RPMBUILD)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(RPMBUILD)" >&2
		exit 1
	fi
	_name="$$(awk '$$1 == "Name:" { print $$2; exit }' "$<")"
	_version="$$(awk '$$1 == "Version:" { print $$2; exit }' "$<")"
	if [ -z "$${_name}" ] || [ -z "$${_version}" ]; then
		printf 'ERROR: failed to parse Name or Version from %s\n' "$<" >&2
		exit 1
	fi
	_prefix="$${_name}-v$${_version}"
	mkdir -p -- "$(RPM_OUT_DIR)/SOURCES" "$(RPM_OUT_DIR)/SPECS"
	_topdir="$$(cd -- "$(RPM_OUT_DIR)" && pwd)"
	git archive --format=tar --prefix="$${_prefix}/" HEAD \
		| gzip -n -9 >"$${_topdir}/SOURCES/$${_prefix}.tar.gz"
	cp -- "$<" "$${_topdir}/SPECS/$$(basename -- "$<")"
	"$(RPMBUILD)" --define "_topdir $${_topdir}" -ba "$${_topdir}/SPECS/$$(basename -- "$<")"

.PHONY: rpm-lint
rpm-lint: $(SPEC_FILE) ## Run rpmlint against the spec file and any built RPM artifacts
	@if ! command -v "$(RPMLINT)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(RPMLINT)" >&2
		exit 1
	fi
	_targets=("$<")
	for _rpm in "$(RPM_OUT_DIR)"/SRPMS/*.src.rpm "$(RPM_OUT_DIR)"/RPMS/*/*.rpm; do
		if [ -f "$${_rpm}" ]; then
			_targets+=("$${_rpm}")
		fi
	done
	"$(RPMLINT)" "$${_targets[@]}"

.PHONY: rpm-review
rpm-review: srpm ## Run fedora-review on the generated source RPM (requires mock group)
	@if ! command -v "$(FEDORA_REVIEW)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(FEDORA_REVIEW)" >&2
		exit 1
	fi
	_srpm=""
	for _f in "$(RPM_OUT_DIR)"/SRPMS/*.src.rpm; do
		if [ -f "$${_f}" ]; then
			if [ -z "$${_srpm}" ] || [ "$${_f}" -nt "$${_srpm}" ]; then
				_srpm="$${_f}"
			fi
		fi
	done
	if [ -z "$${_srpm}" ]; then
		printf 'ERROR: no .src.rpm found in %s/SRPMS\n' "$(RPM_OUT_DIR)" >&2
		exit 1
	fi
	_srpm="$$(cd -- "$$(dirname -- "$${_srpm}")" && pwd)/$$(basename -- "$${_srpm}")"
	mkdir -p -- "$(RPM_OUT_DIR)/review"
	cd -- "$(RPM_OUT_DIR)/review"
	"$(FEDORA_REVIEW)" --rpm-spec -n "$${_srpm}"

.PHONY: copr-build
copr-build: srpm ## Submit source RPM to Fedora Copr (requires COPR_PROJECT)
	@if ! command -v "$(COPR_CLI)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(COPR_CLI)" >&2
		exit 1
	fi
	if [ -z "$(COPR_PROJECT)" ]; then
		printf 'ERROR: COPR_PROJECT must be set (for example, COPR_PROJECT=<user>/restic-fleet)\n' >&2
		exit 1
	fi
	_srpm=""
	for _f in "$(RPM_OUT_DIR)"/SRPMS/*.src.rpm; do
		if [ -f "$${_f}" ]; then
			if [ -z "$${_srpm}" ] || [ "$${_f}" -nt "$${_srpm}" ]; then
				_srpm="$${_f}"
			fi
		fi
	done
	if [ -z "$${_srpm}" ]; then
		printf 'ERROR: no .src.rpm found in %s/SRPMS\n' "$(RPM_OUT_DIR)" >&2
		exit 1
	fi
	_args=()
	if [ -n "$(COPR_CONFIG)" ]; then
		_args+=(--config "$(COPR_CONFIG)")
	fi
	"$(COPR_CLI)" $${_args[@]+"$${_args[@]}"} build "$(COPR_PROJECT)" "$${_srpm}"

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

########################################################################################################################
#
# Main Targets
#
##@ Bootstrap & General

install: install-core install-extensions install-commands install-completions ## Install binary, libs, and completions

uninstall: ## Remove installed restic-fleet binary, extensions, commands, and completions
	@rm -f -- "$(DESTDIR)$(BINDIR)/restic-fleet"
	for _f in $(EXTENSION_FILES); do
		rm -f -- "$(DESTDIR)$(EXTDIR)/$${_f#src/lib/extensions/}"
	done
	while IFS= read -r _f; do
		rm -f -- "$(DESTDIR)$(CMDDIR)/$${_f#src/lib/commands/}"
	done < <(find src/lib/commands -type f | sort)
	rm -f -- "$(DESTDIR)$(BASHCOMPDIR)/restic-fleet" \
		"$(DESTDIR)$(ZSHCOMPDIR)/_restic-fleet" \
		"$(DESTDIR)$(FISHCOMPDIR)/restic-fleet.fish"
	if [ -d "$(DESTDIR)$(CMDDIR)" ]; then
		find "$(DESTDIR)$(CMDDIR)" -depth -type d -exec rmdir -- {} + 2>/dev/null || true
	fi
	rmdir -- "$(DESTDIR)$(EXTDIR)" "$(DESTDIR)$(LIBDIR)" 2>/dev/null || true
	rmdir -- "$(DESTDIR)$(BASHCOMPDIR)" "$(DESTDIR)$(DATADIR)/bash-completion" \
		"$(DESTDIR)$(ZSHCOMPDIR)" "$(DESTDIR)$(DATADIR)/zsh" \
		"$(DESTDIR)$(FISHCOMPDIR)" "$(DESTDIR)$(DATADIR)/fish" \
		"$(DESTDIR)$(DATADIR)" 2>/dev/null || true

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
	printf 'EXTDIR=%s\n' "$(EXTDIR)"
	printf 'CMDDIR=%s\n' "$(CMDDIR)"
	printf 'DATADIR=%s\n' "$(DATADIR)"
	printf 'BASHCOMPDIR=%s\n' "$(BASHCOMPDIR)"
	printf 'ZSHCOMPDIR=%s\n' "$(ZSHCOMPDIR)"
	printf 'FISHCOMPDIR=%s\n' "$(FISHCOMPDIR)"
	printf 'EXTENSIONS=%s\n' "$(EXTENSIONS)"
	printf 'COMMANDS=%s\n' "$(COMMANDS)"
	printf 'COMPLETIONS=%s\n' "$(COMPLETIONS)"
	printf 'TOOLS_DIR=%s\n' "$(TOOLS_DIR)"
	printf 'TEST_FILTER=%s\n' "$(TEST_FILTER)"
	printf 'BATS_JOBS=%s\n' "$(BATS_JOBS)"
	printf 'RPMBUILD=%s\n' "$(RPMBUILD)"
	printf 'RPMLINT=%s\n' "$(RPMLINT)"
	printf 'FEDORA_REVIEW=%s\n' "$(FEDORA_REVIEW)"
	printf 'COPR_CLI=%s\n' "$(COPR_CLI)"
	printf 'COPR_CONFIG=%s\n' "$(COPR_CONFIG)"
	printf 'COPR_PROJECT=%s\n' "$(COPR_PROJECT)"
	printf 'SPEC_FILE=%s\n' "$(SPEC_FILE)"
	printf 'RPM_OUT_DIR=%s\n' "$(RPM_OUT_DIR)"
	printf 'EXAMPLE_CONFIGS=%s\n' "$(strip $(EXAMPLE_CONFIGS))"
	printf 'SHELL_FILES=%s\n' "$(strip $(SHELL_FILES))"
	printf 'TEST_BATS=%s\n' "$(strip $(TEST_BATS))"

.PHONY: install uninstall check help print-vars
