# Host-only checks for the native T2NA Reorder-Credit submission.
SHELL := /bin/bash
PYTHON ?= python3
SDE_ROOT ?= /root/onl-bf-sde

.PHONY: all test check shellcheck pycompile build-tofino2 build-tofino2-full clean

all: check test

test:
	$(PYTHON) tests/test_gate_verdict.py
	$(PYTHON) tests/test_packet_encoder.py
	$(PYTHON) tests/test_leaf_model.py
	$(PYTHON) tests/test_leaf_packet_encoder.py
	$(PYTHON) tests/test_p4_static.py

check: shellcheck pycompile

shellcheck:
	@for f in build_tofino2.sh build_tofino2_full.sh run_hw_test.sh run_hw_test_leaf.sh deploy/*.sh; do \
		bash -n "$$f" || exit 1; \
	done
	@echo "SHELL_SYNTAX_OK"

pycompile:
	@tmp=$$(mktemp -d); \
	PYTHONPYCACHEPREFIX=$$tmp $(PYTHON) -m compileall -q -x "./build/.*" .; \
	rc=$$?; rm -rf $$tmp; exit $$rc

# Requires BF-SDE 9.7.0 and a T2NA-capable bf-p4c.
build-tofino2:
	SDE_ROOT="$(SDE_ROOT)" ./build_tofino2.sh

# Full leaf (Gatekeeper + Dual-Ledger Arbiter + PSN Gate + TM FIFO + fence).
build-tofino2-full:
	SDE_ROOT="$(SDE_ROOT)" ./build_tofino2_full.sh

clean:
	rm -rf build
	find . -type d -name __pycache__ -prune -exec rm -rf {} +
	find . -type f -name "*.py[cod]" -delete
