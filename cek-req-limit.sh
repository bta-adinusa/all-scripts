#!/usr/bin/env bash
# compute_recommended_requests.sh
# Tampilkan rekomendasi requests/limits per pod untuk tiap node
set -euo pipefail

# Config (ubah sesuai kebutuhan)
TARGET_PER_NODE=${TARGET_PER_NODE:-3}   # target pods per node
MIN_CPU_M=${MIN_CPU_M:-100}            # minimum cpu request (millicores)
MIN_MEM_MI=${MIN_MEM_MI:-128}          # minimum memory request (Mi)
CPU_ROUND_STEP=${CPU_ROUND_STEP:-50}   # pembulatan CPU ke kelipatan ini (m)
MEM_ROUND_STEP=${MEM_ROUND_STEP:-16}   # pembulatan Memory ke kelipatan ini (Mi)
LIMITS_FACTOR=${LIMITS_FACTOR:-1.0}    # factor untuk limits (default = equal to requests)

# helper: convert cpu string ("100m" or "1") to millicores integer
cpu_to_m() {
  local s="$1"
  [[ -z "$s" ]] && { echo 0; return; }
  if [[ "$s" == *m ]]; then
    echo "${s%m}"
  else
    echo $(( s * 1000 ))
  fi
}

# helper: convert memory string to Mi integer (supports Ki/Mi/Gi)
mem_to_mi() {
  local s="$1"
  [[ -z "$s" ]] && { echo 0; return; }
  s=$(echo "$s" | awk '{print toupper($0)}')
  if [[ "$s" == *"KI" ]]; then
    echo $(( ${s%KI} / 1024 ))
  elif [[ "$s" == *"MI" ]]; then
    echo "${s%MI}"
  elif [[ "$s" == *"GI" ]]; then
    echo $(( ${s%GI} * 1024 ))
  elif [[ "$s" == *"K" ]]; then
    echo $(( ${s%K} / 1024 ))
  elif [[ "$s" == *"M" ]]; then
    echo "${s%M}"
  elif [[ "$s" == *"G" ]]; then
    echo $(( ${s%G} * 1024 ))
  else
    echo 0
  fi
}

# helper: sum cpu requests (m) on node
sum_used_cpu_on_node() {
  local node="$1"
  local vals
  vals=$(kubectl get pods -A --field-selector spec.nodeName="$node" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{end}' 2>/dev/null || true)
  [[ -z "$vals" ]] && echo 0 && return
  local sum=0
  for tok in $vals; do
    [[ -z "$tok" ]] && continue
    local m
    m=$(cpu_to_m "$tok")
    sum=$(( sum + m ))
  done
  echo "$sum"
}

# helper: sum mem requests (Mi) on node
sum_used_mem_on_node() {
  local node="$1"
  local vals
  vals=$(kubectl get pods -A --field-selector spec.nodeName="$node" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{end}' 2>/dev/null || true)
  [[ -z "$vals" ]] && echo 0 && return
  local sum=0
  for tok in $vals; do
    [[ -z "$tok" ]] && continue
    local mi
    mi=$(mem_to_mi "$tok")
    sum=$(( sum + mi ))
  done
  echo "$sum"
}

# ----- Read nodes into an array safely -----
# This produces one node name per line, then mapfile reads lines into array.
mapfile -t NODE_ARRAY < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')

# Header
printf "%-30s %-12s %-12s %-12s %-12s %-20s\n" "NODE" "ALLOC(CPU)" "ALLOC(Mi)" "USED(CPU)" "USED(Mi)" "RECOMMEND(req/lim)"
printf "%-30s %-12s %-12s %-12s %-12s %-20s\n" "----" "---------" "--------" "--------" "--------" "------------------"

# Iterate nodes
for node in "${NODE_ARRAY[@]}"; do
  # trim possible CR/LF
  node=$(echo "$node" | tr -d '\r')

  # skip control-plane taint
  TAINTS=$(kubectl get node "$node" -o jsonpath='{.spec.taints}' 2>/dev/null || echo "")
  if echo "$TAINTS" | grep -q "node-role.kubernetes.io/control-plane"; then
    continue
  fi

  CPU_ALLOC=$(kubectl get node "$node" -o jsonpath='{.status.allocatable.cpu}')
  MEM_ALLOC=$(kubectl get node "$node" -o jsonpath='{.status.allocatable.memory}')

  CPU_M=$(cpu_to_m "$CPU_ALLOC")
  MEM_MI=$(mem_to_mi "$MEM_ALLOC")

  USED_CPU_M=$(sum_used_cpu_on_node "$node")
  USED_MEM_MI=$(sum_used_mem_on_node "$node")

  AVAILABLE_CPU_M=$(( CPU_M - USED_CPU_M ))
  AVAILABLE_MEM_MI=$(( MEM_MI - USED_MEM_MI ))
  (( AVAILABLE_CPU_M < 0 )) && AVAILABLE_CPU_M=0
  (( AVAILABLE_MEM_MI < 0 )) && AVAILABLE_MEM_MI=0

  if (( AVAILABLE_CPU_M == 0 )) || (( AVAILABLE_MEM_MI == 0 )); then
    rec="NOT ENOUGH RES"
  else
    # compute per-pod recommendation based on limiting resource
    REQ_CPU_M=$(( AVAILABLE_CPU_M / TARGET_PER_NODE ))
    REQ_MEM_MI=$(( AVAILABLE_MEM_MI / TARGET_PER_NODE ))

    # round
    REQ_CPU_M=$(( (REQ_CPU_M / CPU_ROUND_STEP) * CPU_ROUND_STEP ))
    (( REQ_CPU_M < MIN_CPU_M )) && REQ_CPU_M=$MIN_CPU_M

    REQ_MEM_MI=$(( (REQ_MEM_MI / MEM_ROUND_STEP) * MEM_ROUND_STEP ))
    (( REQ_MEM_MI < MIN_MEM_MI )) && REQ_MEM_MI=$MIN_MEM_MI

    # limits (apply factor)
    LIMIT_CPU_M=$(awk "BEGIN {printf \"%d\", ${REQ_CPU_M} * ${LIMITS_FACTOR} }")
    LIMIT_MEM_MI=$(awk "BEGIN {printf \"%d\", ${REQ_MEM_MI} * ${LIMITS_FACTOR} }")

    rec="${REQ_CPU_M}m/${LIMIT_CPU_M}m  ${REQ_MEM_MI}Mi/${LIMIT_MEM_MI}Mi"
  fi

  printf "%-30s %-12s %-12s %-12s %-12s %-20s\n" \
    "$node" "${CPU_M}m" "${MEM_MI}Mi" "${USED_CPU_M}m" "${USED_MEM_MI}Mi" "$rec"
done
