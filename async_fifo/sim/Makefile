## Simulation, lint and regression entry points for the parameterized async FIFO
## Run from sim/ (scripts use paths relative to the repository root).
##
##   make lint        blocking lint gate: verilator --lint-only -Wall on every RTL
##                    top and configuration below, plus an Icarus -g2012 -Wall compile
##   make gray        exhaustive Gray conversion test (Icarus)
##   make smoke       4-run smoke regression (CI)
##   make full        full regression matrix (12 configs x 11 clock pairs x 9 profiles)
##   make faults      CDC fault-injection campaign (detection rate vs skew)
##   make mutation    injected-defect campaign (11 RTL mutants)
##   make formal      SymbiYosys bounded proofs + mutant sanity check
##   make latency     write-to-visible / flag-release latency per clock ratio
##   make throughput  sustained throughput and minimum full-rate depth
##   make repro       same seed -> identical transaction hash
##   make sweep       Vivado + Yosys/Sky130 + OpenSTA width x depth sweep
##   make xpm         comparison with xpm_fifo_async
##   make mtbf        synchronizer resolution-time / MTBF table
##   make waves       annotated waveform PNGs (docs/img/wave_*.png)
##   make metrics     merge everything into results/results.json and the README tables
##   make all-results everything above, in dependency order
##
## Tool paths come from ../../tools_env.sh (appended to PATH).
## Verilator's generated makefiles refuse directories whose absolute path contains
## spaces; the scripts pass -MAKEFLAGS CURDIR=obj to sidestep that check.

SHELL := /bin/bash
ENV   := . ../../tools_env.sh 2>/dev/null;
PY    ?= python3
JOBS  ?= 8

RTL_DIR ?= ../rtl
TB_DIR  ?= ../tb

VERILATOR ?= verilator
IVERILOG  ?= iverilog

# Synthesizable RTL (dependency order)
RTL_SRCS := $(shell cat files_rtl.f)

# Lint configurations: top-module and parameter overrides
LINT_CFGS := \
	"async_fifo" \
	"async_fifo -GEN_LEVEL=1" \
	"async_fifo -GADDR_WIDTH=1 -GEN_LEVEL=1" \
	"async_fifo -GADDR_WIDTH=8 -GDATA_WIDTH=33 -GSYNC_STAGES=3" \
	"axis_async_fifo" \
	"axis_async_fifo -GHAS_TLAST=0 -GEN_LEVEL=1" \
	"rst_sync -GSTAGES=3"

VERILATOR_LINT_FLAGS ?= --lint-only -Wall -sv
IVERILOG_LINT_FLAGS  ?= -g2012 -Wall

.PHONY: all lint lint-verilator lint-iverilog gray smoke full faults mutation formal \
        latency throughput repro sweep xpm mtbf waves metrics all-results clean

all: lint

lint: lint-verilator lint-iverilog

lint-verilator:
	@echo "==> [Lint Gate] Verilator (--lint-only -Wall), every configuration in LINT_CFGS"
	@for c in $(LINT_CFGS); do \
	  set -- $$c; top=$$1; shift; \
	  $(VERILATOR) $(VERILATOR_LINT_FLAGS) --top-module $$top $$@ $(RTL_SRCS) || exit 1; \
	done
	@echo "==> [Lint Gate] Verilator: PASSED (0 errors, 0 warnings)"

lint-iverilog:
	@echo "==> [Lint Gate] Icarus Verilog (-g2012 -Wall)"
	$(IVERILOG) $(IVERILOG_LINT_FLAGS) -s async_fifo -s axis_async_fifo -s rst_sync $(RTL_SRCS) -o /dev/null
	@echo "==> [Lint Gate] Icarus Verilog: PASSED"

gray:
	mkdir -p build ../results/gray
	$(IVERILOG) -g2012 -Wall -o build/tb_gray.vvp $(RTL_DIR)/gray_pkg.sv $(TB_DIR)/tb_gray_exhaustive.sv
	vvp -n build/tb_gray.vvp +JSON=../results/gray/gray_exhaustive_icarus.json

smoke: lint
	$(ENV) cd .. && $(PY) scripts/run_regression.py --suite smoke --jobs $(JOBS)

full: lint
	$(ENV) cd .. && $(PY) scripts/run_regression.py --suite full --jobs $(JOBS)

faults:
	$(ENV) cd .. && $(PY) scripts/run_cdc_faults.py

mutation:
	$(ENV) cd .. && $(PY) scripts/mutation_test.py

formal: mutation
	$(ENV) cd .. && $(PY) scripts/run_formal.py

latency:
	$(ENV) cd .. && $(PY) scripts/latency_profile.py

throughput:
	$(ENV) cd .. && $(PY) scripts/throughput_bench.py

repro:
	$(ENV) cd .. && $(PY) scripts/repro_check.py

sweep:
	$(ENV) cd .. && $(PY) scripts/run_parameter_sweep.py --jobs 3

xpm: sweep
	$(ENV) cd .. && $(PY) scripts/compare_xpm.py

mtbf:
	$(ENV) cd .. && $(PY) scripts/mtbf_calc.py

waves:
	$(ENV) cd .. && $(PY) scripts/make_waveforms.py

metrics:
	cd .. && $(PY) scripts/resource_model.py && $(PY) scripts/parse_metrics.py

all-results: lint gray full faults formal latency throughput repro sweep xpm mtbf waves metrics

clean:
	rm -rf build obj_dir waves *.vcd *.vvp *.log
