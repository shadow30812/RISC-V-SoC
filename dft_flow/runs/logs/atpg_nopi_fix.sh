#!/usr/bin/env bash
# ATPG again on the three large designs with atalanta_big fixed (the shuffle's iNoPI = 3357 override removed,
# findings T10): step 3 in parallel (Atalanta is single-threaded and small), then steps 4,5 one design at a time
# (the top-up holds about 0.6 GB)
cd "$(dirname "$0")/../.." || exit 2
run() { DFT_ATALANTA=big /usr/bin/time -v -o runs/logs/$1_$2.time taskset -c 0-11 nice -n 19 \
          python3 -u scripts/run_design.py $1 --steps $3 --sample 2000 --force > runs/logs/$1_$2.log 2>&1
        echo "$(date '+%F %T') $1 steps $3: exit $?"; }
echo "=== start $(date '+%F %T')"
run fft step3_fix 3 & a=$!
run kf step3_fix 3 & b=$!
run rv32 step3_fix 3 & c=$!
wait $a; run fft step45_fix 4,5
wait $b; run kf step45_fix 4,5
wait $c; run rv32 step45_fix 4,5
echo "=== done $(date '+%F %T')"
