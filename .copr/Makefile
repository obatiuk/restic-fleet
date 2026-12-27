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
.DEFAULT_GOAL := srpm

SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -eu -o pipefail -c

outdir ?= $(CURDIR)
spec ?= packaging/rpm/restic-fleet.spec
RPMBUILD ?= rpmbuild
REPO_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)

########################################################################################################################
#
# Main Targets
#
##@ Packaging

srpm: ## Build a source RPM into outdir using the configured spec file
	@if ! command -v "$(RPMBUILD)" >/dev/null 2>&1; then
		printf 'ERROR: %s not found on PATH\n' "$(RPMBUILD)" >&2
		exit 1
	fi
	_spec="$(spec)"
	case "$${_spec}" in
	/*) ;;
	*)
		if [ -r "$${_spec}" ]; then
			_spec="$$(pwd)/$${_spec}"
		else
			_spec="$(REPO_ROOT)/$${_spec}"
		fi
		;;
	esac
	if [ ! -r "$${_spec}" ]; then
		printf 'ERROR: spec file is not readable: %s\n' "$(spec)" >&2
		exit 1
	fi
	_name="$$(awk '$$1 == "Name:" { print $$2; exit }' "$${_spec}")"
	_version="$$(awk '$$1 == "Version:" { print $$2; exit }' "$${_spec}")"
	if [ -z "$${_name}" ] || [ -z "$${_version}" ]; then
		printf 'ERROR: failed to parse Name or Version from %s\n' "$${_spec}" >&2
		exit 1
	fi
	_prefix="$${_name}-v$${_version}"
	mkdir -p -- "$(outdir)"
	_outdir="$$(cd -- "$(outdir)" && pwd)"
	_tmp="$$(mktemp -d)"
	trap 'rm -rf -- "$${_tmp}"' EXIT
	git -C "$(REPO_ROOT)" archive --format=tar --prefix="$${_prefix}/" HEAD \
		| gzip -n -9 >"$${_tmp}/$${_prefix}.tar.gz"
	"$(RPMBUILD)" -bs --define "_topdir $${_tmp}" \
		--define "_sourcedir $${_tmp}" --define "_srcrpmdir $${_outdir}" "$${_spec}"

.PHONY: srpm
