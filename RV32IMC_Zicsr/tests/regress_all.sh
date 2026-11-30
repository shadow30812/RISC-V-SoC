#!/usr/bin/env bash
# Full RV32IMC_Zicsr v2.0 regression: every suite in every configuration, one after
# another, each with at most JOBS parallel simulations (default 4) at low CPU
# priority, so a laptop stays usable and cool.
#
#   tests/regress_all.sh                 everything (about 2 hours with JOBS=4)
#   JOBS=2 tests/regress_all.sh lint directed   only the named steps
#   RTL_DIR=<dir> RV32I_BUILD=<dir> RV32I_RESULTS=<dir> tests/regress_all.sh
#                                        a variant core, with its own builds and results
#
# Steps: lint legacy directed riscv random c rvfi rvc
# One log per step in tests/results/regress_all/<step>.log; the last line of
# each suite's own output is collected in tests/results/regress_all/summary.txt.
set -u
TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$TESTS")"
JOBS="${JOBS:-4}"
OUT="${RV32I_RESULTS:-$TESTS/results}/regress_all"
export PATH="$PATH:${OSS_CAD_BIN:-$HOME/eda/oss-cad-suite/bin}"
CONFIGS="rv32i rv32im zicsr zicsr_m zicsr_mc"
mkdir -p "$OUT"
cd "$ROOT" || exit 2
steps=("$@")
[ ${#steps[@]} -gt 0 ] || steps=(lint legacy directed riscv random c rvfi rvc)
fail=0

run() {  # run <step> <label> <command ...>: log, collect the last line, count failures
  local step="$1" label="$2"; shift 2
  local t0=$SECONDS
  echo "=== $label" >> "$OUT/$step.log"
  if nice -n 19 "$@" >> "$OUT/$step.log" 2>&1; then st=ok; else st=FAIL; fail=$((fail + 1)); fi
  printf '%-4s %-26s %5ds  %s\n' "$st" "$label" $((SECONDS - t0)) "$(tail -n 1 "$OUT/$step.log")" | tee -a "$OUT/summary.txt"
}

echo "regress_all $(date '+%F %T') JOBS=$JOBS steps: ${steps[*]}" | tee -a "$OUT/summary.txt"
for step in "${steps[@]}"; do
  : > "$OUT/$step.log"
  case "$step" in
    lint)     run lint "lint (verilator)" python3 tests/lint_core.py ;;
    legacy)   run legacy "legacy tb_regress" bash tests/run_regression.sh ;;
    directed) for c in $CONFIGS; do run directed "directed $c" python3 tests/run_tests.py --config "$c" --jobs "$JOBS"; done ;;
    riscv)    for c in $CONFIGS; do run riscv "riscv-tests $c" python3 tests/run_riscv_tests.py --config "$c" --jobs "$JOBS"; done ;;
    random)   run random "random rv32i" python3 tests/random_test.py --jobs "$JOBS"
              for c in rv32im zicsr zicsr_m zicsr_mc; do
                run random "random_v2 $c" python3 tests/random_v2.py --config "$c" --jobs "$JOBS"
              done ;;
    c)        for c in $CONFIGS; do run c "c_tests $c" python3 tests/run_c_tests.py --config "$c" --jobs "$JOBS"; done ;;
    rvfi)     run rvfi "rvfi_check" python3 tests/rvfi_check.py --jobs "$JOBS" ;;
    rvc)      run rvc "rvc_expand_check" python3 tests/rvc_expand_check.py
              run rvc "asm_rvc_crosscheck" python3 tests/asm_rvc_crosscheck.py ;;
    *)        echo "unknown step $step" >&2; exit 2 ;;
  esac
done
echo "regress_all: $fail failing suite(s)" | tee -a "$OUT/summary.txt"
[ $fail -eq 0 ]
