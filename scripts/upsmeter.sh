#!/bin/bash
#
# upsmeter.sh: turns the CyberPower UPS load reading (pwrstat) into a cumulative energy meter for energybench.sh.
#   ./upsmeter.sh start     start the background sampler (every UPS_INTERVAL seconds, default 2)
#   ./upsmeter.sh read      print cumulative energy in kWh (this is the METER_CMD_HEAD hook)
#   ./upsmeter.sh watts     print the current load in watts
#   ./upsmeter.sh status | stop | reset
# Use with:  export METER_CMD_HEAD="/apps/upsmeter.sh read"  METER_RES_HEAD=0.00001
# The UPS reports OUTPUT load in steps of 1% of its rating (6 W on a 600 W unit); UPS conversion losses are not included.
# pwrstat normally needs root: allow it without a password for this user, e.g. in /etc/sudoers.d/pwrstat:
#   clusteruser ALL=(root) NOPASSWD: /usr/sbin/pwrstat -status
set -u
DIR="${UPS_DIR:-/var/tmp/upsmeter}"; ST="$DIR/state"; PID="$DIR/pid"; INTERVAL="${UPS_INTERVAL:-2}"
PW="$(command -v pwrstat || echo /usr/sbin/pwrstat)"
mkdir -p "$DIR"
watts() {
    local w
    w="$( { sudo -n "$PW" -status 2> /dev/null || "$PW" -status 2> /dev/null; } | awk '/Load\.\.\./{for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) { print $i; exit }}')"
    [[ "$w" =~ ^[0-9]+$ ]] && echo "$w"
}
now() { date +%s.%N; }
sampler() {
    local w t wh=0 lt lw=0 first=1 line
    [ -s "$ST" ] && read -r wh lt lw < "$ST" && first=0
    while :; do
        w="$(watts)"; t="$(now)"
        if [ -n "$w" ]; then
            if [ "$first" = 1 ]; then wh=0; first=0
            else wh="$(awk -v wh="$wh" -v lt="$lt" -v t="$t" -v lw="$lw" 'BEGIN{printf "%.6f", wh + lw * (t - lt) / 3600}')"; fi
            lt="$t"; lw="$w"; echo "$wh $lt $lw" > "$ST.tmp" && mv "$ST.tmp" "$ST"
        fi
        sleep "$INTERVAL"
    done
}
case "${1:-}" in
    start) if [ -f "$PID" ] && kill -0 "$(cat "$PID")" 2> /dev/null; then echo "already running (pid $(cat "$PID"))"; exit 0; fi
           [ -n "$(watts)" ] || { echo "cannot read the UPS load: check 'sudo pwrstat -status' and the sudoers line" >&2; exit 1; }
           setsid -f bash "$(readlink -f "$0")" _run > /dev/null 2>&1 < /dev/null; sleep 1; echo "sampler started" ;;
    _run)  echo $$ > "$PID"; sampler ;;
    read)  [ -s "$ST" ] || { echo "sampler not running: ./upsmeter.sh start" >&2; exit 1; }
           read -r wh lt lw < "$ST"   # add the part of the current interval so window edges are exact
           awk -v wh="$wh" -v lt="$lt" -v lw="$lw" -v t="$(now)" 'BEGIN{ x = wh + lw * (t - lt) / 3600; printf "%.6f\n", x / 1000 }' ;;
    watts) watts ;;
    status) if [ -f "$PID" ] && kill -0 "$(cat "$PID")" 2> /dev/null; then echo "running pid $(cat "$PID"), now $(watts) W, total $(bash "$(readlink -f "$0")" read) kWh"; else echo "not running"; fi ;;
    stop)  [ -f "$PID" ] && kill "$(cat "$PID")" 2> /dev/null; rm -f "$PID"; echo stopped ;;
    reset) rm -f "$ST"; echo "energy counter cleared" ;;
    *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
