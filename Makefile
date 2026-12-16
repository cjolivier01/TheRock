# Copyright Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
#
# Top-level convenience Makefile for TheRock.
#
# This is a thin, optional wrapper around the documented CMake/Ninja workflow
# (see README.md and docs/development/build_system.md). Every target below maps
# onto a plain `cmake`/`ctest`/`build_tools` invocation that can also be run by
# hand; nothing here is required to build the project.
#
# Quick start:
#   make deps         # python venv + submodule sources (destructive, see below)
#   make build        # configure (auto-detects your GPU) and build everything
#   make install      # install build/dist/rocm into $(PREFIX)
#
# Run `make` with no target for the full list.

SHELL := /bin/bash
.DEFAULT_GOAL := print_targets

TOPDIR := $(CURDIR)

################################################################################
# Host platform
################################################################################

UNAME_S := $(shell uname -s 2>/dev/null || echo Unknown)
ifeq ($(OS),Windows_NT)
  HOST_PLATFORM := windows
else ifeq ($(UNAME_S),Linux)
  HOST_PLATFORM := linux
else ifeq ($(UNAME_S),Darwin)
  HOST_PLATFORM := macos
else ifneq ($(filter MINGW% MSYS% CYGWIN%,$(UNAME_S)),)
  HOST_PLATFORM := windows
else
  HOST_PLATFORM := unknown
endif

HOST_ARCH := $(shell uname -m 2>/dev/null || echo unknown)

ifeq ($(HOST_PLATFORM),windows)
  VENV_BIN := Scripts
else
  VENV_BIN := bin
endif

################################################################################
# Knobs (override on the command line, e.g. `make build BUILD_DIR=build-asan`)
################################################################################

PYTHON ?= python3
BUILD_DIR ?= build
PREFIX ?= $(TOPDIR)/install
BUILD_TYPE ?= Release
GENERATOR ?= Ninja
VENV_DIR ?= .venv
SUDO ?= sudo
DOCKER ?= docker
PACKAGE_DIR ?= $(TOPDIR)/output-packages
PORTABLE_OUTPUT_DIR ?= $(TOPDIR)/output-linux-portable

# GPU selection. Set at most one; when both are empty the gfx target of the
# installed GPU is detected (Linux only). Accepts space, comma or semicolon
# separated lists, e.g. AMDGPU_FAMILIES="gfx110X-all gfx94X-all".
AMDGPU_FAMILIES ?=
AMDGPU_TARGETS ?=

# Extra arguments appended verbatim to the matching tool invocation.
CMAKE_ARGS ?=
CTEST_ARGS ?=
FETCH_ARGS ?=

# Compiler cache: 1 enables ccache (configured by build_tools/setup_ccache.py),
# 0 disables it. Defaults to 1 when ccache is on PATH.
CCACHE ?= $(shell command -v ccache >/dev/null 2>&1 && echo 1 || echo 0)

# Forward `make -j N` to the underlying build tool as `-j N`. GNU make
# normalizes -jN/-j N/--jobs=N into a single "-jN" word in MAKEFLAGS; a bare
# "-j" (unlimited) maps to the build tool default. Override with
# `make JOBS=16 ...`.
MAKE_JOBS_FLAG := $(firstword $(filter -j%,$(MAKEFLAGS)))
JOBS ?= $(patsubst -j%,%,$(MAKE_JOBS_FLAG))
JOBS_FLAG := $(if $(strip $(JOBS)),-j $(strip $(JOBS)),)

DIST_DIR := $(BUILD_DIR)/dist/rocm
ARTIFACT_DIR := $(BUILD_DIR)/artifacts
# Written by `cmake --install ... --component rocm`; consumed by `make uninstall`.
INSTALL_MANIFEST := $(BUILD_DIR)/install_manifest_rocm.txt

################################################################################
# Environment helpers
################################################################################

VENV_PATH := $(TOPDIR)/$(VENV_DIR)/$(VENV_BIN)

# Prepended to recipes: activate the in-tree venv when it exists (the build
# needs the python packages from requirements.txt). The test is done in the
# shell, not with $(wildcard), so `make world` sees a venv created earlier in
# the same run.
RUN_ENV := set -euo pipefail; if [ -d "$(VENV_PATH)" ]; then export VIRTUAL_ENV="$(TOPDIR)/$(VENV_DIR)"; export PATH="$(VENV_PATH):$$PATH"; fi;

# ccache needs both the launcher flags at configure time and the environment
# variables printed by setup_ccache.py at compile time.
RUN_CCACHE = $(if $(filter 1,$(CCACHE)),if ! command -v ccache >/dev/null 2>&1; then echo "ERROR: CCACHE=1 but ccache is not on PATH (use CCACHE=0 to build without it)." >&2; exit 2; fi; eval "$$($(PYTHON) '$(TOPDIR)/build_tools/setup_ccache.py')";,)
RUN_BUILD_ENV = $(RUN_ENV) $(RUN_CCACHE)

CCACHE_CMAKE_ARGS = $(if $(filter 1,$(CCACHE)),\
	-DCMAKE_C_COMPILER_LAUNCHER=ccache \
	-DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
	-DCMAKE_HIP_COMPILER_LAUNCHER=ccache,)

################################################################################
# AMDGPU target resolution
################################################################################

empty :=
space := $(empty) $(empty)
comma := ,
semicolon := ;

# Normalize a user-supplied list to the CMake ";" separated form.
to_cmake_list = $(subst $(space),$(semicolon),$(strip $(subst $(comma),$(space),$(subst $(semicolon),$(space),$(1)))))

# Probes the GPUs present on this host, most self-contained source first:
# the KFD topology needs no ROCm install, the rest reuse an existing one.
DETECT_AMDGPU_SH := set -u; targets=""; if [ -d /sys/class/kfd/kfd/topology/nodes ]; then targets=$$(awk '/^gfx_target_version/ { v = $$2 + 0; if (v > 0) printf "gfx%d%x%x\n", int(v / 10000), int(v / 100) % 100, v % 100 }' /sys/class/kfd/kfd/topology/nodes/*/properties 2>/dev/null || true); fi; for tool in rocm_agent_enumerator offload-arch amdgpu-arch; do if [ -n "$$targets" ]; then break; fi; if command -v $$tool >/dev/null 2>&1; then targets=$$($$tool 2>/dev/null | grep -E '^gfx' || true); fi; done; if [ -z "$$targets" ] && command -v rocminfo >/dev/null 2>&1; then targets=$$(rocminfo 2>/dev/null | grep -oE 'gfx[0-9a-f]+' || true); fi; printf '%s\n' "$$targets" | sed 's/:.*//' | grep -Ev '^(gfx000)?$$' | sort -u | tr '\n' ' '

# Memoized: the probe runs at most once, and only if something expands this.
DETECTED_AMDGPU_TARGETS = $(eval DETECTED_AMDGPU_TARGETS := $$(strip $$(shell $$(DETECT_AMDGPU_SH))))$(DETECTED_AMDGPU_TARGETS)

ifneq ($(strip $(AMDGPU_FAMILIES)),)
  AMDGPU_SPEC_KIND := FAMILIES
  AMDGPU_SPEC_SOURCE := requested families
  AMDGPU_SPEC_VALUE = $(call to_cmake_list,$(AMDGPU_FAMILIES))
else ifneq ($(strip $(AMDGPU_TARGETS)),)
  AMDGPU_SPEC_KIND := TARGETS
  AMDGPU_SPEC_SOURCE := requested targets
  AMDGPU_SPEC_VALUE = $(call to_cmake_list,$(AMDGPU_TARGETS))
else
  # Each gfx target is also registered as a family of the same name, so the
  # detected targets are passed as families: THEROCK_DIST_AMDGPU_FAMILIES (which
  # the dist subprojects require) defaults from THEROCK_AMDGPU_FAMILIES only.
  AMDGPU_SPEC_KIND := FAMILIES
  AMDGPU_SPEC_SOURCE := detected
  AMDGPU_SPEC_VALUE = $(call to_cmake_list,$(DETECTED_AMDGPU_TARGETS))
endif

# The three selection variables are always set together: CMake concatenates
# THEROCK_AMDGPU_FAMILIES and THEROCK_AMDGPU_TARGETS without deduplicating when
# inferring the dist bundle name, so a leftover cache value from the other
# variable fails with "More than one AMDGPU target bundle selected".
# Quoted because CMake list separators are also shell command separators.
ifeq ($(AMDGPU_SPEC_KIND),FAMILIES)
  # Dist families default from THEROCK_AMDGPU_FAMILIES, so clearing is enough.
  AMDGPU_CMAKE_ARGS = $(if $(strip $(AMDGPU_SPEC_VALUE)),\
	-DTHEROCK_AMDGPU_FAMILIES="$(AMDGPU_SPEC_VALUE)" \
	-DTHEROCK_AMDGPU_TARGETS= \
	-DTHEROCK_DIST_AMDGPU_FAMILIES=,)
else
  # Dist families never default from THEROCK_AMDGPU_TARGETS; set them to match.
  AMDGPU_CMAKE_ARGS = $(if $(strip $(AMDGPU_SPEC_VALUE)),\
	-DTHEROCK_AMDGPU_TARGETS="$(AMDGPU_SPEC_VALUE)" \
	-DTHEROCK_AMDGPU_FAMILIES= \
	-DTHEROCK_DIST_AMDGPU_FAMILIES="$(AMDGPU_SPEC_VALUE)",)
endif

# A knob counts as requested only when it came from the command line or the
# environment. Makefile defaults are applied when creating a build tree but are
# never re-applied to an existing one, so a reconfigure cannot silently change
# a cache that was set up by hand or by an earlier make with other arguments.
is_requested = $(if $(filter-out default file undefined,$(origin $(1))),1,)
requested_arg = $(if $(call is_requested,$(1)),$(2),)
defaulted_arg = $(if $(call is_requested,$(1)),,$(2))
gpu_requested := $(if $(call is_requested,AMDGPU_FAMILIES)$(call is_requested,AMDGPU_TARGETS),1,)

REQUESTED_CMAKE_ARGS = \
	$(if $(gpu_requested),$(AMDGPU_CMAKE_ARGS),) \
	$(call requested_arg,GENERATOR,-G "$(GENERATOR)") \
	$(call requested_arg,BUILD_TYPE,-DCMAKE_BUILD_TYPE=$(BUILD_TYPE)) \
	$(call requested_arg,PREFIX,-DCMAKE_INSTALL_PREFIX="$(PREFIX)") \
	$(call requested_arg,CCACHE,$(CCACHE_CMAKE_ARGS)) \
	$(CMAKE_ARGS)

DEFAULTED_CMAKE_ARGS = \
	$(if $(gpu_requested),,$(AMDGPU_CMAKE_ARGS)) \
	$(call defaulted_arg,GENERATOR,-G "$(GENERATOR)") \
	$(call defaulted_arg,BUILD_TYPE,-DCMAKE_BUILD_TYPE=$(BUILD_TYPE)) \
	$(call defaulted_arg,PREFIX,-DCMAKE_INSTALL_PREFIX="$(PREFIX)") \
	$(call defaulted_arg,CCACHE,$(CCACHE_CMAKE_ARGS))

################################################################################
# Setup & dependencies
################################################################################

.PHONY: all print_targets show-config gpu-info system-deps venv sources deps \
	configure build world dist artifacts build-tests compile-commands \
	install uninstall test lint lint-all portable portable-shell wheels \
	clean expunge distclean

all: print_targets

# Ubuntu/Debian build prerequisites from README.md, plus the pinned patchelf
# that the install/packaging steps require.
system-deps:
	@set -euo pipefail; \
	if [ "$(HOST_PLATFORM)" != "linux" ]; then \
		echo "ERROR: system-deps only supports Linux (host is $(HOST_PLATFORM))." >&2; \
		echo "       See README.md for Windows/macOS prerequisites." >&2; \
		exit 2; \
	fi; \
	if ! command -v apt-get >/dev/null 2>&1; then \
		echo "ERROR: no apt-get on this host; install the README.md prerequisites with your package manager." >&2; \
		exit 2; \
	fi; \
	$(SUDO) apt-get update; \
	$(SUDO) apt-get install -y gfortran git ninja-build cmake g++ pkg-config xxd \
		automake libtool python3-venv python3-dev libegl1-mesa-dev texinfo bison flex curl make; \
	$(SUDO) env INSTALL_PREFIX=/usr/local "$(TOPDIR)/dockerfiles/install_pinned_patchelf.sh"; \
	echo; \
	echo "NOTE: building the Mirage emulator additionally needs Rust 1.95 (see README.md)."

venv:
	@set -euo pipefail; \
	if [ ! -d "$(VENV_PATH)" ]; then \
		echo "Creating virtual environment: $(TOPDIR)/$(VENV_DIR)"; \
		$(PYTHON) -m venv "$(TOPDIR)/$(VENV_DIR)"; \
	fi; \
	"$(VENV_PATH)/python" -m pip install --upgrade pip; \
	"$(VENV_PATH)/python" -m pip install -r "$(TOPDIR)/requirements.txt"

# Destructive: resets all submodules and reapplies patches. Commit local
# submodule work first (recover with `git reflog` inside the submodule).
sources:
	@$(RUN_ENV) $(PYTHON) "$(TOPDIR)/build_tools/fetch_sources.py" $(FETCH_ARGS)

deps: venv sources

gpu-info:
	@$(RUN_ENV) $(PYTHON) "$(TOPDIR)/build_tools/print_driver_gpu_info.py"

################################################################################
# Configure & build
################################################################################

configure:
	@$(RUN_BUILD_ENV) \
	args=(-B "$(BUILD_DIR)" -S "$(TOPDIR)"); \
	if [ -f "$(BUILD_DIR)/CMakeCache.txt" ]; then \
		echo "Reconfiguring $(BUILD_DIR); its existing settings are kept except what this command requests."; \
		fam=$$(sed -n 's/^THEROCK_AMDGPU_FAMILIES:[^=]*=//p' "$(BUILD_DIR)/CMakeCache.txt" | head -1); \
		tgt=$$(sed -n 's/^THEROCK_AMDGPU_TARGETS:[^=]*=//p' "$(BUILD_DIR)/CMakeCache.txt" | head -1); \
		bundle=$$(sed -n 's/^THEROCK_AMDGPU_DIST_BUNDLE_NAME:[^=]*=//p' "$(BUILD_DIR)/CMakeCache.txt" | head -1); \
		if [ -z "$(gpu_requested)" ] && [ -n "$$fam" ] && [ -n "$$tgt" ] && [ -z "$$bundle" ]; then \
			if [ "$$fam" = "$$tgt" ]; then \
				echo "Repairing the cache: THEROCK_AMDGPU_FAMILIES and THEROCK_AMDGPU_TARGETS both hold '$$fam', which CMake reads as two dist bundles. Clearing the targets copy."; \
				args+=(-DTHEROCK_AMDGPU_TARGETS=); \
			else \
				echo "ERROR: $(BUILD_DIR)/CMakeCache.txt sets both THEROCK_AMDGPU_FAMILIES ('$$fam') and THEROCK_AMDGPU_TARGETS ('$$tgt')," >&2; \
				echo "       so CMake cannot infer a dist bundle name. Keep one of them:" >&2; \
				echo "         make configure BUILD_DIR=$(BUILD_DIR) AMDGPU_FAMILIES=$$fam" >&2; \
				echo "         make configure BUILD_DIR=$(BUILD_DIR) AMDGPU_TARGETS=$$tgt" >&2; \
				echo "       or keep both with CMAKE_ARGS=-DTHEROCK_AMDGPU_DIST_BUNDLE_NAME=<name>." >&2; \
				exit 2; \
			fi; \
		fi; \
		args+=($(REQUESTED_CMAKE_ARGS)); \
	else \
		if [ -z "$(AMDGPU_SPEC_VALUE)" ]; then \
			echo "ERROR: no AMDGPU target could be detected on this host." >&2; \
			echo "       Pass one explicitly, for example:" >&2; \
			echo "         make build AMDGPU_FAMILIES=gfx110X-all" >&2; \
			echo "       See cmake/therock_amdgpu_targets.cmake for the available families." >&2; \
			exit 2; \
		fi; \
		args+=($(DEFAULTED_CMAKE_ARGS) $(REQUESTED_CMAKE_ARGS)); \
	fi; \
	cmake "$${args[@]}"

# Configure on demand, leaving an already-configured build tree untouched.
$(BUILD_DIR)/CMakeCache.txt:
	@$(MAKE) --no-print-directory configure

build: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" $(JOBS_FLAG)

# Unlike `make deps`, this skips the destructive source sync when the
# submodules are already checked out, so it is safe to re-run on a work tree.
world: venv
	@set -euo pipefail; \
	if git -C "$(TOPDIR)" submodule status 2>/dev/null | grep -q '^-'; then \
		$(MAKE) --no-print-directory sources; \
	else \
		echo "Submodules already checked out; skipping fetch_sources.py (run 'make sources' to re-sync)."; \
	fi
	@$(MAKE) --no-print-directory configure
	@$(MAKE) --no-print-directory build

dist: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" --target dist $(JOBS_FLAG)

artifacts: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" --target artifacts $(JOBS_FLAG)

build-tests: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" --target build-tests $(JOBS_FLAG)

compile-commands: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" --target therock_merged_compile_commands $(JOBS_FLAG)

# Escape hatch for any build system target, e.g. `make target-rocblas+build`.
target-%: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_BUILD_ENV) cmake --build "$(BUILD_DIR)" --target "$*" $(JOBS_FLAG)

################################################################################
# Install
################################################################################

install: dist
	@$(RUN_ENV) \
	cmake --install "$(BUILD_DIR)" --component rocm --prefix "$(PREFIX)"; \
	echo "Installed ROCm into $(PREFIX) (manifest: $(INSTALL_MANIFEST))"

# Removes exactly the files recorded by the last `make install`, then prunes
# the directories that became empty.
uninstall:
	@set -euo pipefail; \
	prefix="$(abspath $(PREFIX))"; \
	if [ -z "$$prefix" ] || [ "$$prefix" = "/" ]; then \
		echo "ERROR: refusing to uninstall from '$$prefix'." >&2; \
		exit 2; \
	fi; \
	if [ ! -f "$(INSTALL_MANIFEST)" ]; then \
		echo "ERROR: no install manifest at $(INSTALL_MANIFEST)." >&2; \
		echo "       Uninstall only covers installs performed by 'make install'." >&2; \
		exit 2; \
	fi; \
	removed=0; skipped=0; \
	while IFS= read -r f; do \
		[ -n "$$f" ] || continue; \
		case "$$f" in \
			"$$prefix"/*) ;; \
			*) skipped=$$((skipped + 1)); continue;; \
		esac; \
		rm -f "$$f"; \
		removed=$$((removed + 1)); \
	done < "$(INSTALL_MANIFEST)"; \
	if [ -d "$$prefix" ]; then find "$$prefix" -depth -type d -empty -delete 2>/dev/null || true; fi; \
	rm -f "$(INSTALL_MANIFEST)"; \
	echo "Removed $$removed files from $$prefix"; \
	if [ "$$skipped" -gt 0 ]; then \
		echo "Skipped $$skipped manifest entries outside the prefix (installed with a different PREFIX)."; \
	fi

################################################################################
# Tests
################################################################################

test: $(BUILD_DIR)/CMakeCache.txt
	@$(RUN_ENV) ctest --test-dir "$(BUILD_DIR)" --output-on-failure $(CTEST_ARGS)

################################################################################
# Packaging & portable builds
################################################################################

# manylinux container build (docker or podman), for redistributable binaries.
portable:
	@set -euo pipefail; \
	if [ "$(HOST_PLATFORM)" != "linux" ]; then \
		echo "ERROR: portable builds require Linux + $(DOCKER) (host is $(HOST_PLATFORM))." >&2; \
		exit 2; \
	fi; \
	$(RUN_ENV) $(PYTHON) "$(TOPDIR)/build_tools/linux_portable_build.py" \
		--docker=$(DOCKER) --output-dir="$(PORTABLE_OUTPUT_DIR)" \
		-- $(AMDGPU_CMAKE_ARGS) $(CMAKE_ARGS)

portable-shell:
	@$(RUN_ENV) $(PYTHON) "$(TOPDIR)/build_tools/linux_portable_build.py" \
		--docker=$(DOCKER) --output-dir="$(PORTABLE_OUTPUT_DIR)" --interactive

# Python wheels/sdists from a completed `make artifacts`.
wheels:
	@set -euo pipefail; \
	if [ ! -d "$(ARTIFACT_DIR)" ]; then \
		echo "ERROR: $(ARTIFACT_DIR) not found; run 'make artifacts' first." >&2; \
		exit 2; \
	fi; \
	$(RUN_ENV) $(PYTHON) "$(TOPDIR)/build_tools/build_python_packages.py" \
		--artifact-dir "$(ARTIFACT_DIR)" --dest-dir "$(PACKAGE_DIR)"

################################################################################
# Code quality
################################################################################

lint:
	@$(RUN_ENV) pre-commit run

lint-all:
	@$(RUN_ENV) pre-commit run --all-files

################################################################################
# Maintenance & cleanup
################################################################################

clean:
	@$(RUN_ENV) \
	if [ ! -f "$(BUILD_DIR)/CMakeCache.txt" ]; then \
		echo "$(BUILD_DIR) is not configured; nothing to clean."; \
		exit 0; \
	fi; \
	cmake --build "$(BUILD_DIR)" --target clean

expunge:
	@$(RUN_ENV) \
	if [ ! -f "$(BUILD_DIR)/CMakeCache.txt" ]; then \
		echo "$(BUILD_DIR) is not configured; nothing to expunge."; \
		exit 0; \
	fi; \
	cmake --build "$(BUILD_DIR)" --target expunge

distclean:
	@set -euo pipefail; \
	dir="$(abspath $(BUILD_DIR))"; \
	if [ -z "$$dir" ] || [ "$$dir" = "/" ] || [ "$$dir" = "$(TOPDIR)" ]; then \
		echo "ERROR: refusing to delete '$$dir'." >&2; \
		exit 2; \
	fi; \
	echo "Deleting $$dir"; \
	rm -rf "$$dir"

################################################################################
# Meta
################################################################################

show-config:
	@printf '%s\n' \
		'Host platform    : $(HOST_PLATFORM) ($(HOST_ARCH))' \
		'Build directory  : $(BUILD_DIR)' \
		'Build type       : $(BUILD_TYPE)' \
		'Generator        : $(GENERATOR)' \
		'Install prefix   : $(PREFIX)' \
		'AMDGPU selection : $(AMDGPU_SPEC_SOURCE): $(if $(strip $(AMDGPU_SPEC_VALUE)),$(AMDGPU_SPEC_VALUE),<none - set AMDGPU_FAMILIES>)' \
		'CMake GPU flags  : $(if $(strip $(AMDGPU_CMAKE_ARGS)),$(AMDGPU_CMAKE_ARGS),<none>)' \
		'Extra CMake args : $(if $(strip $(CMAKE_ARGS)),$(CMAKE_ARGS),<none>)' \
		'Next configure   : $(if $(wildcard $(BUILD_DIR)/CMakeCache.txt),reconfigure (keeps the settings in $(BUILD_DIR), applies only: $(if $(strip $(REQUESTED_CMAKE_ARGS)),$(strip $(REQUESTED_CMAKE_ARGS)),nothing)),fresh (applies all of the above))' \
		'ccache           : $(if $(filter 1,$(CCACHE)),enabled,disabled)' \
		'Parallel jobs    : $(if $(strip $(JOBS)),$(JOBS),<build tool default>)' \
		'Python           : $(PYTHON)' \
		'Virtual env      : $(TOPDIR)/$(VENV_DIR)$(if $(wildcard $(VENV_PATH)), (present), (missing - run make venv))'

print_targets:
	@printf '%s\n' \
		"Available make targets (run 'make <target>'):" \
		'' \
		"'make -j N <target>' forwards N to cmake --build as -j N; override with JOBS=N." \
		'This Makefile is a wrapper around the CMake workflow in README.md.' \
		'' \
		'Setup & Dependencies' \
		'--------------------' \
		'system-deps  Install the Ubuntu/Debian build prerequisites and pinned patchelf (uses sudo).' \
		'venv         Create $(VENV_DIR) if missing and install requirements.txt into it.' \
		'sources      Run build_tools/fetch_sources.py. DESTRUCTIVE: resets submodules and' \
		'             reapplies patches, so commit submodule work first.' \
		'deps         venv + sources.' \
		'gpu-info     Report the GPUs and driver versions this host exposes.' \
		'' \
		'Build Outputs' \
		'-------------' \
		'configure    Configure $(BUILD_DIR) with the selected GPU targets, build type and ccache.' \
		'             On an existing build tree only the variables named on the command line' \
		'             are re-applied, so a reconfigure never silently changes its settings.' \
		'build        Build everything, populating $(DIST_DIR). Configures first if needed.' \
		'world        venv + configure + build, plus sources when the submodules are not' \
		'             checked out yet. Safe to re-run: it never re-syncs existing sources.' \
		'dist         Build only the distribution directories (--target dist).' \
		'artifacts    Build the artifact directories and manifests (--target artifacts).' \
		'build-tests  Build the test binaries without running them.' \
		'compile-commands  Merge per-subproject compile_commands.json for IDEs.' \
		'target-%     Build an arbitrary build system target, e.g. make target-rocblas+build' \
		'             (per component: <name>, <name>+build, <name>+dist, <name>+expunge).' \
		'' \
		'Install' \
		'-------' \
		'install      Build the dist and install it into PREFIX (default: $(PREFIX)).' \
		'             Use e.g. sudo make install PREFIX=/opt/rocm for a system location.' \
		'uninstall    Remove the files recorded by the last make install from PREFIX and' \
		'             prune the emptied directories.' \
		'' \
		'Tests' \
		'-----' \
		'test         Run the ctest suite in $(BUILD_DIR) (pass extra flags with CTEST_ARGS=...).' \
		'' \
		'Packaging' \
		'---------' \
		'portable     Build in the manylinux container via docker/podman (Linux only).' \
		'portable-shell  Enter an interactive shell in that container.' \
		'wheels       Build Python packages from $(ARTIFACT_DIR) into $(PACKAGE_DIR).' \
		'' \
		'Code Quality' \
		'------------' \
		'lint         Run pre-commit on staged files.' \
		'lint-all     Run pre-commit on all files.' \
		'' \
		'Maintenance & Cleanup' \
		'---------------------' \
		'clean        Build system clean of the top-level outputs.' \
		'expunge      Remove configure/build byproducts and artifacts for all subprojects.' \
		'distclean    Delete $(BUILD_DIR) entirely.' \
		'' \
		'Variables' \
		'---------' \
		'AMDGPU_FAMILIES  Target families, e.g. gfx110X-all (see cmake/therock_amdgpu_targets.cmake).' \
		'AMDGPU_TARGETS   Explicit gfx targets, e.g. gfx1100. Both default to autodetection.' \
		'                 Selecting more than one also needs a bundle name, e.g.' \
		'                 CMAKE_ARGS=-DTHEROCK_AMDGPU_DIST_BUNDLE_NAME=mybundle.' \
		'BUILD_DIR        Build tree (default: build).      BUILD_TYPE   CMAKE_BUILD_TYPE (default: $(BUILD_TYPE)).' \
		'PREFIX           Install prefix (default: $(PREFIX)).' \
		'CMAKE_ARGS       Extra configure flags, e.g. -DTHEROCK_ENABLE_ALL=OFF -DTHEROCK_ENABLE_HIPIFY=ON.' \
		'CTEST_ARGS       Extra ctest flags.                FETCH_ARGS   Extra fetch_sources.py flags.' \
		'CCACHE           1/0, default 1 when ccache is on PATH.' \
		'JOBS             Parallel jobs.                    PYTHON       Interpreter (default: $(PYTHON)).' \
		'' \
		'Meta' \
		'----' \
		'show-config    Show the resolved platform, GPU targets and paths.' \
		'print_targets  Shows this help text.'
