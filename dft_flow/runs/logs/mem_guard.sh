#!/usr/bin/env bash
# Pause (SIGSTOP) the youngest OpenROAD when memory runs out, resume it (SIGCONT) when there is room again.
# A paused run loses nothing; its pages can go to swap. Logs every action.
paused=""
while true; do
  av=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo); sf=$(awk '/SwapFree/{print int($2/1024)}' /proc/meminfo)
  if [ -z "$paused" ] && [ "$av" -lt 400 ] && [ "$sf" -lt 2048 ]; then
    p=$(ps -C openroad -o pid=,etimes= --sort=etimes | awk 'NR==1{print $1}')
    [ -n "$p" ] && kill -STOP "$p" && paused=$p && echo "$(date '+%F %T') paused openroad $p (available $av MB, swap free $sf MB)"
  elif [ -n "$paused" ] && { [ "$av" -gt 2500 ] || ! kill -0 "$paused" 2>/dev/null; }; then
    kill -CONT "$paused" 2>/dev/null; echo "$(date '+%F %T') resumed openroad $paused (available $av MB)"; paused=""
  fi
  sleep 10
done
