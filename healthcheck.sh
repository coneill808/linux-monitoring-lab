#!/usr/bin/env bash
# healthcheck.sh - basic host health check
# Exit codes: 0 = OK, 1 = warning, 2 = critical
set -u

DISK_THRESHOLD=85
SERVICES=(ssh nginx prometheus-node-exporter)
status=0

bump() { [ "$1" -gt "$status" ] && status=$1; }
log()  { echo "$(hostname) $1"; }

# 1. Root disk usage
usage=$(df --output=pcent / | tail -1 | tr -dc '0-9')
if [ "$usage" -ge "$DISK_THRESHOLD" ]; then
  log "WARN disk / at ${usage}% (threshold ${DISK_THRESHOLD}%)"; bump 1
else
  log "OK disk / at ${usage}%"
fi

# 2. Failed systemd units
failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
if [ -n "$failed" ]; then
  log "WARN failed units: $failed"; bump 1
else
  log "OK no failed units"
fi

# 3. Required services
for svc in "${SERVICES[@]}"; do
  if systemctl is-active --quiet "$svc"; then
    log "OK $svc active"
  else
    log "CRIT $svc not active"; bump 2
  fi
done

exit $status
