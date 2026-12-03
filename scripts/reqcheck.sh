#!/bin/bash
#
# Series F: requirement checks (FR1-FR4, NFR1-NFR5). Run on the head as clusteruser (/apps/reqcheck.sh).
#
#   ./reqcheck.sh safe                 run every automatic, non-disruptive check: fr1 fr3 fr4 nfr4 nfr5
#   ./reqcheck.sh fr1|fr3|fr4|nfr4|nfr5   one check
#   ./reqcheck.sh fr4 --reboot NODE    FR4 plus the reboot test (reboots NODE and waits for its mounts)
#   ./reqcheck.sh fr2 start NODE | step "what you did" [--manual] | stop     stopwatch for provisioning (FR2, NFR3 rebuild)
#   ./reqcheck.sh nfr1 before|after    snapshot the sync repo before adding a node, then diff after
#   ./reqcheck.sh nfr2 a|b|c|d NODE    guided failure tests (a: idle node off, b: kill during HPL, c: cable, d: rejoin)
#   ./reqcheck.sh nfr3 scan [REPO]     scan the repo for hand-edited values (UID, interface names, hostnames, hashes)
#   ./reqcheck.sh mark ID PASS|FAIL "note"   record a result you checked by hand
#   ./reqcheck.sh summary              latest verdict per test
#
# Every check writes its evidence under $DATA/requirement_checks/<run>/ and one row per test (test F, metric verdict) into
# $DATA/results/cluster_results.csv with the value PASS, FAIL or MANUAL (MANUAL = the script collected evidence, a person decides).
 
set -uo pipefail
DATA="${DATA_DIR:-/data}"; HOST="$(hostname -s)"; SELF="$(readlink -f "$0")"
CSV="$DATA/results/cluster_results.csv"; RUNID="$(date +%Y%m%d_%H%M)"; EV="$DATA/requirement_checks/$RUNID"
HPL="${HPL_BIN:-$HOME/hpl-run/xhpl}"; PART="${PARTITION:-workers}"; UID_WANT="${CLUSTER_UID:-2001}"
REPO="${SYNC_REPO:-/local/rhuyvaer/cluster-config-repo}"; OSU_DIR="${OSU_DIR:-/apps/osu/libexec/osu-micro-benchmarks/mpi/pt2pt}"
MPI="--prefix /apps/openmpi --mca btl_tcp_if_include 192.168.10.0/24 --mca oob_tcp_if_include 192.168.10.0/24"
WORKERS="${WORKERS:-$(awk '!/^[[:space:]]*#/ && NF {print $1}' "$HOME/hostfile" 2> /dev/null | grep -vx "$HOST" | tr '\n' ' ')}"
EXPECT_PORTS="${EXPECT_PORTS:-22 111 2049 5000 5201 6817 6818 6819 53 123 631}"   # expected on every node (edit)
EXPECT_PORTS_HEAD="${EXPECT_PORTS_HEAD:-80 81 443 8000 8080 8085 8090 8200 9443}"   # expected on the head only: game server / web panels, visible on the home LAN
EXPECT_PORTS_WORKER="${EXPECT_PORTS_WORKER:-2222}"                                   # expected on workers: Docker sshd
EPH_MIN="$(awk '{print $1}' /proc/sys/net/ipv4/ip_local_port_range 2> /dev/null || echo 32768)"   # listeners in the ephemeral range are counted, not flagged
export PATH="/apps/openmpi/bin:$PATH" LD_LIBRARY_PATH="/apps/openmpi/lib:/apps/openblas/lib:${LD_LIBRARY_PATH:-}"
MOUNTS="${FR4_MOUNTS:-/home/clusteruser /apps /data}"   # on the workers /home itself is not a mount, only /home/clusteruser is
 
say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
rsh() { local n=$1; shift; if [ "$n" = "$HOST" ]; then bash -c "$*"; else ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$n" "$@"; fi; }
rec() { mkdir -p "$(dirname "$CSV")"; [ -s "$CSV" ] || echo "date_time,host,test,config,metric,value,unit,notes" > "$CSV"
        printf '%s,%s,F,%s,verdict,%s,flag,"%s"\n' "$(date -Iseconds)" "$HOST" "$1" "$2" "${3:-}" >> "$CSV"; }
verdict() { # verdict ID PASS|FAIL|MANUAL "notes"
    printf '  %-6s %-7s %s\n' "$1" "$2" "${3:-}"; rec "$1" "$2" "${3:-}"; echo "$1 $2 ${3:-}" >> "$EV/verdicts.txt"; }
need_nodes() { [ -n "$WORKERS" ] || die "no workers found (set WORKERS or fill ~/hostfile)"; }
ALL() { echo "$HOST $WORKERS"; }
 
# ---------------------------------------------------------------- FR1: launch from the head only
fr1() {
    local ok=1 n3 out
    need_nodes; n3="$(echo $WORKERS | tr ' ' '\n' | head -n 3 | tr '\n' ' ')"
    say "FR1: mpirun and sbatch from the head across $(echo $n3 | wc -w) workers, no worker login"
    out="$(mpirun $MPI --host "$(echo $n3 | sed 's/ *$//; s/ /:1,/g'):1" -np "$(echo $n3 | wc -w)" hostname 2>&1)"; echo "$out" > "$EV/fr1_mpirun.txt"
    [ "$(echo "$out" | sort -u | grep -c .)" -ge 3 ] || ok=0
    sinfo > "$EV/fr1_sinfo.txt" 2>&1; squeue > "$EV/fr1_squeue_before.txt" 2>&1
    out="$(sbatch --wait -p "$PART" -N 3 -J fr1 -o "$EV/fr1_sbatch.out" --wrap='srun hostname' 2>&1)"; echo "$out" >> "$EV/fr1_sbatch.txt"
    [ "$(sort -u "$EV/fr1_sbatch.out" 2> /dev/null | grep -c .)" -ge 3 ] || ok=0
    squeue > "$EV/fr1_squeue_after.txt" 2>&1
    [ "$ok" = 1 ] && verdict FR1 PASS "mpirun and sbatch ran on 3+ distinct nodes from $HOST" || verdict FR1 FAIL "see $EV/fr1_*"
}
 
# ---------------------------------------------------------------- FR3: hello, OSU, valid HPL
fr3() {
    local ok=1 hosts r n c total=0 p q out res
    need_nodes; say "FR3: hello on every rank, OSU, and one valid HPL run"
    hosts=""; for n in $(ALL); do c="$(rsh "$n" "lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l")"; hosts="$hosts${hosts:+,}$n:$c"; total=$(( total + c )); done
    out="$(mpirun $MPI --host "$hosts" -np "$total" hostname 2>&1)"; echo "$out" > "$EV/fr3_hello.txt"
    [ "$(echo "$out" | grep -c .)" -eq "$total" ] && [ "$(echo "$out" | sort -u | grep -c .)" -eq "$(echo $(ALL) | wc -w)" ] \
        && say "  hello: $total ranks reported from every node" || { ok=0; say "  hello FAILED ($(echo "$out" | grep -c .) of $total ranks)"; }
    if [ -x "$OSU_DIR/osu_latency" ]; then
        mpirun $MPI --host "$HOST:1,$(echo $WORKERS | awk '{print $1}'):1" -np 2 "$OSU_DIR/osu_latency" -m 8:8 > "$EV/fr3_osu_latency.txt" 2>&1
        grep -qE '^8[[:space:]]+[0-9.]+' "$EV/fr3_osu_latency.txt" && say "  OSU osu_latency ran" || { ok=0; say "  OSU FAILED"; }
    else ok=0; say "  OSU not found at $OSU_DIR (set OSU_DIR)"; fi
    read -r p q <<< "$(awk -v r="$total" 'BEGIN{p = int(sqrt(r)); while (r%p) p--; print p, r/p}')"
    mkdir -p "$EV/hpl"; cat > "$EV/hpl/HPL.dat" <<EOF
HPLinpack benchmark input file
x
HPL.out
6
1
${FR3_N:-8000}
1
192
0
1
$p
$q
16.0
1
2
1
4
1
2
1
2
1
1
1
1
2
64
0
0
1
8
EOF
    ( cd "$EV/hpl" && timeout 3600 mpirun $MPI --host "$hosts" -np "$total" --bind-to core -x OPENBLAS_NUM_THREADS=1 --wdir "$EV/hpl" "$HPL" > "$EV/fr3_hpl.txt" 2>&1 )
    res="$(awk '/\|\|Ax-b\|\|_oo\/\(eps/{print $NF}' "$EV/fr3_hpl.txt" | head -n 1)"
    [ "$res" = PASSED ] && say "  HPL residual PASSED" || { ok=0; say "  HPL residual: ${res:-none}"; }
    [ "$ok" = 1 ] && verdict FR3 PASS "every rank reported, OSU ran, HPL residual passed ($total ranks)" || verdict FR3 FAIL "see $EV/fr3_*"
}
 
# ---------------------------------------------------------------- FR4: shared files, ownership, read-only /apps, concurrent writes, reboot
fr4() {
    local ok=1 n m d="$DATA/fr4_$RUNID" seen own cnt exp sum h
    local reboot=""; [ "${1:-}" = --reboot ] && reboot="${2:-}"
    need_nodes; mkdir -p "$d"; say "FR4: shared files and ownership"
    for n in $(ALL); do rsh "$n" "touch $d/created_on_$n" 2> /dev/null; done
    exp="$(echo $(ALL) | wc -w)"
    for n in $(ALL); do
        seen="$(rsh "$n" "ls -ln $d | grep created_on_ | awk '{print \$3}' | sort -u | tr '\n' ' '" 2> /dev/null)"
        cnt="$(rsh "$n" "ls $d | grep -c created_on_" 2> /dev/null)"
        [ "$cnt" = "$exp" ] && [ "$(echo $seen)" = "$UID_WANT" ] || { ok=0; say "  $n sees $cnt/$exp files, owners: ${seen:-none}"; }
    done
    ls -ln "$d" > "$EV/fr4_ls_ln.txt"
    say "FR4: /apps must be read-only on workers"
    for n in $WORKERS; do rsh "$n" "touch /apps/.fr4_probe_$$" > /dev/null 2>&1 && { ok=0; say "  $n CAN write to /apps"; rsh "$n" "rm -f /apps/.fr4_probe_$$"; }; done
    say "FR4: all nodes write 100 MB to $DATA at once"
    for n in $(ALL); do
        ( rsh "$n" "head -c 104857600 /dev/urandom > /tmp/fr4_$n.bin && sha256sum /tmp/fr4_$n.bin | cut -d' ' -f1 > /tmp/fr4_$n.sum && cp /tmp/fr4_$n.bin $d/$n.bin && sync" 2> /dev/null ) &
    done; wait
    for n in $(ALL); do
        sum="$(rsh "$n" "cat /tmp/fr4_$n.sum" 2> /dev/null)"; h="$(sha256sum "$d/$n.bin" 2> /dev/null | cut -d' ' -f1)"
        echo "$n local=$sum head=$h" >> "$EV/fr4_checksums.txt"
        [ -n "$sum" ] && [ "$sum" = "$h" ] || { ok=0; say "  $n checksum mismatch or missing"; }
        rsh "$n" "rm -f /tmp/fr4_$n.bin /tmp/fr4_$n.sum" 2> /dev/null
    done
    for n in $(ALL); do echo "== $n"; for m in $MOUNTS; do rsh "$n" "findmnt -n $m" 2> /dev/null || echo "$m: NOT MOUNTED"; done; done > "$EV/fr4_findmnt.txt"
    if [ -n "$reboot" ]; then
        say "FR4: rebooting $reboot and waiting for it to remount by itself"
        rsh "$reboot" 'sudo -n systemctl reboot' > /dev/null 2>&1 || ok=0
        local i up=0; for (( i = 0; i < 60; i++ )); do ping -c1 -W1 "$reboot" > /dev/null 2>&1 || break; sleep 1; done
        for (( i = 0; i < 300; i++ )); do rsh "$reboot" true > /dev/null 2>&1 && { up=1; break; }; sleep 2; done
        if [ "$up" = 1 ]; then local m w; for m in $MOUNTS; do
                for (( w = 0; w < 60; w += 2 )); do rsh "$reboot" "findmnt -n $m" > /dev/null 2>&1 && break; sleep 2; done
                if rsh "$reboot" "findmnt -n $m" > /dev/null 2>&1; then say "  $reboot: $m is back (after about $(( w ))s of waiting)"; else ok=0; say "  $reboot: $m did NOT return within 2 minutes"; fi; done
        else ok=0; say "  $reboot did not come back in 10 minutes"; fi
    fi
    rm -rf "$d"
    if [ "$ok" = 1 ]; then verdict FR4 PASS "owner $UID_WANT everywhere, /apps read-only on workers, checksums match${reboot:+, $reboot remounted}"
    else verdict FR4 FAIL "see $EV/fr4_*"; fi
    [ -n "$reboot" ] || say "  (the reboot check was not run: ./reqcheck.sh fr4 --reboot NODE)"
}
 
# ---------------------------------------------------------------- NFR4: isolation and exposure
nfr4() {
    local ok=1 n out port listen unexpected="" f
    need_nodes; say "NFR4: exposure checks"
    for n in $(ALL); do
        { echo "== $n rfkill"; rsh "$n" "rfkill list 2>&1"; echo "== $n links"; rsh "$n" "ip -br link 2>&1"; echo "== $n listening"; rsh "$n" "ss -tlnp 2>&1"; } >> "$EV/nfr4_$n.txt"
        out="$(rsh "$n" "rfkill list 2>/dev/null | awk '/Soft blocked: no|Hard blocked: yes/'" 2> /dev/null)"
        [ -n "$out" ] && { say "  $n: a radio is not blocked: $(echo $out | head -c 80)"; ok=0; }
        listen="$(rsh "$n" "ss -tlnH 2>/dev/null | awk '{n = split(\$4, a, \":\"); print a[n]}' | sort -un | tr '\n' ' '" 2> /dev/null)"
        local want="$EXPECT_PORTS $([ "$n" = "$HOST" ] && echo "$EXPECT_PORTS_HEAD" || echo "$EXPECT_PORTS_WORKER")" eph=0
        unexpected=""; for port in $listen; do
            if [ "$port" -ge "$EPH_MIN" ]; then eph=$(( eph + 1 )); continue; fi
            case " $want " in *" $port "*) ;; *) unexpected="$unexpected $port" ;; esac
        done
        echo "$n: $eph listeners in the ephemeral range (>= $EPH_MIN), not flagged" >> "$EV/nfr4_$n.txt"
        [ -n "$unexpected" ] && { say "  $n: unexpected listeners on:$unexpected (add to EXPECT_PORTS / _HEAD / _WORKER if they are intended)"; ok=0; }
    done
    for n in $WORKERS; do
        out="$(rsh "$n" "ip route get 8.8.8.8 2>&1 | head -n 1")"; echo "$n: $out" >> "$EV/nfr4_route.txt"
        echo "$out" | grep -q "via 192.168.10.1" || { say "  $n: default route to the internet is not via the head ($out)"; ok=0; }
    done
    say "  checking the repo for password hashes in $REPO"
    if [ -d "$REPO" ] && [ ! -r "$REPO" -o ! -x "$REPO" ]; then say "  repo $REPO exists but is not readable by $(id -un): fix permissions (chmod o+x on its parent directories, chmod -R o+rX on the repo)"; ok=0
    elif [ -d "$REPO" ]; then
        grep -rIlE '\$(1|5|6|y|2[aby])\$[A-Za-z0-9./]{2,}\$' "$REPO" --exclude-dir=.git > "$EV/nfr4_hashes.txt" 2>/dev/null
        [ -s "$EV/nfr4_hashes.txt" ] && { say "  possible password hashes in: $(head -n 3 "$EV/nfr4_hashes.txt" | tr '\n' ' ')"; ok=0; }
    else say "  repo not found at $REPO as $(id -un) (a private home directory also looks like this: check with namei -l $REPO, or set SYNC_REPO)"; ok=0; fi
    [ "$ok" = 1 ] && verdict NFR4 MANUAL "automatic parts passed; still do the home-LAN part by hand (no route or ping to 192.168.10.0/24 from another LAN host)" \
                  || verdict NFR4 FAIL "see $EV/nfr4_*  (and do the home-LAN check by hand)"
}
 
# ---------------------------------------------------------------- NFR5: laptops
nfr5() {
    local n out bat peak crit t; need_nodes; say "NFR5: batteries and thermal limits"
    for n in $(ALL); do
        bat="$(rsh "$n" 'ls -d /sys/class/power_supply/BAT* 2>/dev/null | head -n 1' 2> /dev/null)"
        if [ -z "$bat" ]; then out="no battery present"
        else out="$(rsh "$n" "echo status=\$(cat $bat/status 2>/dev/null) capacity=\$(cat $bat/capacity 2>/dev/null) charge_limit=\$(cat $bat/charge_control_end_threshold 2>/dev/null || echo none)")"; fi
        crit="$(rsh "$n" 'for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type)" = x86_pkg_temp ] && for t in $z/trip_point_*_type; do [ "$(cat $t)" = critical ] && echo $(( $(cat ${t%type}temp) / 1000 )); done; done | head -n 1' 2> /dev/null)"
        echo "$n: $out critical_trip_c=${crit:-unknown}" | tee -a "$EV/nfr5.txt"
    done
    for n in $(ALL); do
        out="$(rsh "$n" "dmesg 2>/dev/null | grep -ciE 'thermal.*(shut|critical)|temperature above threshold'" 2> /dev/null)"
        echo "$n: thermal kernel messages since boot: ${out:-unknown}" | tee -a "$EV/nfr5.txt"
    done
    verdict NFR5 MANUAL "battery state and CPU critical trips listed in $EV/nfr5.txt; compare the A8 peak temperature per laptop against the published maximum and confirm no shutdown"
}
 
# ---------------------------------------------------------------- guided and timed checks
fr2() {
    local f="$DATA/requirement_checks/fr2_current.txt" cmd="${1:-}"; shift || true
    case "$cmd" in
        start) [ -n "${1:-}" ] || die "usage: fr2 start NODE"; mkdir -p "$(dirname "$f")"; echo "$(date +%s)|start|$1" > "$f"; say "stopwatch started for $1" ;;
        step)  [ -f "$f" ] || die "run: fr2 start NODE"; local man=0; [ "${2:-}" = --manual ] && man=1; echo "$(date +%s)|step|${1:-}|manual=$man" >> "$f"; say "logged: ${1:-}" ;;
        stop)  [ -f "$f" ] || die "nothing running"; local t0 node t1 steps manual; t0="$(head -n 1 "$f" | cut -d'|' -f1)"; node="$(head -n 1 "$f" | cut -d'|' -f3)"; t1="$(date +%s)"
               steps="$(grep -c '|step|' "$f")"; manual="$(grep -c 'manual=1' "$f")"; echo "$t1|stop|" >> "$f"
               cp "$f" "$EV/fr2_${node}.txt"; mv "$f" "$DATA/requirement_checks/fr2_${node}_$RUNID.txt"
               verdict FR2 MANUAL "$node: $(( (t1 - t0) / 60 )) min from first boot to passing hello, $steps logged steps, $manual manual interventions (compare with the target decided in advance)"
               printf '%s,%s,F,FR2,minutes,%s,min,"node=%s manual_steps=%s"\n' "$(date -Iseconds)" "$HOST" "$(( (t1 - t0) / 60 ))" "$node" "$manual" >> "$CSV" ;;
        *) die "usage: fr2 start NODE | step \"text\" [--manual] | stop" ;;
    esac
}
nfr1() {
    case "${1:-}" in
        before) [ -d "$REPO/.git" ] || die "no git repo at $REPO (set SYNC_REPO)"; git -C "$REPO" add -A > /dev/null; git -C "$REPO" stash create > "$DATA/requirement_checks/nfr1_base.txt" 2>&1
                [ -s "$DATA/requirement_checks/nfr1_base.txt" ] || git -C "$REPO" rev-parse HEAD > "$DATA/requirement_checks/nfr1_base.txt"; say "snapshot taken. Add the node, run ./sync.sh, then: reqcheck.sh nfr1 after" ;;
        after)  local base; base="$(cat "$DATA/requirement_checks/nfr1_base.txt" 2>/dev/null)"; [ -n "$base" ] || die "run nfr1 before first"
                git -C "$REPO" add -A > /dev/null; git -C "$REPO" diff --stat "$base" > "$EV/nfr1_diffstat.txt"; cat "$EV/nfr1_diffstat.txt"
                git -C "$REPO" diff --name-only "$base" > "$EV/nfr1_files.txt"
                local extra; extra="$(grep -vE '(hostfile|hosts|slurm\.conf|^results/|^logs?/|_results|cluster_logs|snapshots|bench_logs)' "$EV/nfr1_files.txt" | tr '\n' ' ')"
                [ -z "$extra" ] && verdict NFR1 MANUAL "only hostfile/hosts/Slurm config/results changed; now run HPL with the added node and keep its output" \
                                || verdict NFR1 MANUAL "also changed: $extra  (the pass condition allows only hostfile, hosts and Slurm config)" ;;
        *) die "usage: nfr1 before|after" ;;
    esac
}
ask() { read -r -p "$1" _ < /dev/tty; }
nfr2() {
    local t="${1:-}" node="${2:-}" t0 t1 st rc
    [ -t 0 ] || die "NFR2 needs you at the terminal"; [ -n "$node" ] || die "usage: nfr2 a|b|c|d NODE"
    local others; others="$(echo $WORKERS | tr ' ' '\n' | grep -vx "$node" | head -n 3 | tr '\n' ' ')"
    local hosts; hosts="$(echo $others | sed 's/ *$//; s/ /:1,/g'):1"
    case "$t" in
        a) say "NFR2a: power off $node while idle, then start a job on the rest"
           ask "  failure here = $node is down; degradation = jobs still run on the others. Press Enter to power $node off over ssh: "
           rsh "$node" 'sudo -n systemctl poweroff' > /dev/null 2>&1 || ask "  could not ssh: power it off yourself, then press Enter: "
           t0="$(date +%s)"; until ! ping -c1 -W1 "$node" > /dev/null 2>&1; do sleep 1; done
           while [ "$(sinfo -h -N -n "$node" -o %t 2>/dev/null | head -n 1)" != "down*" ] && [ $(( $(date +%s) - t0 )) -lt 300 ]; do sleep 2; done
           say "  Slurm shows $node as '$(sinfo -h -N -n "$node" -o %t | head -n 1)' after $(( $(date +%s) - t0 ))s"; sinfo -N > "$EV/nfr2a_sinfo.txt"; scontrol show node "$node" > "$EV/nfr2a_scontrol.txt" 2>&1
           mpirun $MPI --host "$hosts" -np "$(echo $others | wc -w)" hostname > "$EV/nfr2a_job.txt" 2>&1; rc=$?
           verdict NFR2a "$([ $rc = 0 ] && echo MANUAL || echo FAIL)" "job on survivors rc=$rc; Slurm down-detect $(( $(date +%s) - t0 ))s (evidence in $EV/nfr2a_*)" ;;
        b) say "NFR2b: kill $node during an HPL run (expected: mpirun aborts the job, so that is recorded)"
           cat > "$EV/nfr2b_HPL.dat" <<EOF
HPLinpack benchmark input file
x
HPL.out
6
1
24000
1
192
0
1
1
$(( $(echo $others | wc -w) + 1 ))
16.0
1
2
1
4
1
2
1
2
1
1
1
1
2
64
0
0
1
8
EOF
           mkdir -p "$EV/nfr2b"; cp "$EV/nfr2b_HPL.dat" "$EV/nfr2b/HPL.dat"
           ( cd "$EV/nfr2b" && mpirun $MPI --host "$node:1,$hosts" -np "$(( $(echo $others | wc -w) + 1 ))" --wdir "$EV/nfr2b" "$HPL" > "$EV/nfr2b_hpl.txt" 2>&1; echo $? > "$EV/nfr2b_rc.txt" ) &
           sleep 20; ask "  HPL is running. Pull the power on $node now, then press Enter: "; t0="$(date +%s)"
           local i; for (( i = 0; i < 120; i++ )); do [ -s "$EV/nfr2b_rc.txt" ] && break; sleep 1; done
           say "  mpirun ended with code $(cat "$EV/nfr2b_rc.txt" 2>/dev/null || echo still-running) after $(( $(date +%s) - t0 ))s"
           pkill -u "$(id -un)" -f '[x]hpl' 2> /dev/null
           mpirun $MPI --host "$hosts" -np "$(echo $others | wc -w)" hostname > "$EV/nfr2b_survivors.txt" 2>&1; rc=$?
           verdict NFR2b "$([ $rc = 0 ] && echo MANUAL || echo FAIL)" "mpirun aborted as expected (rc $(cat "$EV/nfr2b_rc.txt" 2>/dev/null)); new job on survivors rc=$rc" ;;
        c) say "NFR2c: unplug $node's network cable"
           ask "  Unplug the cable, press Enter: "; t0="$(date +%s)"
           while [ "$(sinfo -h -N -n "$node" -o %t 2>/dev/null | head -n 1)" != "down*" ] && [ $(( $(date +%s) - t0 )) -lt 300 ]; do sleep 2; done
           say "  state '$(sinfo -h -N -n "$node" -o %t | head -n 1)' after $(( $(date +%s) - t0 ))s"; scontrol show node "$node" > "$EV/nfr2c_scontrol.txt" 2>&1
           mpirun $MPI --host "$hosts" -np "$(echo $others | wc -w)" hostname > "$EV/nfr2c_job.txt" 2>&1; rc=$?
           verdict NFR2c "$([ $rc = 0 ] && echo MANUAL || echo FAIL)" "survivors job rc=$rc; detection $(( $(date +%s) - t0 ))s" ;;
        d) say "NFR2d: bring $node back and see whether it rejoins unaided"
           ask "  Restore power or cable, press Enter (do NOT touch anything else): "; t0="$(date +%s)"
           while [ $(( $(date +%s) - t0 )) -lt 900 ]; do st="$(sinfo -h -N -n "$node" -o %t 2>/dev/null | head -n 1)"; case "$st" in idle|mix|alloc) break ;; esac; sleep 5; done
           [ -n "${st:-}" ] && case "$st" in idle|mix|alloc) verdict NFR2d PASS "$node rejoined Slurm unaided after $(( $(date +%s) - t0 ))s" ;; *) verdict NFR2d FAIL "state '$st' after 15 min: record the manual steps (usually: scontrol update nodename=$node state=resume)" ;; esac ;;
        *) die "usage: nfr2 a|b|c|d NODE" ;;
    esac
}
nfr3() {
    [ "${1:-}" = scan ] || die "usage: nfr3 scan [REPO]"; local r="${2:-$REPO}" out="$EV/nfr3_scan.txt"
    [ -d "$r" ] || die "no repo at $r"; say "NFR3: looking for hand-edited values in $r"
    { echo "== hard-coded UID $UID_WANT"; grep -rnI --exclude-dir=.git -E "\b$UID_WANT\b" "$r" | grep -viE 'results|logs|snapshot' | head -n 40
      echo "== network interface names"; grep -rnI --exclude-dir=.git -E '\b(enp[0-9a-z]+|eno[0-9]+|enx[0-9a-f]{6,}|eth[0-9]|wlp[0-9a-z]+)\b' "$r" | grep -viE 'results|logs|snapshot' | head -n 40
      echo "== hostnames"; grep -rnI --exclude-dir=.git -E '\b(gameserver|node0[0-9])\b' "$r" | grep -viE 'results|logs|snapshot' | head -n 40
      echo "== fixed IP addresses"; grep -rnI --exclude-dir=.git -E '192\.168\.10\.[0-9]+' "$r" | grep -viE 'results|logs|snapshot' | head -n 40; } > "$out"
    say "  $out has $(wc -l < "$out") lines: each hit is either a documented setting (fine) or a hand-edited value to move into one config file"
    verdict NFR3 MANUAL "scan in $out; also follow the guide on a wiped worker (fr2 timer) and repeat a headline benchmark after a reboot and on another day"
}
 
# ---------------------------------------------------------------- summary and dispatch
summary() {
    [ -s "$CSV" ] || die "no results yet"
    awk -F, '$3=="F" && $5=="verdict" {v[$4]=$6; d[$4]=$1; t=$8; for (i = 9; i <= NF; i++) t = t "," $i; gsub(/"/, "", t); n[$4]=t} END{for (k in v) printf "%-8s %-7s %s  %s\n", k, v[k], substr(d[k],1,16), n[k]}' "$CSV" | sort
}
cmd="${1:-}"; [ $# -gt 0 ] && shift
mkdir -p "$EV"
case "$cmd" in
    safe) fr1; fr3; fr4; nfr4; nfr5; echo; summary ;;
    fr1) fr1 ;; fr3) fr3 ;; fr4) fr4 "$@" ;; nfr4) nfr4 ;; nfr5) nfr5 ;;
    fr2) fr2 "$@" ;; nfr1) nfr1 "$@" ;; nfr2) nfr2 "$@" ;; nfr3) nfr3 "$@" ;;
    mark) [ $# -ge 2 ] || die "usage: mark ID PASS|FAIL|MANUAL \"note\"   (e.g. mark NFR4 PASS \"no ping or route from the home LAN\")"
          case "$2" in PASS|FAIL|MANUAL) ;; *) die "verdict must be PASS, FAIL or MANUAL" ;; esac
          verdict "$1" "$2" "${3:-recorded by hand}" ;;
    summary) summary ;;
    "" | -h | --help) sed -n '2,20p' "$SELF" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command '$cmd'" ;;
esac
