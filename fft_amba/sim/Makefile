# sim/Makefile -- entry points for lint, simulation and regression.
# Run from sim/ (paths are relative to the repository root, one level up).
#
#   make lint                     verilator --lint-only -Wall on the RTL (5 configurations)
#   make pytest                   Python reference self-tests
#   make unit                     34 unit-bench runs
#   make smoke                    3 full-accelerator runs (CI)
#   make full                     full regression matrix (175 runs)
#   make waves                    traced runs -> docs/img/wave_*.png, sim/waves/*/*.vcd
#   make clean
#
# Verilator's generated makefiles refuse directories whose absolute path
# contains spaces; the scripts pass -MAKEFLAGS CURDIR=obj to sidestep that
# check (CURDIR is used only by the check).

ROOT    := ..
PY      ?= python3
JOBS    ?= 8
RTL     := $(shell cat $(ROOT)/synth/files.f)
LINTCFG := "-GLOG2_N=8" "-GLOG2_N=10" "-GLOG2_N=6 -GW_INT=23 -GNATURAL_ORDER=0" \
           "-GLOG2_N=10 -GW_INT=17 -GSCHEDULE=1" "-GLOG2_N=8 -GFIXED_SHIFT=3"

.PHONY: lint pytest unit smoke full waves twiddles clean

lint:
	@cd $(ROOT) && for g in $(LINTCFG); do \
	  echo "lint $$g"; \
	  verilator --lint-only -Wall --top-module fft_top $$g rtl/axis_if.sv $(RTL) || exit 1; \
	done; echo "lint clean"

twiddles:
	cd $(ROOT) && $(PY) python/generate_twiddles.py --check

pytest: twiddles
	cd $(ROOT) && $(PY) -m pytest -q python/tests

unit:
	cd $(ROOT) && $(PY) scripts/run_regression.py --suite unit --jobs $(JOBS)

smoke:
	cd $(ROOT) && $(PY) scripts/run_regression.py --suite smoke --jobs $(JOBS)

full:
	cd $(ROOT) && $(PY) scripts/run_regression.py --suite full --jobs $(JOBS)

waves:
	cd $(ROOT) && $(PY) scripts/make_waveforms.py

clean:
	rm -rf build work work_tl work_spec waves
