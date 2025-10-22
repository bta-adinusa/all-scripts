#!/usr/bin/env bash
# create_low_burden_resource_aware.sh
# Buat low-burden pods dengan memperhitungkan CPU & Memory allocatable dan existing requests per node.
set -euo pipefail

TARGET_PER_NODE=3       # target pods per node
MIN_CPU_M=100           # minimum request cpu (millicores)
MIN_MEM_MI=128          # minimum request memory (Mi)

# Convert cpu string ("100m" or "1") to millicores integer
cpu_to_m() {
  local s="$1"
  if [[ -z "$s" ]]; then echo 0; return; fi
  if [[ "$s" == *m ]]; then
    echo "${s%m}"
  else
    echo $(( s * 1000 ))
  fi
}

# Convert memory string (Ki/Mi/Gi) to Mi integer
mem_to_mi() {
  local s="$1"
  if [[ -z "$s" ]]; then echo 0; return; fi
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

# Sum cpu requests (m) of pods scheduled on node
sum_used_cpu_on_node() {
  local node="$1"
  local vals
  vals=$(kubectl get pods --field-selector spec.nodeName="$node" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{end}' 2>/dev/null || true)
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

# Sum memory requests (Mi) of pods scheduled on node
sum_used_mem_on_node() {
  local node="$1"
  local vals
  vals=$(kubectl get pods --field-selector spec.nodeName="$node" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{end}' 2>/dev/null || true)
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

# Dapatkan daftar semua node
NODES=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
IDX=1

for node in $NODES; do
  # lewati control-plane
  TAINTS=$(kubectl get node "$node" -o jsonpath='{.spec.taints}' 2>/dev/null || echo "")
  if echo "$TAINTS" | grep -q "node-role.kubernetes.io/control-plane"; then
    echo "Skipping control-plane node: $node"
    continue
  fi

  # ambil kapasitas allocatable
  CPU_ALLOC=$(kubectl get node "$node" -o jsonpath='{.status.allocatable.cpu}')
  MEM_ALLOC=$(kubectl get node "$node" -o jsonpath='{.status.allocatable.memory}')
  CPU_M=$(cpu_to_m "$CPU_ALLOC")
  MEM_MI=$(mem_to_mi "$MEM_ALLOC")

  # hitung resource yang sudah terpakai
  USED_CPU_M=$(sum_used_cpu_on_node "$node")
  USED_MEM_MI=$(sum_used_mem_on_node "$node")

  AVAILABLE_CPU_M=$(( CPU_M - USED_CPU_M ))
  AVAILABLE_MEM_MI=$(( MEM_MI - USED_MEM_MI ))
  (( AVAILABLE_CPU_M < 0 )) && AVAILABLE_CPU_M=0
  (( AVAILABLE_MEM_MI < 0 )) && AVAILABLE_MEM_MI=0

  if (( AVAILABLE_CPU_M == 0 )) || (( AVAILABLE_MEM_MI == 0 )); then
    echo "Node: $node allocatable ${CPU_M}m/${MEM_MI}Mi, used ${USED_CPU_M}m/${USED_MEM_MI}Mi -> no available resource (skip)"
    continue
  fi

  REQ_CPU_M=$(( AVAILABLE_CPU_M / TARGET_PER_NODE ))
  REQ_MEM_MI=$(( AVAILABLE_MEM_MI / TARGET_PER_NODE ))

  # pembulatan dan minimum
  REQ_CPU_M=$(( (REQ_CPU_M / 50) * 50 ))
  (( REQ_CPU_M < MIN_CPU_M )) && REQ_CPU_M=$MIN_CPU_M

  REQ_MEM_MI=$(( (REQ_MEM_MI / 16) * 16 ))
  (( REQ_MEM_MI < MIN_MEM_MI )) && REQ_MEM_MI=$MIN_MEM_MI

  echo "Node: $node allocatable ${CPU_M}m/${MEM_MI}Mi, used ${USED_CPU_M}m/${USED_MEM_MI}Mi -> per-pod ${REQ_CPU_M}m/${REQ_MEM_MI}Mi (target ${TARGET_PER_NODE})"

  # buat pods
  for i in $(seq 1 $TARGET_PER_NODE); do
    POD_NAME="low-burden-${IDX}"
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${POD_NAME}
  labels:
    app: low-burden
spec:
  restartPolicy: Never
  priorityClassName: low-priority
  containers:
  - name: busy-cpu
    image: busybox
    command: ["sh", "-c", "while true; do :; done"]
    resources:
      requests:
        cpu: "${REQ_CPU_M}m"
        memory: "${REQ_MEM_MI}Mi"
      limits:
        cpu: "${REQ_CPU_M}m"
        memory: "${REQ_MEM_MI}Mi"
EOF
    echo "Applied pod ${POD_NAME} (node=${node}, req=${REQ_CPU_M}m/${REQ_MEM_MI}Mi)"
    IDX=$((IDX + 1))
  done
done

echo "Done. Created pods up to index $((IDX-1))."
