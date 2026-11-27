#!/usr/bin/env bash
# OpenROAD with every timing-driven global-placement iteration virtual (-keep_resize_below_overflow 0), for the
# large design whose scan run crashed in the default (non-virtual) iteration (findings T12). Used as
#   OPENROAD=dft_flow/scripts/openroad_gpl_virtual.sh bash dft_flow/scripts/run_pnr_scan.sh <design> ...
# for both the scan run and its no-scan baseline, so the two still differ only by scan. asic_flow/pnr.tcl is not
# changed: the last argument (the flow script) is sourced after global_placement is wrapped.
set -u
OR="${OPENROAD_BIN:-$HOME/eda/install/OpenROAD/bin/openroad}"   # the real binary (tools_env.sh)
script="${@: -1}"
# relative to the working directory: OpenROAD sources its script argument unquoted, so a path with a space
# ("EE Core") would split into two arguments
pre="$(realpath --relative-to=. "$(mktemp "$(dirname "$0")/../runs/logs/gpl_virtual_XXXX.tcl")")"
cat > "$pre" <<TCL
rename global_placement dft_orig_global_placement
proc global_placement {args} {
  if {[lsearch -exact \$args -timing_driven] >= 0} {
    lappend args -keep_resize_below_overflow 0
    puts "dft_flow: global_placement \$args"
  }
  uplevel 1 [list dft_orig_global_placement {*}\$args]
}
source $script
TCL
"$OR" "${@:1:$#-1}" "$pre"; rc=$?
rm -f "$pre"; exit $rc
