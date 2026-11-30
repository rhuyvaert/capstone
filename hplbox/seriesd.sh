#!/bin/bash
#
# Series D: Docker versus bare metal. Keep next to dockerimg.sh and seriesd.conf (/apps/hplbox/). Run on the head as clusteruser,
# with the containers up (./dockerimg.sh up) and ./dockerimg.sh smoke passing.
#
#   ./seriesd.sh check                    are the containers, mounts, tuned settings and bare-metal binaries all in place?
#   ./seriesd.sh d1 | d2 | d3 | d4        run one test      (all = d1 d2 d3 d4 in that order)
#   ./seriesd.sh d5                       show the deployment-cost rows dockerimg.sh recorded
#   ./seriesd.sh report d1|d2|d3          paired overhead per node, with a 95% confidence interval (d3: against the C results)
#   ./seriesd.sh start [--quick] d1       the same run, detached (survives logout)     status | stop | tail
#   --quick as the first argument: a short smoke run (2 pairs, small N, short times)
#
#   D1  single-node HPL, bare versus container, every node in D1_NODES, at the fixed N and at the node's maximum N
#   D2  sysbench cpu and memory (bare vs container), fileio (bare disk vs bind mount vs container filesystem)
#   D3  multi-node containerized HPL (host network) against the bare-metal C2 and C3 results
#   D4  iperf3 (bare, container host network, container bridge) and OSU latency/bandwidth (bare vs container host network)
#
# Results go to $DATA/results/cluster_results.csv, test ids D1, D2, D3F (fixed N, compare C2), D3M (maximum N, compare C3), D4.
# Every pair of runs is interleaved and the order alternates from pair to pair, so drift does not favour one side.
 
set -uo pipefail
HERE="$(dirname "$(readlink -f "$0")")"
. "$HERE/seriesd.conf"
 
DATA="${DATA_DIR:-/data}"
HOST="$(hostname -s)"
SELF="$(readlink -f "$0")"
CSV="$DATA/results/cluster_results.csv"
LOGS="$DATA/docker_logs"
RUNS_DIR="$DATA/docker_runs"
STATUS="$LOGS/status"; PIDF="$LOGS/seriesd.pid"
RUNID="$(date +%Y%m%d_%H%M)"
IMAGE="$IMAGE_NAME:$IMAGE_TAG"
HPL_BARE="${HPL_BIN:-$HOME/hpl-run/xhpl}"
HPL_DOCKER=/opt/hpl/xhpl
OSU_BARE=/apps/osu/libexec/osu-micro-benchmarks/mpi
U="$CLUSTER_UID:$CLUSTER_UID"
AGENT="ssh -F $KEYDIR/config"
DEXEC="docker exec -u $U -e OMPI_MCA_plm_ssh_agent='$AGENT' -e PRTE_MCA_plm_ssh_agent='$AGENT'"
PRE='export PATH=/apps/openmpi/bin:$PATH LD_LIBRARY_PATH=/apps/openmpi/lib:/apps/openblas/lib;'
WORKERS="${WORKERS:-$(awk '!/^[[:space:]]*#/ && NF {print $1}' "$HOSTFILE" 2> /dev/null | grep -vx "$HOST" | tr '\n' ' ')}"
ALL="$HOST $WORKERS"
: "${D1_NODES_RUN:=$D1_NODES}" "${D2_NODES:=$D1_NODES}" "${D4_PORT:=5202}" "${D4_REPS:=5}" "${C_RUNS:=5}" "${NCAP:=0}" "${MEM_FRAC:=0.8}" "${DEFAULT_NB:=192}"
: "${RUN_TIMEOUT:=14400}" "${COOL_MARGIN:=5}" "${COOL_WAIT:=600}"
QUICK=0; [ "${1:-}" = --quick ] && { QUICK=1; shift; }
if [ "$QUICK" = 1 ]; then
    D_PAIRS=2; D_REST=2; D1_N_FIX=3840; NCAP=7680; D2_SYSBENCH_CPU_TIME=5; D2_SYSBENCH_MEM=2G; D2_FILEIO_SIZE=256M; D2_FILEIO_TIME=5
    D4_IPERF_SECONDS=5; D4_REPS=1; C_RUNS=1; RUN_TIMEOUT=600; COOL_WAIT=30
fi
 
say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
have() { command -v "$1" > /dev/null 2>&1; }
rec() {
    [ -s "$CSV" ] || echo "date_time,host,test,config,metric,value,unit,notes" > "$CSV"
    printf '%s,%s,%s,%s,%s,%s,%s,"%s"\n' "$(date -Iseconds)" "${REC_HOST:-$HOST}" "$1" "$2" "$3" "$4" "$5" "${6:-}" >> "$CSV"
}
rsh() { local n=$1; shift; if [ "$n" = "$HOST" ]; then bash -c "$*"; else ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$n" "$@"; fi; }
setstatus() { echo "$1|$(date +%s)|${2:-}" > "$STATUS"; }
 
# ---------------------------------------------------------------- planning (same logic as clusterbench.sh)
declare -A CORES MEMKB AVAILKB BASE_TEMP
load_facts() {
    local n
    for n in $ALL; do
        read -r "CORES[$n]" "MEMKB[$n]" "AVAILKB[$n]" _ <<< "$(rsh "$n" "lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l; awk '/^MemTotal:/{print \$2}' /proc/meminfo; awk '/^MemAvailable:/{print \$2}' /proc/meminfo; echo" 2> /dev/null | tr '\n' ' ')"
    done
}
rnode() {
    local f="$DATA/results/${1}_results.csv"
    [ -s "$f" ] || return 0
    awk -F, 'NR==1{old = ($3=="test_id"); next}
             old  && $3=="A7" && $6=="rmax_node" {print $7}
             !old && $3=="A7" && $4=="maxN" && $5=="gflops" && $6!="" {print $6}' "$f" \
        | sort -n | awk '{a[NR]=$1} END{if (NR) print (NR%2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1])/2}'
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
load_tuned() {   # the frozen parameters chosen in C4, from the same state file the C scripts use
    TUNED_NB="$DEFAULT_NB"; TUNED_POL=cores; TUNED_PQ=auto; TUNED_BC=1; TUNED_DP=1
    [ -f "$TUNED_STATE" ] && . "$TUNED_STATE" 2> /dev/null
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
 
# ---------------------------------------------------------------- cool starts
node_temp() {   # CPU package temperature in C on a node, empty if there is no sensor
    rsh "$1" 'for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type 2>/dev/null)" = x86_pkg_temp ] && { echo $(( $(cat $z/temp) / 1000 )); exit; }; done; f=$(grep -lE "coretemp|k10temp" /sys/class/hwmon/hwmon*/name 2>/dev/null | head -n 1); [ -n "$f" ] && echo $(( $(cat ${f%name}temp1_input) / 1000 ))' 2> /dev/null
}
wait_cool() {   # the first call per node, after a rest, takes the idle baseline; later calls wait until within COOL_MARGIN of it
    local n=$1 t i
    sleep "$D_REST"
    t="$(node_temp "$n")"; [ -n "$t" ] || { LAST_TEMP=""; return 0; }
    if [ -z "${BASE_TEMP[$n]:-}" ]; then BASE_TEMP[$n]="$t"; say "  $n: idle baseline ${t} C"; fi
    for (( i = 0; i < COOL_WAIT; i += 10 )); do
        [ "$t" -le $(( BASE_TEMP[$n] + COOL_MARGIN )) ] && break
        sleep 10; t="$(node_temp "$n")"; [ -n "$t" ] || break
    done
    [ -n "$t" ] && [ "$t" -gt $(( BASE_TEMP[$n] + COOL_MARGIN )) ] && say "  $n: still ${t} C (baseline ${BASE_TEMP[$n]}), running anyway"
    LAST_TEMP="$t"
}
order_for() {   # order_for PAIR mode1 mode2 ...   -> the modes, rotated so the first one changes every pair
    local pair=$1 k i; shift
    k=$(( (pair - 1) % $# ))
    for (( i = 0; i < $#; i++ )); do eval "echo \${$(( (k + i) % $# + 1 ))}"; done
}
 
# ---------------------------------------------------------------- D1: single-node HPL, bare versus container
RUNNO=0
parse_hpl() { awk '/^W[RC][0-9A-Z]+ /{t=$6; g=$7} /\|\|Ax-b\|\|_oo\/\(eps/{if ($NF=="PASSED") printf "%.3f %s", g, t}' "$1" 2> /dev/null; }
run_hpl_single() {   # run_hpl_single MODE NODE N NB PAIR
    local mode=$1 node=$2 n=$3 nb=$4 pair=$5 plan r p q work log mpi cmd gf ts notes
    plan="$(plan_ranks "$node" "$D1_RANK_POLICY")"; IFS=: read -r _ r _ <<< "$plan"
    read -r p q <<< "$(grid_mode "$r" "$TUNED_PQ")"
    RUNNO=$(( RUNNO + 1 ))
    work="$RUNS_DIR/${RUNID}_D1_${mode}_${node}_$RUNNO"; mkdir -p "$work"
    hpl_dat "$n" "$nb" "$p" "$q" "$TUNED_BC" "$TUNED_DP" > "$work/HPL.dat"
    mpi="mpirun $MPI_FLAGS --bind-to core -np $r --host $node:$r -x OPENBLAS_NUM_THREADS=1 --wdir $work"
    if [ "$mode" = bare ]; then cmd="$PRE timeout $RUN_TIMEOUT $mpi $HPL_BARE"
    else cmd="timeout $RUN_TIMEOUT $DEXEC $CONT $mpi $HPL_DOCKER"; fi
    log="$LOGS/${RUNID}_D1_${node}_${mode}_N${n}_p${pair}.txt"
    echo "# $cmd" > "$log"
    wait_cool "$node"
    notes="node=$node pair=$pair ranks=$r N=$n NB=$nb grid=${p}x$q temp_c=${LAST_TEMP:-na}"
    say "D1 $node $mode N=$n pair $pair"
    rsh "$node" "$cmd" >> "$log" 2>&1
    read -r gf ts <<< "$(parse_hpl "$log")"
    if [ -n "${gf:-}" ]; then
        REC_HOST="$node" rec D1 "$mode:N=$n" gflops "$gf" GFLOPS "$notes"
        REC_HOST="$node" rec D1 "$mode:N=$n" time_s "$ts" s "$notes"
        say "  -> $gf GFLOPS in ${ts}s"
    else
        REC_HOST="$node" rec D1 "$mode:N=$n" invalid_run 1 flag "$notes see $log"
        say "  -> no valid result, see $log"
    fi
    rm -rf "$work"
}
step_d1() {
    local node nb nfix nm n pair m ns
    load_tuned; nb="$TUNED_NB"; nfix=$(( D1_N_FIX / nb * nb ))
    for node in ${*:-$D1_NODES_RUN}; do
        nm="$(nmax_for_plan "$node" "$D1_RANK_POLICY" "$nb")"
        ns="$nfix"; [ "$nm" -gt "$nfix" ] && ns="$nfix $nm"
        [ "$nm" -lt "$nfix" ] && { say "D1 $node: memory limit N=$nm is below the fixed N=$nfix, skipping the fixed size"; ns="$nm"; }
        for n in $ns; do
            say "D1 $node: N=$n NB=$nb, $D_PAIRS pairs"
            for pair in $(seq "$D_PAIRS"); do
                for m in $(order_for "$pair" bare docker); do run_hpl_single "$m" "$node" "$n" "$nb" "$pair"; done
            done
        done
    done
}
 
# ---------------------------------------------------------------- D2: other workloads
sbcmd() {   # sbcmd MODE [workdir]   -> the command prefix that runs sysbench in that environment
    case "$1" in
        bare)    echo "sysbench" ;;
        docker)  echo "$DEXEC $CONT sysbench" ;;
        bind)    echo "$DEXEC -w /localbind $CONT sysbench" ;;
        overlay) echo "$DEXEC -w /tmp/fio $CONT sysbench" ;;
    esac
}
d2_rec() { REC_HOST="$1" rec D2 "$2:$3" "$4" "${5:-}" "$6" "node=$1 pair=$7 $8"; }
d2_cpu() {   # node mode threads pair
    local v; v="$(rsh "$1" "$(sbcmd "$2") cpu --cpu-max-prime=20000 --threads=$3 --time=$D2_SYSBENCH_CPU_TIME run" 2> /dev/null | awk '/events per second/{print $NF}')"
    [ -n "$v" ] && { d2_rec "$1" "$2" "cpu_t$3" events_per_sec "${v}" ev/s "$4" "threads=$3"; say "  D2 $1 $2 cpu t$3: $v ev/s"; } || say "  D2 $1 $2 cpu t$3: no result"
}
d2_mem() {
    local v; v="$(rsh "$1" "$(sbcmd "$2") memory --memory-block-size=1M --memory-total-size=$D2_SYSBENCH_MEM --threads=$3 run" 2> /dev/null | awk '/MiB transferred/{gsub(/[()]/, ""); for (i = 1; i <= NF; i++) if ($i == "MiB/sec") print $(i-1)}')"
    [ -n "$v" ] && { d2_rec "$1" "$2" "mem_t$3" mib_s "$v" MiB/s "$4" "threads=$3"; say "  D2 $1 $2 mem t$3: $v MiB/s"; } || say "  D2 $1 $2 mem t$3: no result"
}
d2_fileio() {   # node mode pair: bare (host disk), bind (host disk through the bind mount), overlay (container filesystem)
    local n=$1 m=$2 sb out rd wr dir
    sb="$(sbcmd "$m")"
    case "$m" in
        bare)    dir=/var/tmp/hplbox_bare; rsh "$n" "mkdir -p $dir"; sb="cd $dir && sysbench" ;;
        bind)    rsh "$n" "mkdir -p /var/tmp/hplbox" ;;
        overlay) rsh "$n" "$DEXEC $CONT mkdir -p /tmp/fio" ;;
    esac
    local opts="--file-total-size=$D2_FILEIO_SIZE"
    rsh "$n" "$sb fileio $opts prepare" > /dev/null 2>&1
    out="$(rsh "$n" "$sb fileio $opts --file-test-mode=rndrw --file-extra-flags=direct --time=$D2_FILEIO_TIME run" 2> /dev/null)"
    rsh "$n" "$sb fileio $opts cleanup" > /dev/null 2>&1
    rd="$(echo "$out" | awk '/read, MiB\/s:/{print $NF}')"; wr="$(echo "$out" | awk '/written, MiB\/s:/{print $NF}')"
    if [ -n "$rd" ]; then
        d2_rec "$n" "$m" fileio read_mib_s "$rd" MiB/s "$3" "size=$D2_FILEIO_SIZE"; d2_rec "$n" "$m" fileio write_mib_s "$wr" MiB/s "$3" "size=$D2_FILEIO_SIZE"
        say "  D2 $n $m fileio: read $rd MiB/s, write $wr MiB/s"
    else say "  D2 $n $m fileio: no result"; fi
}
step_d2() {
    local node pair m c
    for node in ${*:-$D2_NODES}; do
        c="${CORES[$node]:-1}"
        say "D2 $node: $D_PAIRS pairs"
        for pair in $(seq "$D_PAIRS"); do
            for m in $(order_for "$pair" bare docker); do
                wait_cool "$node"; d2_cpu "$node" "$m" 1 "$pair"; d2_cpu "$node" "$m" "$c" "$pair"
                d2_mem "$node" "$m" 1 "$pair"; d2_mem "$node" "$m" "$c" "$pair"
            done
            for m in $(order_for "$pair" bare bind overlay); do wait_cool "$node"; d2_fileio "$node" "$m" "$pair"; done
        done
    done
}
 
# ---------------------------------------------------------------- D3: multi-node HPL in containers (host network)
GF=""
run_hpl_multi() {   # run_hpl_multi TEST CFG NODES N NB
    local test=$1 cfg=$2 nodes=$3 n=$4 nb=$5 pol="$TUNED_POL" plan e nn r t R=0 p q work log ctx="" bind="--bind-to core" notes ts nl
    plan="$(plan_ranks "$nodes" "$pol")"
    for e in $plan; do IFS=: read -r nn r t <<< "$e"; R=$(( R + r )); done
    read -r p q <<< "$(grid_mode "$R" "$TUNED_PQ")"
    RUNNO=$(( RUNNO + 1 ))
    work="$RUNS_DIR/${RUNID}_${test}_$RUNNO"; mkdir -p "$work"
    hpl_dat "$n" "$nb" "$p" "$q" "$TUNED_BC" "$TUNED_DP" > "$work/HPL.dat"
    for e in $plan; do
        IFS=: read -r nn r t <<< "$e"
        ctx="${ctx:+$ctx : }-np $r --host $nn:$r -x OPENBLAS_NUM_THREADS=$t --wdir $work $HPL_DOCKER"
    done
    [ "$pol" = one ] && bind="--bind-to none"
    nl="$(echo $nodes | tr ' ' '+')"
    notes="net=host nodes=$nl ranks=$R N=$n NB=$nb grid=${p}x$q policy=$pol"
    log="$LOGS/${RUNID}_${test}_${cfg//[:+]/_}_$RUNNO.txt"
    echo "# $DEXEC $CONT mpirun $MPI_FLAGS $bind $ctx" > "$log"
    say "HPL $test/$cfg in containers: $notes"
    ( cd "$work" && eval "timeout $RUN_TIMEOUT $DEXEC $CONT mpirun $MPI_FLAGS $bind $ctx" >> "$log" 2>&1 )
    read -r GF ts <<< "$(parse_hpl "$log")"
    if [ -n "${GF:-}" ]; then
        rec "$test" "$cfg" gflops "$GF" GFLOPS "$notes"; rec "$test" "$cfg" time_s "$ts" s "$notes"; say "  -> $GF GFLOPS in ${ts}s"
    else rec "$test" "$cfg" invalid_run 1 flag "$notes see $log"; say "  -> no valid result, see $log"; fi
    rm -rf "$work"; sleep "$D_REST"
}
step_d3() {
    local cfgs="${*:-$D3_CONFIGS}" run c nodes nb n nm
    load_tuned; nb="$TUNED_NB"; n=$(( D1_N_FIX / nb * nb ))
    say "D3: containers, host network, N=$n (fixed) and each configuration's maximum N, $C_RUNS runs"
    for run in $(seq "$C_RUNS"); do
        for c in $cfgs; do
            nodes="$(config_nodes "$c")"
            nm="$(nmax_for_plan "$nodes" "$TUNED_POL" "$nb")"
            [ "$nm" -ge "$n" ] && run_hpl_multi D3F "$c" "$nodes" "$n" "$nb"
            run_hpl_multi D3M "$c" "$nodes" "$nm" "$nb"
        done
    done
}
 
# ---------------------------------------------------------------- D4: network inside containers
d4_iperf() {   # d4_iperf MODE SERVER CLIENT STREAMS DIR(fwd|rev) REP
    local mode=$1 srv=$2 cli=$3 P=$4 dir=$5 rep=$6 sip rflag="" out v sc cc
    sip="192.168.10.1"; [ "$srv" != "$HOST" ] && sip="$(getent hosts "$srv" | awk '{print $1; exit}')"
    [ "$dir" = rev ] && rflag="-R"
    case "$mode" in
        bare)   sc="iperf3 -s -1 -p $D4_PORT -D";                          cc="iperf3 -c $sip -p $D4_PORT -t $D4_IPERF_SECONDS -P $P $rflag -f m" ;;
        host)   sc="docker exec -d $CONT iperf3 -s -1 -p $D4_PORT";        cc="$DEXEC $CONT iperf3 -c $sip -p $D4_PORT -t $D4_IPERF_SECONDS -P $P $rflag -f m" ;;
        bridge) sc="docker run -d --rm --name d4srv -p $D4_PORT:$D4_PORT $IMAGE iperf3 -s -1 -p $D4_PORT"
                cc="docker run --rm $IMAGE iperf3 -c $sip -p $D4_PORT -t $D4_IPERF_SECONDS -P $P $rflag -f m" ;;
    esac
    rsh "$srv" "$sc" > /dev/null 2>&1; sleep 2
    out="$(rsh "$cli" "$cc" 2> /dev/null)"
    v="$(echo "$out" | awk '/receiver/{for (i = 1; i <= NF; i++) if ($i ~ /bits\/sec/) x = $(i-1)} END{print x}')"
    rsh "$srv" "docker rm -f d4srv; pkill -f '[i]perf3 -s'" > /dev/null 2>&1
    if [ -n "$v" ]; then
        REC_HOST="$cli" rec D4 "$mode:iperf_P${P}_$dir" mbit_s "$v" Mbit/s "node=$cli server=$srv pair=$rep"; say "  D4 iperf $mode P$P $dir: $v Mbit/s"
    else say "  D4 iperf $mode P$P $dir: no result"; fi
}
d4_osu() {   # d4_osu MODE NODEA NODEB REP
    local mode=$1 a=$2 b=$3 rep=$4 t bin out v arg cmd
    for t in $D4_OSU; do
        if [ "$mode" = bare ]; then
            case "$t" in osu_latency|osu_bw|osu_bibw) bin="$OSU_BARE/pt2pt/$t" ;; *) bin="$OSU_BARE/collective/$t" ;; esac
            cmd="$PRE mpirun $MPI_FLAGS -np 2 --host $a:1,$b:1 $bin"
        else cmd="$DEXEC $CONT mpirun $MPI_FLAGS -np 2 --host $a:1,$b:1 $t"; fi
        out="$(rsh "$a" "$cmd" 2> /dev/null)"
        case "$t" in osu_latency) arg=8 ;; *) arg=1048576 ;; esac
        v="$(echo "$out" | awk -v s="$arg" '$1 == s {print $2}')"
        if [ -n "$v" ]; then
            REC_HOST="$b" rec D4 "$mode:$t" "size_${arg}" "$v" "$([ "$t" = osu_latency ] && echo us || echo MB/s)" "nodes=$a+$b pair=$rep"
            say "  D4 $t $mode (size $arg): $v"
        else say "  D4 $t $mode: no result"; fi
    done
}
step_d4() {
    local srv="$HOST" cli rep m P dir
    cli="${D4_CLIENT:-$(echo $ORDER | awk '{print $1}')}"
    [ -n "$cli" ] || die "no worker to use as the D4 client (set D4_CLIENT)"
    say "D4: server $srv, client $cli, $D4_REPS repetitions"
    for rep in $(seq "$D4_REPS"); do
        for P in 1 4; do for dir in fwd rev; do
            for m in $(order_for "$rep" bare host bridge); do wait_cool "$cli"; d4_iperf "$m" "$srv" "$cli" "$P" "$dir" "$rep"; done
        done; done
        for m in $(order_for "$rep" bare host); do d4_osu "$m" "$srv" "$cli" "$rep"; done
    done
}
 
# ---------------------------------------------------------------- reports
report_pairs() {   # paired overhead O = (bare - other) / bare * 100 per pair, mean, 95% CI (t), medians
    awk -F, -v T="$1" '
    BEGIN { split("12.706 4.303 3.182 2.776 2.571 2.447 2.365 2.306 2.262 2.228 2.201 2.179 2.160 2.145 2.131 2.120 2.110 2.101 2.093 2.086 2.080 2.074 2.069 2.064 2.060 2.056 2.052 2.048 2.045 2.042", TT, " ") }
    function tc(df) { if (df < 1) return 0; if (df > 30) return 1.96; return TT[df] + 0 }
    function med(arr, n,   i, j, t, a) { for (i = 1; i <= n; i++) a[i] = arr[i]; for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }; return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    $3 == T && $5 ~ /^(gflops|events_per_sec|mib_s|read_mib_s|write_mib_s|mbit_s)$/ {
        i = index($4, ":"); if (i == 0) next; mode = substr($4, 1, i - 1); tag = substr($4, i + 1)
        if (!match($8, /pair=[0-9]+/)) next
        pr = substr($8, RSTART + 5, RLENGTH - 5) + 0
        key = $2 SUBSEP tag SUBSEP $5
        v[key, mode, pr] = $6 + 0; seen[key] = 1; if (pr > maxp[key]) maxp[key] = pr
        if (index(modes[key], " " mode " ") == 0) modes[key] = modes[key] " " mode " "
    }
    END {
        printf "%-10s %-16s %-14s %-9s %5s %12s %12s %9s %22s\n", "node", "case", "metric", "vs bare", "pairs", "median bare", "median other", "mean O %", "95% CI (O %)"
        for (key in seen) {
            split(key, k, SUBSEP); nm = split(modes[key], ml, " ")
            for (q = 1; q <= nm; q++) { m = ml[q]; if (m == "bare") continue
                n = 0; nb = 0; no = 0; s = 0; ss = 0
                for (pr = 1; pr <= maxp[key]; pr++) if (((key, "bare", pr) in v) && ((key, m, pr) in v) && v[key, "bare", pr] > 0) {
                    b = v[key, "bare", pr]; x = v[key, m, pr]; d = (b - x) / b * 100; n++; s += d; ss += d * d; B[++nb] = b; X[++no] = x }
                if (n < 1) continue
                mean = s / n; sd = (n > 1) ? sqrt((ss - n * mean * mean) / (n - 1)) : 0; ci = (n > 1) ? tc(n - 1) * sd / sqrt(n) : 0
                verdict = (n < 2) ? "n<2" : ((mean - ci <= 0 && mean + ci >= 0) ? "  (includes 0)" : "")
                printf "%-10s %-16s %-14s %-9s %5d %12.2f %12.2f %9.2f %12.2f to %-6.2f%s\n", k[1], k[2], k[3], m, n, med(B, nb), med(X, no), mean, mean - ci, mean + ci, verdict
            }
        }
    }' "$CSV" 2> /dev/null | { IFS= read -r h; echo "$h"; sort; }
}
report_d3() {   # container median against the bare-metal C2 / C3 median for the same configuration
    awk -F, '
    function med(arr, n,   i, j, t, a) { for (i = 1; i <= n; i++) a[i] = arr[i]; for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }; return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    $5 == "gflops" && ($3 == "C2" || $3 == "C3" || $3 == "D3F" || $3 == "D3M") { k = $3 SUBSEP $4; c[k]++; val[k, c[k]] = $6 + 0; cfg[$4] = 1 }
    END {
        printf "%-8s %-10s %6s %12s %6s %12s %9s\n", "compare", "config", "bare n", "bare median", "dock n", "dock median", "O %"
        split("C2:D3F C3:D3M", pr, " ")
        for (i = 1; i <= 2; i++) { split(pr[i], q, ":")
            for (cf in cfg) { kb = q[1] SUBSEP cf; kd = q[2] SUBSEP cf; if (!(kb in c) || !(kd in c)) continue
                for (j = 1; j <= c[kb]; j++) B[j] = val[kb, j]; for (j = 1; j <= c[kd]; j++) D[j] = val[kd, j]
                mb = med(B, c[kb]); md = med(D, c[kd])
                printf "%-8s %-10s %6d %12.2f %6d %12.2f %9.2f\n", q[1] " vs " q[2], cf, c[kb], mb, c[kd], md, (mb - md) / mb * 100 } } }' "$CSV" 2> /dev/null | { IFS= read -r h; echo "$h"; sort; }
}
cmd_report() {
    [ -s "$CSV" ] || die "no results yet in $CSV"
    case "${1:-}" in
        d1) report_pairs D1 ;;
        d2) report_pairs D2 ;;
        d3) report_d3 ;;
        d4) report_pairs D4; echo; echo "(OSU rows are recorded per repetition: bare vs host rows above, bridge is measured with iperf3 only)" ;;
        *) die "usage: $0 report d1|d2|d3|d4" ;;
    esac
    echo; echo "O = (bare - other) / bare x 100: positive means the container is slower. An interval that includes 0 means indistinguishable from noise."
}
cmd_d5() {
    [ -s "$CSV" ] || die "no results yet"
    echo "Deployment cost recorded by dockerimg.sh:"
    awk -F, '$3 == "D5" {printf "  %-12s %-12s %-18s %10s %-4s %s\n", substr($1, 1, 10), $2, $5, $6, $7, $4}' "$CSV"
    echo; echo "Still manual: stopwatch from a freshly installed node to its first containerized HPL run, against the scripted bare-metal path (FR2/NFR3)."
}
 
# ---------------------------------------------------------------- check and run control
cmd_check() {
    local bad=0 n t up mnt
    okk() { printf '  ok       %s\n' "$*"; }; no() { printf '  PROBLEM  %s\n' "$*"; bad=$(( bad + 1 )); }
    echo "== containers and mounts"
    for n in $ALL; do
        up="$(rsh "$n" "docker inspect --format '{{.State.Running}}' $CONT 2> /dev/null")"
        [ "$up" = true ] && okk "$n: container $CONT running" || { no "$n: container $CONT not running (./dockerimg.sh up)"; continue; }
        rsh "$n" "docker exec $CONT test -d /localbind" > /dev/null 2>&1 && okk "$n: /localbind mounted" || no "$n: /localbind missing: run ./dockerimg.sh down and ./dockerimg.sh up (the mount was added for D2)"
        rsh "$n" "test -x $HPL_BARE" > /dev/null 2>&1 && okk "$n: bare-metal xhpl at $HPL_BARE" || no "$n: no xhpl at $HPL_BARE"
        rsh "$n" "command -v sysbench > /dev/null && command -v iperf3 > /dev/null" > /dev/null 2>&1 && okk "$n: sysbench and iperf3 on the host" || no "$n: sysbench or iperf3 missing on the host"
    done
    echo "== settings"
    load_tuned; okk "frozen HPL parameters: NB=$TUNED_NB policy=$TUNED_POL grid=$TUNED_PQ bcast=$TUNED_BC depth=$TUNED_DP  (from $TUNED_STATE)"
    [ -f "$TUNED_STATE" ] || no "no $TUNED_STATE: run C4 first so the tuned parameters are frozen (defaults are used otherwise)"
    t="$(awk '{print $1}' /proc/loadavg)"; awk -v l="$t" 'BEGIN{exit !(l < 1.0)}' && okk "head load average $t" || no "head load average is $t: stop the game server and anything else using CPU first"
    for n in $ALL; do t="$(node_temp "$n")"; [ -n "$t" ] && okk "$n: ${t} C now" || no "$n: no temperature sensor found (cool starts will not be checked)"; done
    [ -f "$OSU_BARE/pt2pt/osu_latency" ] && okk "OSU on the host" || no "OSU micro-benchmarks not built on the host (./cluster.sh build-osu)"
    echo; [ "$bad" -eq 0 ] && say "ready for Series D" || say "$bad problem(s): fix the PROBLEM lines first"
    return "$bad"
}
node_cleanup() {   # a killed client does not stop what it started on the other side
    local n
    for n in $ALL; do rsh "$n" "pkill -u $(id -un) -f '[x]hpl'; pkill -u $(id -un) -f '[i]perf3 -s'; docker exec $CONT pkill -f '[x]hpl|[i]perf3|[s]ysbench' 2> /dev/null; docker rm -f d4srv" > /dev/null 2>&1 || true; done
}
run_series() {
    local what="$1"; shift
    mkdir -p "$LOGS" "$RUNS_DIR" "$DATA/results"
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2> /dev/null; then die "a Series D run is already in progress (pid $(cat "$PIDF")): $0 stop"; fi
    echo $$ > "$PIDF"; setstatus running "$what $*"
    on_term() { node_cleanup; setstatus stopped "stopped by signal"; rm -f "$PIDF"; exit 143; }
    trap on_term TERM INT
    trap 'rc=$?; if [ -f "$PIDF" ]; then if [ "$rc" -eq 0 ]; then setstatus finished "done"; else setstatus failed "exit code $rc"; fi; rm -f "$PIDF"; fi' EXIT
    load_facts; order_nodes
    case "$what" in
        d1) step_d1 "$@" ;; d2) step_d2 "$@" ;; d3) step_d3 "$@" ;; d4) step_d4 ;;
        all) for s in d1 d2 d3 d4; do setstatus running "$s"; say "===== $s ====="; "step_$s" || say "$s failed"; done ;;
    esac
}
cmd_start() { mkdir -p "$LOGS"; setsid -f bash "$SELF" $([ "$QUICK" = 1 ] && echo --quick) "$@" >> "$LOGS/session_$(date +%Y%m%d_%H%M).log" 2>&1 < /dev/null; say "started in the background: $*   (watch with: $0 status | $0 tail)"; }
cmd_status() {
    local st t d state
    [ -f "$STATUS" ] || { echo "no run recorded in $LOGS"; return; }
    IFS='|' read -r st t d < "$STATUS"; state="$st"
    [ "$st" = running ] && { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2> /dev/null || state="DEAD (process gone)"; }
    printf 'state: %s\ntask:  %s  (started %s min ago)\n' "$state" "$d" "$(( ($(date +%s) - t) / 60 ))"
}
cmd_stop() { local pid; pid="$(cat "$PIDF" 2> /dev/null)"; [ -n "$pid" ] || { say "no run in progress"; return; }; kill -TERM -- "-$pid" 2> /dev/null && say "stop signal sent (leftover processes on the nodes are cleaned up)" || say "could not signal $pid"; }
cmd_tail() { local f; f="$(ls -t "$LOGS"/session_*.log 2> /dev/null | head -n 1)"; [ -n "$f" ] || die "no session log yet"; tail -n 25 -f "$f"; }
 
cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    check) load_facts; order_nodes; cmd_check ;;
    d1|d2|d3|d4|all) run_series "$cmd" "$@" ;;
    d5) cmd_d5 ;;
    report) cmd_report "$@" ;;
    start) cmd_start "$@" ;;
    status) cmd_status ;; stop) cmd_stop ;; tail) cmd_tail ;;
    "" | -h | --help) sed -n '2,19p' "$SELF" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command '$cmd' (check d1 d2 d3 d4 all d5 report start status stop tail)" ;;
esac
