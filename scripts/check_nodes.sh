#!/bin/bash
# quick script to check that all the nodes are awake and listening

NODE="${HOME}/hostfile"

echo "---- Checking all worker nodes are running and reachable ----"

while read -r node; do
    [[ -z "$node" || "$node" =~ ^[[:space:]]*# ]] && continue
    [ "$node" = "gameserver" ] && continue

    if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$node" exit 2>/dev/null; then
        echo "SUCCESS: $node"
    else
        echo "FAILED:  $node"
    fi
done < <(awk '!/^[[:space:]]*#/ && NF {print $1}' "$NODE")

echo "-------- Check Complete --------"

