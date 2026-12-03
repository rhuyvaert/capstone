#!/bin/bash
#
# Series E: power and efficiency. Run on the head as clusteruser, from the same folder as clusterbench.sh (/apps/).
#
#   ./energybench.sh check               hardware, tuned settings, meter hooks, terminal
#   ./energybench.sh e12 [DEVICE...]     per device: idle window (E1), then HPL at the fixed N (E2) and a sustained run (E2).
#                                        DEVICE = a node name or "switch". Default: head, every worker, switch.
#   ./energybench.sh e1  [DEVICE...]     only the idle windows
#   ./energybench.sh e2  [NODE...]       only the HPL windows
#   ./energybench.sh e3  [CONFIG...]     full-cluster HPL (C2 and C3 sizes) with both meters: head meter + cluster meter.
#                                        Default configs: the head alone, all workers, head + all workers.
#   ./energybench.sh e4  [NODE...]       boot time from power-on to ready (NFS mounted, ssh answering), E4_REPS times each
#   ./energybench.sh wolcheck             wake-on-LAN readiness of every worker (MAC, USB or internal NIC, Wake-on flag)
#   ./energybench.sh woltest NODE         shut one node down and wake it by magic packet: does it come back by itself?
#   ./energybench.sh report e1|e2|e3|e4  median, min and max per case (e3 adds ratios against the head alone)
#   ./energybench.sh --quick ...         first argument: a short smoke run
#
# METERS. The plan uses two plug-in watt-hour meters: "head" (the head node alone) and "cluster" (workers plus switch).
# Readings are cumulative energy. Without a hook, the script asks you to read the display and type it (METER_UNIT, default kWh).
# With a smart plug that can report cumulative energy, set a command that prints the reading in METER_UNIT:
#     export METER_CMD_HEAD='curl -s http://192.168.10.50/energy'      export METER_CMD_CLUSTER='...'
# RESOLUTION. A 0.01 kWh display moves in 10 Wh steps, so one HPL solve (a few Wh) is invisible. Every HPL window therefore
# runs solves back to back for at least E_MIN_SECONDS and divides the energy by the number of solves. A window whose energy
# is under 20 display steps (error above 5%) is flagged low_resolution: lengthen E_MIN_SECONDS or E1_MINUTES.
# TIMING. The window runs from the moment you confirm the start reading to the moment you confirm the end reading. With two
# meters the two readings are a few seconds apart, which is small against a window of ten minutes or more.
#
# Results go to $DATA/results/cluster_results.csv as tests E1 (idle), E2 (single node), E3 (cluster), E4 (boot).
 
set -uo pipefail
 
# ------------- settings ----------------
DATA="${DATA_DIR:-/data}"
HOST="$(hostname -s)"
SELF="$(readlink -f "$0")"
CSV="$DATA/results/cluster_results.csv"
LOGS="$DATA/energy_logs"
RUNS_DIR="$DATA/cluster_runs"
STATE="${TUNED_STATE:-$DATA/cluster_logs/state.env}"
STATUS="$LOGS/status"; PIDF="$LOGS/energy.pid"
RUNID="$(date +%Y%m%d_%H%M)"
HPL="${HPL_BIN:-$HOME/hpl-run/xhpl}"
MPI_BASE="--prefix /apps/openmpi --mca btl_tcp_if_include 192.168.10.0/24 --mca oob_tcp_if_include 192.168.10.0/24"
WORKERS="${WORKERS:-$(awk '!/^[[:space:]]*#/ && NF {print $1}' "$HOME/hostfile" 2> /dev/null | grep -vx "$HOST" | tr '\n' ' ')}"
NW="$(wc -w <<< "$WORKERS")"
PRE='export PATH=/apps/openmpi/bin:$PATH LD_LIBRARY_PATH=/apps/openmpi/lib:/apps/openblas/lib;'
export PATH="/apps/openmpi/bin:$PATH"
export LD_LIBRARY_PATH="/apps/openmpi/lib:/apps/openblas/lib:${LD_LIBRARY_PATH:-}"
 
QUICK=0; [ "${1:-}" = --quick ] && { QUICK=1; shift; }
if [ "$QUICK" = 1 ]; then
    : "${E1_MINUTES:=1}" "${E_MIN_SECONDS:=60}" "${E2_SUSTAIN:=120}" "${E_REPS:=1}" "${E_REPS_MAX:=1}" "${N_FIX:=3840}" "${NCAP:=7680}" \
      "${SETTLE:=5}" "${REST:=2}" "${RUN_TIMEOUT:=600}" "${E4_REPS:=1}" "${COOL_WAIT:=30}"
else
    : "${E1_MINUTES:=30}" "${E_MIN_SECONDS:=600}" "${E2_SUSTAIN:=1200}" "${E_REPS:=3}" "${E_REPS_MAX:=1}" "${N_FIX:=16000}" "${NCAP:=0}" \
      "${SETTLE:=60}" "${REST:=30}" "${RUN_TIMEOUT:=14400}" "${E4_REPS:=3}" "${COOL_WAIT:=600}"
fi
: "${METER_UNIT:=kWh}" "${METER_RES:=0.01}" "${MEM_FRAC:=0.8}" "${DEFAULT_NB:=192}" "${COOL_MARGIN:=5}" "${E4_TIMEOUT:=600}" "${E4_MOUNTS:=/home/clusteruser /apps /data}"
: "${E_DEVICES:=$HOST $WORKERS switch}" "${E3_CONFIGS:=only:$HOST w$NW h$NW}"
METER_CMD_HEAD="${METER_CMD_HEAD:-}"; METER_CMD_CLUSTER="${METER_CMD_CLUSTER:-}"
 
say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
have() { command -v "$1" > /dev/null 2>&1; }
rec() {
    [ -s "$CSV" ] || echo "date_time,host,test,config,metric,value,unit,notes" > "$CSV"
    printf '%s,%s,%s,%s,%s,%s,%s,"%s"\n' "$(date -Iseconds)" "${REC_HOST:-$HOST}" "$1" "$2" "$3" "$4" "$5" "${6:-}" >> "$CSV"
}
rsh() { local n=$1; shift; if [ "$n" = "$HOST" ]; then bash -c "$*"; else ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$n" "$@"; fi; }
med() { sort -n | awk '{a[NR]=$1} END{if (NR) printf "%.3f", (NR%2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1])/2}'; }
manual_meters() { [ -z "$METER_CMD_HEAD" ] || [ -z "$METER_CMD_CLUSTER" ]; }
need_tty() {   # need_tty PHYSICAL(0|1): hand-read meters, plugs to move and buttons to press all need a person at a terminal
    [ -t 0 ] && return 0
    [ "${E_ASSUME_READY:-0}" = 1 ] && return 0
    if [ "$1" = 1 ]; then die "this step needs you at the terminal (moving plugs, pressing power buttons): run it in a terminal, not detached"; fi
    manual_meters && die "meters without a hook are read by hand: run this in a terminal, not detached (or set METER_CMD_HEAD and METER_CMD_CLUSTER)"
    return 0
}
 
# ---------------------------------------------------------------- planning (same logic as clusterbench.sh)
declare -A CORES MEMKB AVAILKB BASE_TEMP MS ME
load_facts() {
    local n
    for n in $HOST $WORKERS; do
        read -r "CORES[$n]" "MEMKB[$n]" "AVAILKB[$n]" _ <<< "$(rsh "$n" "lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l; awk '/^MemTotal:/{print \$2}' /proc/meminfo; awk '/^MemAvailable:/{print \$2}' /proc/meminfo; echo" 2> /dev/null | tr '\n' ' ')"
    done
}
rnode() {
    local f="$DATA/results/${1}_results.csv"
    [ -s "$f" ] || return 0
    awk -F, 'NR==1{old = ($3=="test_id"); next}
             old  && $3=="A7" && $6=="rmax_node" {print $7}
             !old && $3=="A7" && $4=="maxN" && $5=="gflops" && $6!="" {print $6}' "$f" | med
}
order_nodes() { ORDER="$(for n in $WORKERS; do r="$(rnode "$n")"; echo "${r:-0} $n"; done | sort -rn | awk '{print $2}' | tr '\n' ' ')"; }
config_nodes() {
    local l="$1" rev=0 k list
    case "$l" in only:*) echo "${l#only:}"; return ;; r[wh]*) rev=1; l="${l#r}" ;; esac
    k="${l#?}"
    list="$ORDER"; [ "$rev" = 1 ] && list="$(echo $ORDER | tr ' ' '\n' | tac | tr '\n' ' ')"
    case "$l" in
        w[0-9]*) echo $list | tr ' ' '\n' | head -n "$k" | tr '\n' ' ' ;;
        h[0-9]*) echo "$HOST $(echo $list | tr ' ' '\n' | head -n "$k" | tr '\n' ' ')" ;;
        *) die "unknown configuration '$1'" ;;
    esac
}
plan_ranks() {
    local nodes="$1" pol="$2" n c r fr=0 fc=1 out=""
    if [ "$pol" = prop ]; then
        for n in $nodes; do r="$(rnode "$n")"; r="${r:-1}"; awk -v a="$r" -v b="$fr" 'BEGIN{exit !(a > b)}' && { fr="$r"; fc="${CORES[$n]}"; }; done
    fi
    for n in $nodes; do
        c="${CORES[$n]:-1}"
        case "$pol" in
            cores)  out="$out $n:$c:1" ;;
            leave1) if [ "$n" = "$HOST" ] && [ "$c" -ge 8 ]; then out="$out $n:$(( c - 1 )):1"; else out="$out $n:$c:1"; fi ;;
            one)    out="$out $n:1:$c" ;;
            prop)   r="$(rnode "$n")"
                    out="$out $n:$(awk -v c="$c" -v r="${r:-1}" -v f="$fr" -v fc="$fc" 'BEGIN{x = int(fc*r/f + 0.5); if (x < 1) x = 1; if (x > c) x = c; print x}'):1" ;;
            *) die "unknown rank policy '$pol'" ;;
        esac
    done
    echo $out
}
grid_mode() { awk -v r="$1" -v m="$2" 'BEGIN{p = int(sqrt(r)); while (r%p) p--; if (m == "thin") p = 1; else if (m == "mid") { q = p - 1; while (q > 1 && r%q) q--; if (q >= 1) p = q }; print p, r/p}'; }
nmax_for_plan() {
    local plan e n r t R=0 best=0 v
    plan="$(plan_ranks "$1" "$2")"
    for e in $plan; do IFS=: read -r n r t <<< "$e"; R=$(( R + r )); done
    for e in $plan; do
        IFS=: read -r n r t <<< "$e"
        v="$(awk -v kb="${MEMKB[$n]:-0}" -v av="${AVAILKB[$n]:-0}" -v f="$MEM_FRAC" -v R="$R" -v r="$r" 'BEGIN{m = f*kb; a = 0.85*av; if (a < m) m = a; printf "%d", sqrt(m*1024*R/(8*r))}')"
        { [ "$best" = 0 ] || [ "$v" -lt "$best" ]; } && best="$v"
    done
    [ "$NCAP" -gt 0 ] && [ "$best" -gt "$NCAP" ] && best="$NCAP"
    echo $(( best / $3 * $3 ))
}
load_tuned() {   # the frozen parameters from C4, the same file the C and D scripts read
    TUNED_NB="$DEFAULT_NB"; TUNED_POL=cores; TUNED_PQ=auto; TUNED_BC=1; TUNED_DP=1
    [ -f "$STATE" ] && . "$STATE" 2> /dev/null
    TUNED_NB="${TUNED_NB:-$DEFAULT_NB}"; TUNED_POL="${TUNED_POL:-cores}"; TUNED_PQ="${TUNED_PQ:-auto}"; TUNED_BC="${TUNED_BC:-1}"; TUNED_DP="${TUNED_DP:-1}"
}
hpl_dat() {
    cat <<EOF
HPLinpack benchmark input file
Innovative Computing Laboratory, University of Tennessee
HPL.out      output file name (if any)
6            device out (6=stdout,7=stderr,file)
1            # problems sizes (N)
$1            Ns
1            # NBs
$2            NBs
0            PMAP process mapping
1            # process grids (P x Q)
$3            Ps
$4            Qs
16.0         threshold
1            panel fact
2            PFACTs
1            recursive stopping
4            NBMINs
1            panels in recursion
2            NDIVs
1            recursive panel fact.
2            RFACTs
1            broadcast
$5            BCASTs
1            lookahead depth
$6            DEPTHs
2            SWAP
64           swapping threshold
0            L1 form
0            U form
1            Equilibration
8            memory alignment
EOF
}
 
# ---------------------------------------------------------------- cool starts (energy depends on temperature)
node_temp() {
    rsh "$1" 'for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type 2>/dev/null)" = x86_pkg_temp ] && { echo $(( $(cat $z/temp) / 1000 )); exit; }; done; f=$(grep -lE "coretemp|k10temp" /sys/class/hwmon/hwmon*/name 2>/dev/null | head -n 1); [ -n "$f" ] && echo $(( $(cat ${f%name}temp1_input) / 1000 ))' 2> /dev/null
}
wait_cool() {   # wait_cool NODE...: the first call per node takes the idle baseline; later calls wait until within COOL_MARGIN of it
    local n t i
    for n in "$@"; do
        t="$(node_temp "$n")"; [ -n "$t" ] || continue
        [ -z "${BASE_TEMP[$n]:-}" ] && { BASE_TEMP[$n]="$t"; say "  $n: idle baseline ${t} C"; }
        for (( i = 0; i < COOL_WAIT; i += 10 )); do
            [ "$t" -le $(( BASE_TEMP[$n] + COOL_MARGIN )) ] && break
            sleep 10; t="$(node_temp "$n")"; [ -n "$t" ] || break
        done
        [ -n "$t" ] && [ "$t" -gt $(( BASE_TEMP[$n] + COOL_MARGIN )) ] && say "  $n: still ${t} C (baseline ${BASE_TEMP[$n]}), starting anyway"
    done
}
 
# ---------------------------------------------------------------- meters
to_wh() { awk -v v="$1" -v u="$METER_UNIT" 'BEGIN{printf "%.3f", (u == "kWh") ? v * 1000 : v}'; }
RES_WH="$(to_wh "$METER_RES")"
declare -A RESM
RESM[head]="$(to_wh "${METER_RES_HEAD:-$METER_RES}")"; RESM[cluster]="$(to_wh "${METER_RES_CLUSTER:-$METER_RES}")"
read_meter() {   # read_meter head|cluster  -> cumulative energy in Wh on stdout
    local name=$1 cmd="" v
    case "$name" in head) cmd="$METER_CMD_HEAD" ;; cluster) cmd="$METER_CMD_CLUSTER" ;; *) die "unknown meter '$name'" ;; esac
    if [ -n "$cmd" ]; then
        v="$(bash -c "$cmd" 2> /dev/null)"
        [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "the $name meter command did not print a number (got '$v')"
    else
        while :; do
            read -r -p "  read the $name meter and type it ($METER_UNIT): " v < /dev/tty
            [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]] && break
            echo "  a number such as 12.34, please" >&2
        done
    fi
    to_wh "$v"
}
meter_start() { local m; for m in "$@"; do MS[$m]="$(read_meter "$m")"; done; T0="$(date +%s)"; }
meter_end()   { local m; for m in "$@"; do ME[$m]="$(read_meter "$m")"; done; T1="$(date +%s)"; }
dwh() { awk -v a="${MS[$1]}" -v b="${ME[$1]}" 'BEGIN{printf "%.3f", b - a}'; }
flag_for() {   # flag_for DELTA_WH [METER] -> "" or the reason the number is shaky (each meter has its own display step)
    awk -v d="$1" -v r="${RESM[${2:-head}]:-$RES_WH}" 'BEGIN{ if (d <= 0) print "counter_went_backwards"; else if (d < 20 * r) print "low_resolution" }'
}
ask_enter() { [ -t 0 ] && read -r -p "$1" _ < /dev/tty || true; }
 
# ---------------------------------------------------------------- E1: idle windows
idle_window() {   # idle_window DEVICE METER
    local dev=$1 meter=$2 d w p f load
    if [ "$dev" != switch ]; then
        load="$(rsh "$dev" "cut -d' ' -f1 /proc/loadavg" 2> /dev/null)"
        awk -v l="${load:-0}" 'BEGIN{exit !(l > 0.3)}' && say "  WARNING: $dev has load $load: is something still running on it?"
        wait_cool "$dev"
    fi
    say "E1 $dev idle: ${E1_MINUTES} min on the $meter meter"
    meter_start "$meter"; sleep $(( E1_MINUTES * 60 )); meter_end "$meter"
    d="$(dwh "$meter")"; w=$(( T1 - T0 )); f="$(flag_for "$d" "$meter")"
    p="$(awk -v d="$d" -v w="$w" 'BEGIN{printf "%.2f", d * 3600 / w}')"
    REC_HOST="$dev" rec E1 "$dev" avg_watts "$p" W "meter=$meter window_s=$w res_wh=$RES_WH ${f:+flag=$f}"
    REC_HOST="$dev" rec E1 "$dev" energy_wh "$d" Wh "meter=$meter window_s=$w"
    say "  -> $dev idles at $p W ($d Wh in ${w}s)${f:+   WARNING: $f}"
}
 
# ---------------------------------------------------------------- metered HPL windows
GF=""; TS=""
parse_hpl() { awk '/^W[RC][0-9A-Z]+ /{t=$6; g=$7} /\|\|Ax-b\|\|_oo\/\(eps/{if ($NF=="PASSED") printf "%.3f %s", g, t}' "$1" 2> /dev/null; }
metered_hpl() {   # metered_hpl TEST CONFIG "nodes" N MIN_SECONDS "meters..."
    local test=$1 cfg=$2 nodes=$3 n=$4 mins=$5 meters=$6
    local pol nb plan e nn r t R=0 p q work log ctx="" bind="--bind-to core" k=0 bad=0 gfs="" m dt tot=0 f w pw wps gfmed notes parts=""
    load_tuned; pol="$TUNED_POL"; nb="$TUNED_NB"
    plan="$(plan_ranks "$nodes" "$pol")"
    for e in $plan; do IFS=: read -r nn r t <<< "$e"; R=$(( R + r )); done
    read -r p q <<< "$(grid_mode "$R" "$TUNED_PQ")"
    work="$RUNS_DIR/${RUNID}_${test}_$$_${cfg//[:+]/_}"; mkdir -p "$work"
    hpl_dat "$n" "$nb" "$p" "$q" "$TUNED_BC" "$TUNED_DP" > "$work/HPL.dat"
    for e in $plan; do
        IFS=: read -r nn r t <<< "$e"
        ctx="${ctx:+$ctx : }-np $r --host $nn:$r -x OPENBLAS_NUM_THREADS=$t --wdir $work $HPL"
    done
    [ "$pol" = one ] && bind="--bind-to none"
    log="$LOGS/${RUNID}_${test}_${cfg//[:+]/_}.txt"; mkdir -p "$LOGS"
    echo "# mpirun $MPI_BASE $bind $ctx" >> "$log"
    wait_cool $nodes
    say "$test $cfg: N=$n NB=$nb ranks=$R grid=${p}x$q policy=$pol, solves back to back for at least ${mins}s"
    meter_start $meters
    while :; do
        k=$(( k + 1 ))
        ( cd "$work" && timeout "$RUN_TIMEOUT" mpirun $MPI_BASE $bind $ctx > "$work/out.$k" 2>&1 )
        cat "$work/out.$k" >> "$log"
        read -r GF TS <<< "$(parse_hpl "$work/out.$k")"
        if [ -n "${GF:-}" ]; then gfs="$gfs $GF"; say "  solve $k: $GF GFLOPS in ${TS}s"; else bad=$(( bad + 1 )); say "  solve $k: NO VALID RESULT (see $log)"; fi
        [ $(( $(date +%s) - T0 )) -ge "$mins" ] && break
        [ "$bad" -gt 0 ] && break
    done
    meter_end $meters
    rm -rf "$work"
    w=$(( T1 - T0 ))
    for m in $meters; do dt="$(dwh "$m")"; tot="$(awk -v a="$tot" -v b="$dt" 'BEGIN{printf "%.3f", a + b}')"; parts="$parts ${m}_wh=$dt"; done
    f=""
    for m in $meters; do [ -z "$f" ] && f="$(flag_for "$(dwh "$m")" "$m")"; done   # any meter with too few display steps makes the window shaky
    pw="$(awk -v d="$tot" -v w="$w" 'BEGIN{printf "%.2f", d * 3600 / w}')"
    notes="nodes=$(echo $nodes | tr ' ' '+') ranks=$R N=$n NB=$nb grid=${p}x$q policy=$pol meters=$(echo $meters | tr ' ' '+') window_s=$w solves=$k res_wh=$RES_WH${parts:+$parts} ${f:+flag=$f}"
    if [ "$bad" -gt 0 ] || [ -z "$gfs" ]; then
        rec "$test" "$cfg" invalid_window 1 flag "$notes"; say "  -> window discarded: a solve failed its residual check"; return 1
    fi
    gfmed="$(echo $gfs | tr ' ' '\n' | med)"
    wps="$(awk -v d="$tot" -v k="$k" 'BEGIN{printf "%.3f", d / k}')"
    rec "$test" "$cfg" gflops "$gfmed" GFLOPS "$notes"
    rec "$test" "$cfg" avg_watts "$pw" W "$notes"
    rec "$test" "$cfg" energy_wh "$tot" Wh "$notes"
    rec "$test" "$cfg" wh_per_solve "$wps" Wh "$notes"
    rec "$test" "$cfg" gflops_per_w "$(awk -v g="$gfmed" -v p="$pw" 'BEGIN{printf "%.4f", g / p}')" GFLOPS/W "$notes"
    for m in $meters; do rec "$test" "$cfg" "energy_wh_$m" "$(dwh "$m")" Wh "window_s=$w solves=$k"; done
    say "  -> $gfmed GFLOPS at $pw W = $(awk -v g="$gfmed" -v p="$pw" 'BEGIN{printf "%.3f", g / p}') GFLOPS/W, $wps Wh per solve over $k solves${f:+   WARNING: $f}"
    return 0
}
 
# ---------------------------------------------------------------- the device sessions (E1, E2)
meter_of() { [ "$1" = "$HOST" ] && echo head || echo cluster; }
step_devices() {   # step_devices IDLE(0|1) HPL(0|1) DEVICE...
    local idle=$1 hpl=$2 dev meter nb nfix nfix_use nm r; shift 2
    load_tuned; nb="$TUNED_NB"; nfix=$(( N_FIX / nb * nb ))
    for dev in ${*:-$E_DEVICES}; do
        meter="$(meter_of "$dev")"
        echo
        say "== $dev =="
        echo "   Put $dev ALONE on the $meter meter (nothing else on that meter). Everything else stays on, and the network stays up."
        [ "$dev" = switch ] && echo "   (the switch has to stay powered for the nodes to be reachable: use the $meter meter for it and keep the rest of the cluster on another outlet)"
        ask_enter "   Press Enter when it is plugged in and booted: "
        say "settling for ${SETTLE}s"; sleep "$SETTLE"
        [ "$idle" = 1 ] && idle_window "$dev" "$meter"
        [ "$hpl" = 1 ] && [ "$dev" != switch ] && {
            nm="$(nmax_for_plan "$dev" "$TUNED_POL" "$nb")"
            nfix_use="$nfix"
            if [ "$nm" -lt "$nfix" ]; then say "  $dev: memory limit N=$nm is below the fixed N=$nfix, using $nm"; nfix_use="$nm"; fi
            for r in $(seq "$E_REPS"); do metered_hpl E2 "$dev:fixed" "$dev" "$nfix_use" "$E_MIN_SECONDS" "$meter"; sleep "$REST"; done
            for r in $(seq "$E_REPS_MAX"); do metered_hpl E2 "$dev:sustained" "$dev" "$nm" "$E2_SUSTAIN" "$meter"; sleep "$REST"; done
        }
    done
}
 
# ---------------------------------------------------------------- E3: the whole cluster, two meters
step_e3() {
    local cfgs="${*:-$E3_CONFIGS}" c nodes nb nfix nm run
    load_tuned; nb="$TUNED_NB"; nfix=$(( N_FIX / nb * nb ))
    echo
    echo "   E3 setup: the head on the head meter; every worker AND the switch on the cluster meter; nothing else on either meter."
    ask_enter "   Press Enter when it is wired that way and every node is booted: "
    say "settling for ${SETTLE}s"; sleep "$SETTLE"
    for run in $(seq "$E_REPS"); do
        for c in $cfgs; do
            nodes="$(config_nodes "$c")"; nm="$(nmax_for_plan "$nodes" "$TUNED_POL" "$nb")"
            [ "$nm" -ge "$nfix" ] && { metered_hpl E3 "$c:fixed" "$nodes" "$nfix" "$E_MIN_SECONDS" "head cluster"; sleep "$REST"; }
            [ "$run" -le "$E_REPS_MAX" ] && { metered_hpl E3 "$c:max" "$nodes" "$nm" "$E_MIN_SECONDS" "head cluster"; sleep "$REST"; }
        done
    done
}
 
# ---------------------------------------------------------------- wake-on-LAN (so E4 does not need you at the power buttons)
cluster_if() { ip -o -4 addr | awk '/192\.168\.10\./{print $2; exit}'; }
WAKE_PICK='i=$(ip -o -4 addr | awk "/192\.168\.10\./{print \$2; exit}")
if readlink -f /sys/class/net/$i/device 2>/dev/null | grep -q usb; then   # cluster NIC is a USB adapter: wake through the built-in port instead
  for d in /sys/class/net/*; do n=${d##*/}; [ "$n" = "$i" ] && continue; [ -e $d/device ] || continue
    readlink -f $d/device | grep -q usb && continue; [ -e $d/wireless ] && continue
    [ "$(cat $d/carrier 2>/dev/null)" = 1 ] && { i=$n; break; }
  done
fi
echo $i $(cat /sys/class/net/$i/address)'
NIC_INFO='for d in /sys/class/net/*; do n=${d##*/}; [ -e $d/device ] || continue; [ -e $d/wireless ] && continue
  b=internal; readlink -f $d/device | grep -q usb && b=USB
  a=$(ip -o -4 addr show $n | awk "{print \$4}" | head -n 1)
  w=$(sudo -n ethtool $n 2>/dev/null | awk "/^[[:space:]]*Wake-on:/{print \$2}"); [ -z "$w" ] && w="unreadable(needs sudo ethtool)"
  echo "  $n mac=$(cat $d/address) bus=$b link=$(cat $d/carrier 2>/dev/null || echo ?) ip=${a:-none} wake-on=$w"
done'
rsh_script() { local n=$1; shift; rsh "$n" "echo $(printf %s "$1" | base64 -w0) | base64 -d | bash"; }
wake_iface() {   # wake_iface NODE -> "iface mac" of the port that will receive the magic packet (E4_WAKE_MACS="node03=aa:bb:.. node05=.." overrides the MAC)
    local o r; r="$(rsh_script "$1" "$WAKE_PICK" 2> /dev/null)"
    o="$(echo "${E4_WAKE_MACS:-}" | tr ' ,' '\n\n' | awk -F= -v n="$1" '$1 == n {print $2}')"
    [ -n "$o" ] && r="${r%% *} $o"; echo "$r"
}
wake_mac() { wake_iface "$1" | awk '{print $2}'; }
send_wake() {   # send_wake MAC. E4_WAKE_CMD overrides, with {MAC} replaced, e.g. 'wakeonlan -i 192.168.10.255 {MAC}'
    local mac=$1
    if [ -n "${E4_WAKE_CMD:-}" ]; then bash -c "${E4_WAKE_CMD//\{MAC\}/$mac}"
    elif have wakeonlan; then wakeonlan -i 192.168.10.255 "$mac"
    elif have etherwake; then sudo -n etherwake -i "$(cluster_if)" "$mac"
    elif have ether-wake; then sudo -n ether-wake -i "$(cluster_if)" "$mac"
    else return 1; fi
}
cmd_wolcheck() {
    local n wi
    if have wakeonlan || have etherwake || have ether-wake || [ -n "${E4_WAKE_CMD:-}" ]; then echo "  ok       wake tool on the head"; else echo "  PROBLEM  no wakeonlan/etherwake on the head (sudo apt install wakeonlan)"; fi
    for n in $WORKERS; do
        echo "== $n"; rsh_script "$n" "$NIC_INFO" 2> /dev/null
        wi="$(wake_iface "$n")"; echo "  -> E4 will wake $n through ${wi% *} (${wi#* })"
    done
    echo; echo "wake-on: g = magic packets wake it, d = disabled (sudo ethtool -s IFACE wol g, and enable Wake-on-LAN in the BIOS). The wake port needs link=1 (cable in the switch)."
    echo "A node whose cluster NIC is a USB adapter is woken through its built-in port (link=1). Override with E4_WAKE_MACS=\"node03=aa:bb:cc:dd:ee:ff\"."
}
cmd_woltest() {
    local node="${1:-}" mac t0 i up=0
    [ -n "$node" ] || die "usage: $0 woltest NODE"
    mac="$(wake_mac "$node")"; [ -n "$mac" ] || die "cannot read $node's MAC"
    say "WoL test on $node via ${mac} ($(wake_iface "$node" | cut -d' ' -f1)): shut down, wait, send the magic packet, time the boot"
    if ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$node" 'sudo -n systemctl poweroff' > /dev/null 2>&1; then say "  $node is shutting down"
    else ask_enter "  could not shut $node down over ssh: shut it down yourself, then press Enter: "; fi
    for (( i = 0; i < 120; i++ )); do ping -c1 -W1 "$node" > /dev/null 2>&1 || break; sleep 1; done
    ping -c1 -W1 "$node" > /dev/null 2>&1 && die "$node still answers ping"
    say "  down. Waiting 30 s so it is fully off"; sleep 30
    send_wake "$mac" > /dev/null 2>&1 || die "no way to send a magic packet"
    t0="$(date +%s)"; say "  magic packet sent"
    for (( i = 0; i < 180; i++ )); do ping -c1 -W1 "$node" > /dev/null 2>&1 && { up=1; break; }; sleep 1; done
    [ "$up" = 1 ] && say "  RESULT: $node WOKE by itself, answering ping after $(( $(date +%s) - t0 ))s. E4 can use WoL for it." \
                  || say "  RESULT: $node did NOT wake within 3 minutes: press its power button, and use the button for it in E4"
}
 
# ---------------------------------------------------------------- E4: boot time
step_e4() {
    local node rep t0 now tp="" ts="" tr="" m ok i mac wokeby
    for node in ${*:-$WORKERS}; do
        for rep in $(seq "$E4_REPS"); do
            echo; say "E4 $node, boot $rep of $E4_REPS"
            mac="$(wake_mac "$node")"   # read while the node is up
            if ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$node" 'sudo -n systemctl poweroff' > /dev/null 2>&1; then say "  $node is shutting down"
            else ask_enter "  could not shut $node down over ssh: power it off yourself, then press Enter: "; fi
            for (( i = 0; i < 120; i++ )); do ping -c1 -W1 "$node" > /dev/null 2>&1 || break; sleep 1; done
            ping -c1 -W1 "$node" > /dev/null 2>&1 && { say "  $node still answers after 2 minutes, skipping"; continue; }
            sleep 20   # let it settle fully off before waking it
            if [ -n "$mac" ] && [ "${E4_WAKE:-1}" = 1 ] && send_wake "$mac" > /dev/null 2>&1; then wokeby=wol; say "  wake-on-LAN packet sent to $node ($mac)"
            else wokeby=button; ask_enter "  press the power button on $node and press Enter at the same moment: "; fi
            t0="$(date +%s)"; tp=""; ts=""; tr=""
            while [ $(( $(date +%s) - t0 )) -lt "$E4_TIMEOUT" ]; do
                now=$(( $(date +%s) - t0 ))
                if [ "$wokeby" = wol ] && [ -z "$tp" ] && [ "$now" -ge 90 ]; then
                    say "  no answer 90 s after the magic packet: this node cannot wake from WoL. Press its power button"
                    ask_enter "  press the power button on $node and press Enter at the same moment: "; wokeby=button; t0="$(date +%s)"; now=0
                fi
                [ -z "$tp" ] && ping -c1 -W1 "$node" > /dev/null 2>&1 && { tp="$now"; say "  answers ping after ${tp}s"; }
                if [ -n "$tp" ] && [ -z "$ts" ] && ssh -n -o BatchMode=yes -o ConnectTimeout=2 "$node" true > /dev/null 2>&1; then ts="$now"; say "  ssh answers after ${ts}s"; fi
                if [ -n "$ts" ]; then
                    ok=1; for m in $E4_MOUNTS; do ssh -n -o BatchMode=yes -o ConnectTimeout=2 "$node" "findmnt -n $m > /dev/null" 2> /dev/null || ok=0; done
                    [ "$ok" = 1 ] && { tr="$now"; break; }
                fi
                sleep 1
            done
            if [ -n "$tr" ]; then
                REC_HOST="$node" rec E4 "$node" boot_ping_s "$tp" s "boot=$rep via=$wokeby"; REC_HOST="$node" rec E4 "$node" boot_ssh_s "$ts" s "boot=$rep via=$wokeby"
                REC_HOST="$node" rec E4 "$node" boot_ready_s "$tr" s "boot=$rep via=$wokeby mounts=$(echo $E4_MOUNTS | tr ' ' '+')"
                say "  -> $node ready (ssh and $E4_MOUNTS mounted) after ${tr}s"
            else
                [ -n "$tp" ] && REC_HOST="$node" rec E4 "$node" boot_ping_s "$tp" s "boot=$rep (not ready)"
                [ -n "$ts" ] && REC_HOST="$node" rec E4 "$node" boot_ssh_s "$ts" s "boot=$rep (not ready)"
                REC_HOST="$node" rec E4 "$node" boot_failed 1 flag "boot=$rep not ready after ${E4_TIMEOUT}s (ping=${tp:-none} ssh=${ts:-none}; check E4_MOUNTS)"; say "  -> $node was not ready after ${E4_TIMEOUT}s"
            fi
        done
    done
}
 
# ---------------------------------------------------------------- reports
cmd_report() {
    local t="${1:-}"
    [ -s "$CSV" ] || die "no results yet in $CSV"
    case "$t" in e1|e2|e3|e4) ;; *) die "usage: $0 report e1|e2|e3|e4" ;; esac
    awk -F, -v T="$(echo "$t" | tr a-z A-Z)" '
    function med(arr, n,   i, j, x, a) { for (i = 1; i <= n; i++) a[i] = arr[i]; for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { x = a[i]; a[i] = a[j]; a[j] = x }; return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    $3 == T && $5 !~ /^(invalid_window|boot_failed)$/ { key = $4 SUBSEP $5; n[key]++; v[key, n[key]] = $6 + 0; u[key] = $7; if (!(key in first)) { first[key] = 1; order[++no] = key }
        if ($6 + 0 < mn[key] || n[key] == 1) mn[key] = $6 + 0; if ($6 + 0 > mx[key] || n[key] == 1) mx[key] = $6 + 0 }
    END { printf "%-22s %-18s %3s %12s %12s %12s  %s\n", "case", "metric", "n", "median", "min", "max", "unit"
          for (i = 1; i <= no; i++) { key = order[i]; split(key, k, SUBSEP); for (j = 1; j <= n[key]; j++) tmp[j] = v[key, j]
              printf "%-22s %-18s %3d %12.3f %12.3f %12.3f  %s\n", k[1], k[2], n[key], med(tmp, n[key]), mn[key], mx[key], u[key] } }' "$CSV" | { IFS= read -r h; echo "$h"; sort; }
    if [ "$t" = e3 ]; then
        echo; echo "E3 against the head alone (median GFLOPS/W and Wh per solve, ratio > 1 means better than the head alone for GFLOPS/W):"
        awk -F, -v ref="only:$HOST" '
        function med(arr, n,   i, j, x, a) { for (i = 1; i <= n; i++) a[i] = arr[i]; for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { x = a[i]; a[i] = a[j]; a[j] = x }; return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
        $3 == "E3" && ($5 == "gflops_per_w" || $5 == "wh_per_solve") { key = $4 SUBSEP $5; n[key]++; v[key, n[key]] = $6 + 0; cfgs[$4] = 1 }
        END { printf "%-22s %14s %10s %14s\n", "case", "GFLOPS/W", "ratio", "Wh per solve"
              for (c in cfgs) { k = c SUBSEP "gflops_per_w"; if (!(k in n)) continue
                  for (j = 1; j <= n[k]; j++) t[j] = v[k, j]; g = med(t, n[k])
                  k2 = c SUBSEP "wh_per_solve"; w = 0; if (k2 in n) { for (j = 1; j <= n[k2]; j++) t2[j] = v[k2, j]; w = med(t2, n[k2]) }
                  sfx = c; sub(/^.*:/, "", sfx); rk = ref ":" sfx; kr = rk SUBSEP "gflops_per_w"; r = ""
                  if (kr in n) { for (j = 1; j <= n[kr]; j++) t3[j] = v[kr, j]; r = sprintf("%.2f", g / med(t3, n[kr])) }
                  printf "%-22s %14.4f %10s %14.3f\n", c, g, r, w } }' "$CSV" | { IFS= read -r h; echo "$h"; sort; }
        echo "(fixed-N rows compare with fixed-N rows, max-N with max-N. The wall power includes adapter losses, which is what a user pays for.)"
    fi
}
 
# ---------------------------------------------------------------- check and run control
cmd_check() {
    local bad=0 n t r
    okk() { printf '  ok       %s\n' "$*"; }; no() { printf '  PROBLEM  %s\n' "$*"; bad=$(( bad + 1 )); }
    echo "== nodes"
    for n in $HOST $WORKERS; do
        rsh "$n" "test -x $HPL" > /dev/null 2>&1 && okk "$n: xhpl at $HPL" || no "$n: no xhpl at $HPL"
        t="$(node_temp "$n")"; [ -n "$t" ] && okk "$n: ${t} C now (cool starts can be checked)" || no "$n: no temperature sensor (cool starts will not be checked)"
    done
    echo "== settings"
    load_tuned; okk "frozen HPL parameters: NB=$TUNED_NB policy=$TUNED_POL grid=$TUNED_PQ bcast=$TUNED_BC depth=$TUNED_DP"
    [ -f "$STATE" ] || no "no $STATE: run C4 first (the defaults are used otherwise)"
    echo "== meters (unit $METER_UNIT, display step $METER_RES = $RES_WH Wh)"
    if [ -n "$METER_CMD_HEAD" ]; then r="$(read_meter head 2> /dev/null)" && okk "head meter hook reads $r Wh" || no "head meter hook failed"; else okk "head meter: read by hand"; fi
    if [ -n "$METER_CMD_CLUSTER" ]; then r="$(read_meter cluster 2> /dev/null)" && okk "cluster meter hook reads $r Wh" || no "cluster meter hook failed"; else okk "cluster meter: read by hand"; fi
    if manual_meters; then [ -t 0 ] && okk "terminal available for typing readings" || no "no terminal: meters without a hook cannot be read detached"; fi
    awk -v r="$RES_WH" -v m="$E_MIN_SECONDS" 'BEGIN{ printf "  note     a window needs at least %.0f Wh to stay within 5%% of the display step: a %d s window needs about %.0f W of draw for that\n", 20*r, m, 20*r*3600/m }'
    t="$(awk '{print $1}' /proc/loadavg)"; awk -v l="$t" 'BEGIN{exit !(l < 1.0)}' && okk "head load average $t" || no "head load average is $t: stop the game server and anything else using CPU"
    echo; [ "$bad" -eq 0 ] && say "ready for Series E" || say "$bad problem(s): fix the PROBLEM lines first"
    return "$bad"
}
setstatus() { echo "$1|$(date +%s)|${2:-}" > "$STATUS"; }
run_series() {
    local what="$1"; shift
    mkdir -p "$LOGS" "$RUNS_DIR" "$DATA/results"
    case "$what" in e3) need_tty 0 ;; *) need_tty 1 ;; esac
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2> /dev/null; then die "a Series E run is already in progress (pid $(cat "$PIDF")): $0 stop"; fi
    echo $$ > "$PIDF"; setstatus running "$what $*"
    on_term() { setstatus stopped "stopped by signal"; rm -f "$PIDF"; exit 143; }
    trap on_term TERM INT
    trap 'rc=$?; if [ -f "$PIDF" ]; then if [ "$rc" -eq 0 ]; then setstatus finished "done"; else setstatus failed "exit code $rc"; fi; rm -f "$PIDF"; fi' EXIT
    load_facts; order_nodes
    case "$what" in
        e12) step_devices 1 1 "$@" ;; e1) step_devices 1 0 "$@" ;; e2) step_devices 0 1 "$@" ;;
        e3) step_e3 "$@" ;; e4) step_e4 "$@" ;;
    esac
}
cmd_start() {
    [ "${1:-}" = e3 ] || die "only E3 can run detached: E1, E2 and E4 need you to move plugs and press power buttons"
    manual_meters && die "a detached E3 needs both meter hooks (METER_CMD_HEAD and METER_CMD_CLUSTER): hand-read meters need you at the keyboard"
    mkdir -p "$LOGS"; setsid -f bash "$SELF" $([ "$QUICK" = 1 ] && echo --quick) "$@" >> "$LOGS/session_$(date +%Y%m%d_%H%M).log" 2>&1 < /dev/null
    say "started in the background: $*   (watch with: $0 status | $0 tail)"
}
cmd_status() {
    local st t d state
    [ -f "$STATUS" ] || { echo "no run recorded in $LOGS"; return; }
    IFS='|' read -r st t d < "$STATUS"; state="$st"
    [ "$st" = running ] && { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2> /dev/null || state="DEAD (process gone)"; }
    printf 'state: %s\ntask:  %s  (started %s min ago)\n' "$state" "$d" "$(( ($(date +%s) - t) / 60 ))"
}
cmd_stop() { local pid; pid="$(cat "$PIDF" 2> /dev/null)"; [ -n "$pid" ] || { say "no run in progress"; return; }; kill -TERM -- "-$pid" 2> /dev/null; kill -TERM "$pid" 2> /dev/null; pkill -u "$(id -un)" -f '[x]hpl' 2> /dev/null; say "stop signal sent"; }
cmd_tail() { local f; f="$(ls -t "$LOGS"/session_*.log 2> /dev/null | head -n 1)"; [ -n "$f" ] || die "no session log yet"; tail -n 25 -f "$f"; }
 
cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    check) load_facts; order_nodes; cmd_check ;;
    e1|e2|e3|e4|e12) run_series "$cmd" "$@" ;;
    wolcheck) load_facts; cmd_wolcheck ;;
    woltest) cmd_woltest "$@" ;;
    report) cmd_report "$@" ;;
    start) cmd_start "$@" ;;
    status) cmd_status ;; stop) cmd_stop ;; tail) cmd_tail ;;
    "" | -h | --help) sed -n '2,33p' "$SELF" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command '$cmd' (check e1 e2 e3 e4 e12 report start status stop tail)" ;;
esac
