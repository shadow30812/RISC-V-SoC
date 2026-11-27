#!/usr/bin/env bash
# Make each project's Python environment with uv, from that project's pinned requirements file.
#
#   bash setup_python.sh              every environment below
#   bash setup_python.sh fft_amba     only the one in that folder
#
# Needs uv (https://docs.astral.sh/uv/; README.md, section Setup). uv finds or downloads the
# Python version named in the table. Before running a project's Python scripts, activate its environment:
#
#   source fft_amba/fftpy/bin/activate      (then python3 is that environment's; `deactivate` leaves it)
#
# Projects not listed (RV32I, rv_fft_soc's shell flows, dft_flow) use only Python's
# standard library and run with any Python 3.11 or newer. Running this again only adds what is missing.
set -euo pipefail
cd "$(dirname "$0")"

# folder      environment  Python  requirements file
TABLE='
async_fifo    fifopy    3.12  requirements.txt
fft_amba      fftpy     3.11  requirements.txt
kf_accel      kfpy      3.12  requirements.txt
rv_fft_soc    socpy     3.12  requirements.txt
sdram_ctrl    sdramrdl  3.12  requirements.txt
asic_flow     asicpy    3.12  requirements.txt
rv_debug      dbgpy     3.12  requirements.txt
PyControls    pyctrl    3.11  requirements-pyctrl.txt
'

only="${1:-}"
found=0
while read -r dir env py req; do
    [ -n "$dir" ] || continue
    [ -z "$only" ] || [ "$only" = "$dir" ] || continue
    found=1
    if [ ! -d "$dir" ]; then
        echo "skip $dir: folder not here"
        continue
    fi
    if [ ! -f "$dir/$env/pyvenv.cfg" ]; then
        uv venv --quiet --python "$py" "$dir/$env"
    fi
    uv pip install --quiet --python "$dir/$env/bin/python" -r "$dir/$req"
    echo "$dir/$env: $("$dir/$env/bin/python" --version 2>&1), $(grep -cv '^#' "$dir/$req") pinned packages"
done <<< "$TABLE"
[ "$found" = 1 ] || { echo "unknown folder '$only' (see the table in $0)"; exit 1; }
