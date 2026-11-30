#!/usr/bin/env bash
# Launch only after plans exist and the GPU is idle. The watchdog owns the entire cgroup.
set -euo pipefail
mode=$1
unit=$2
root=$3
runtime=$4
watch=$5
hold=$6
deadline=$7
shift 7
if [[ ! -f $root/$mode-plans.jsonl || -e $hold || $(date +%s) -ge $deadline ]]; then
  echo 'Missing plans, active thermal hold, or expired GPU window.' >&2
  exit 1
fi
echo 'Waiting for 60 seconds without another GPU compute process.'
first_idle=0
while :; do
  now=$(date +%s)
  if [[ -e $hold || $now -ge $((deadline - 45)) ]]; then
    echo 'Thermal hold or GPU deadline reached before launch.' >&2
    exit 1
  fi
  processes=$(nvidia-smi --query-compute-apps=pid --format=csv,noheader)
  if [[ -n $processes ]]; then
    first_idle=0
  elif [[ $first_idle -eq 0 ]]; then
    first_idle=$now
  elif [[ $((now - first_idle)) -ge 60 ]]; then
    break
  fi
  sleep 5
done
limit=$((deadline - $(date +%s) - 3))
mkdir -p "$root/scratch"
systemd-run --user --unit="$unit" --working-directory="$PWD" \
  --property=CPUAffinity=21 \
  --property=Type=notify --property=NotifyAccess=main --property=WatchdogSec=15s \
  --property=KillMode=control-group --property=WatchdogSignal=SIGKILL \
  --property=TimeoutStopSec=4s --property=Restart=no --property="RuntimeMaxSec=${limit}s" \
  --property="ExecStopPost=/run/current-system/sw/bin/python3 -B $watch stopped $hold" \
  --setenv=LD_LIBRARY_PATH=/run/opengl-driver/lib --setenv=OPENBLAS_NUM_THREADS=1 \
  --setenv=OMP_NUM_THREADS=1 --setenv=TMPDIR="$root/scratch" \
  /run/current-system/sw/bin/python3 -B "$watch" monitor "$hold" \
  /run/current-system/sw/bin/taskset -c 21 "$runtime/venv/bin/python" -Bu \
  "$PWD/benches/iygtw/motion-bank/directed-run.py" "$runtime/sources" "$root" \
  --hold "$hold" --deadline "$deadline" --mode "$mode" --steps "$@"
