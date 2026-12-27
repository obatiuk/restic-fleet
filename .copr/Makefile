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

REPO_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
outdir ?= $(CURDIR)
spec ?= $(REPO_ROOT)/packaging/rpm/restic-fleet.spec
RPMBUILD ?= rpmbuild

########################################################################################################################
#
# Main Targets
#
##@ Packaging

.PHONY: srpm
srpm: ## Build a source RPM into outdir using the configured spec file
	@_prefix="$$(awk '$$1 == "Name:" { n = $$2 } $$1 == "Version:" { v = $$2 } \
		END { if (!n || !v) exit 1; print n "-v" v }' "$(spec)")"
	_tmp="$$(mktemp -d)"
	trap 'rm -rf -- "$${_tmp}"' EXIT
	mkdir -p -- "$(outdir)"
	_outdir="$$(cd -- "$(outdir)" && pwd)"
	git -C "$(REPO_ROOT)" archive --prefix="$${_prefix}/" HEAD | gzip -n -9 >"$${_tmp}/$${_prefix}.tar.gz"
	"$(RPMBUILD)" -bs --define "_topdir $${_tmp}" --define "_sourcedir $${_tmp}" \
		--define "_srcrpmdir $${_outdir}" "$(spec)"
