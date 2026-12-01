#!/usr/bin/env bash
# Demostración semi-automatizada de partición y reconexión de VM1.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
STATE_SCRIPT="$SCRIPT_DIR/estado_cluster.sh"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_vm}"
# Se evita la multiplexación SSH porque puede dejar sockets inválidos en Git Bash/Windows.
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
VM1="node1@100.110.214.118"
VM2="node2@100.124.47.95"
VM3="node3@100.88.34.28"
REPO1="/home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones"
SCENARIO="particion-red"
ACTION="${1:-}"
LOG_DIR="$ROOT_DIR/evidencias/demo/$SCENARIO"

usage() {
  cat >&2 <<'EOF'
Uso:
  bash scripts/demo/particion_red.sh 1_antes
  bash scripts/demo/particion_red.sh 2_aislar
  bash scripts/demo/particion_red.sh 3_estado
  bash scripts/demo/particion_red.sh 4_reconectar
  bash scripts/demo/particion_red.sh 5_despues
EOF
}

case "$ACTION" in 1_antes|2_aislar|3_estado|4_reconectar|5_despues) ;; *) usage; exit 64 ;; esac
[[ -f "$SSH_KEY" ]] || { echo "No existe la llave SSH: $SSH_KEY" >&2; exit 2; }

check_lf() {
  local file="$1"
  if LC_ALL=C grep -q $'\r' "$file"; then
    echo "ERROR: $file tiene finales CRLF. Conviértalo a LF antes de ejecutarlo." >&2
    exit 2
  fi
}
check_lf "${BASH_SOURCE[0]}"
check_lf "$STATE_SCRIPT"

remote() { ssh "${SSH_OPTS[@]}" "$1" "${@:2}"; }
run_state() { DEMO_SCENARIO="$SCENARIO" bash "$STATE_SCRIPT" "$1" "$SCENARIO"; }

check_sudo() {
  local pids=() host failures=0
  for host in "$VM1" "$VM2" "$VM3"; do
    (remote "$host" 'sudo -n true' >/dev/null) &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || failures=$((failures + 1))
  done
  if (( failures > 0 )); then
    echo "ERROR: SSH o sudo sin contraseña no disponible en una o más VMs." >&2
    exit 3
  fi
}

query_nodes() {
  remote "$1" 'sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "print(JSON.stringify(db.nodes.find().sort({_id:1}).toArray().map(n => ({id:n._id,node_role:n.node_role,status:n.status}))))"'
}

query_metadata() {
  remote "$1" \
    'sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "print(JSON.stringify(db.nodes.findOne({_id:\"cluster_metadata\"})))"'
}

assert_node() {
  local host="$1" id="$2" role="$3" status="$4" nodes
  nodes="$(query_nodes "$host")" || { echo "ERROR: no se pudo consultar nodes en $host" >&2; return 1; }
  grep -q "\"id\":\"$id\",\"node_role\":\"$role\",\"status\":\"$status\"" <<< "$nodes" || {
    echo "ERROR: $id no tiene estado esperado role=$role status=$status" >&2
    echo "$nodes" >&2
    return 1
  }
}

assert_coordinator() {
  local host="$1" expected="$2" metadata
  metadata="$(query_metadata "$host")" || return 1
  grep -q "\"active_coordinator\":\"$expected\"" <<< "$metadata" || {
    echo "ERROR: active_coordinator no es $expected" >&2
    echo "$metadata" >&2
    return 1
  }
}

assert_replica_set() {
  local host="$1" mode="${2:-strict}" result
  result="$(remote "$host" 'sudo -n docker exec sd-mongod mongosh --quiet --eval "const s=rs.status(); print(JSON.stringify({set:s.set,ok:s.ok,count:s.members.length,healthy:s.members.every(m=>m.health===1),primary:s.members.filter(m=>m.stateStr===\"PRIMARY\").length}))"')" || return 1
  if ! grep -q '"set":"rs-grupo"' <<< "$result" ||
     ! grep -q '"ok":1' <<< "$result" ||
     ! grep -q '"count":3' <<< "$result" ||
     ! grep -q '"primary":1' <<< "$result"; then
    echo "ERROR: Replica Set inválido o sin un PRIMARY estable:" >&2
    echo "$result" >&2
    return 1
  fi
  if [[ "$mode" == "strict" ]] && ! grep -q '"healthy":true' <<< "$result"; then
    echo "ERROR: el Replica Set no tiene sus tres miembros saludables:" >&2
    echo "$result" >&2
    return 1
  fi
}

assert_cluster_state() {
  local host="$1" mode="${2:-strict}" result
  result="$(remote "$host" 'sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "const nodes=db.nodes.find().sort({_id:1}).toArray().filter(n=>n._id!==\"cluster_metadata\").map(n=>({id:n._id,node_role:n.node_role,status:n.status})); const metadata=db.nodes.findOne({_id:\"cluster_metadata\"}); const s=rs.status(); print(JSON.stringify({nodes:nodes,active_coordinator:metadata.active_coordinator,rs:{set:s.set,ok:s.ok,count:s.members.length,healthy:s.members.every(m=>m.health===1),primary:s.members.filter(m=>m.stateStr===\"PRIMARY\").length}}))"')" || {
    echo "ERROR: no se pudo consultar el estado consolidado en $host" >&2
    return 1
  }

  if [[ "$mode" == "strict" ]]; then
    for expected in \
      '"id":"node_1","node_role":"AGENT","status":"ONLINE"' \
      '"id":"node_2","node_role":"AGENT","status":"ONLINE"' \
      '"id":"node_3","node_role":"COORDINATOR","status":"ONLINE"'; do
      grep -q "$expected" <<< "$result" || {
        echo "ERROR: el inventario no coincide con el estado esperado:" >&2
        echo "$result" >&2
        return 1
      }
    done
  else
    grep -q '"id":"node_1","node_role":"AGENT","status":"OFFLINE"' <<< "$result" || return 1
    grep -q '"id":"node_3","node_role":"COORDINATOR","status":"ONLINE"' <<< "$result" || return 1
  fi

  grep -q '"active_coordinator":"node_3"' <<< "$result" &&
  grep -q '"set":"rs-grupo"' <<< "$result" &&
  grep -q '"ok":1' <<< "$result" &&
  grep -q '"count":3' <<< "$result" &&
  grep -q '"primary":1' <<< "$result" || {
    echo "ERROR: coordinador o Replica Set no cumplen el estado esperado:" >&2
    echo "$result" >&2
    return 1
  }

  if [[ "$mode" == "strict" ]] && ! grep -q '"healthy":true' <<< "$result"; then
    echo "ERROR: el Replica Set no tiene sus tres miembros saludables:" >&2
    echo "$result" >&2
    return 1
  fi
}


case "$ACTION" in
  1_antes)
    mkdir -p "$LOG_DIR/antes"
    echo "[DEMO] Capturando y validando estado inicial de la red..."
    run_state antes
    assert_cluster_state "$VM3" strict
    echo "[DEMO] Estado inicial válido."
    ;;

  2_aislar)
    check_sudo
    mkdir -p "$LOG_DIR/durante"
    echo "[DEMO] Normalizando remotamente los scripts de partición..."
    remote "$VM1" "sudo -n sed -i 's/\\r$//' '$REPO1/scripts/particion/aislar.sh' '$REPO1/scripts/particion/reconectar.sh'"
    remote "$VM1" "sudo -n chmod +x '$REPO1/scripts/particion/aislar.sh' '$REPO1/scripts/particion/reconectar.sh'"
    echo "[DEMO] Aislando únicamente VM1 en gRPC 5000 y MongoDB 27017..."
    remote "$VM1" "sudo -n bash '$REPO1/scripts/particion/aislar.sh' --interface tailscale0 --grpc-port 5000 --mongo-port 27017"
    remote "$VM1" 'sudo -n iptables -L PARTITION -n -v'
    if ! remote "$VM1" 'sudo -n iptables -L PARTITION -n | grep -Eq "DROP.*(5000|27017)|(5000|27017).*DROP"'; then
      echo "ERROR: no se detectaron reglas DROP para 5000/27017 en VM1." >&2
      exit 1
    fi
    echo "[DEMO] VM1 aislada. Ejecuta ahora:"
    echo "        bash scripts/demo/particion_red.sh 3_estado"
    ;;

  3_estado)
    check_sudo
    echo "[DEMO] Esperando detección de heartbeat y estado OFFLINE..."
    sleep 4
    run_state durante
    valid=0
    for attempt in {1..15}; do
      if assert_cluster_state "$VM3" during; then
        valid=1
        break
      fi
      echo "[DEMO] VM1 aún no aparece OFFLINE; reintento $attempt/15..."
      sleep 1
    done
    (( valid == 1 )) || { echo "ERROR: no se confirmó VM1 OFFLINE durante la partición." >&2; exit 1; }
    ;;

  4_reconectar)
    check_sudo
    mkdir -p "$LOG_DIR/durante"
    echo "[DEMO] Eliminando únicamente las reglas de partición de VM1..."
    remote "$VM1" "sudo -n sed -i 's/\\r$//' '$REPO1/scripts/particion/reconectar.sh'"
    remote "$VM1" "sudo -n bash '$REPO1/scripts/particion/reconectar.sh'"
    echo "[DEMO] Reglas de VM1 después de reconectar:"
    remote "$VM1" 'sudo -n iptables -L PARTITION -n -v 2>&1 || true'
    echo "[DEMO] Validando conectividad restaurada desde VM1..."
    remote "$VM1" 'command -v nc >/dev/null && nc -zvw5 100.124.47.95 5000 && nc -zvw5 100.88.34.28 5000 && nc -zvw5 100.124.47.95 27017 && nc -zvw5 100.88.34.28 27017'
    echo "[DEMO] Reconexión aplicada; la fase despues verificará la convergencia."
    sleep 1
    ;;

  5_despues)
    check_sudo
    echo "[DEMO] Esperando 4 segundos para iniciar la convergencia..."
    sleep 4
    run_state despues
    remote "$VM1" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    remote "$VM2" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    remote "$VM3" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-rabbitmq)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    if remote "$VM1" 'sudo -n iptables -L PARTITION -n 2>/dev/null | grep -q DROP'; then
      echo "ERROR: aún quedan reglas DROP en PARTITION de VM1." >&2
      exit 1
    fi
    valid=0
    for attempt in {1..15}; do
      if assert_cluster_state "$VM3" strict; then
        valid=1
        break
      fi
      echo "[DEMO] Recuperación aún no converge; reintento $attempt/15..."
      sleep 1
    done
    (( valid == 1 )) || { echo "ERROR: VM1 no volvió al estado ONLINE esperado." >&2; exit 1; }
    echo "[DEMO] Partición finalizada: VM1 ONLINE, Replica Set saludable y node_3 coordinador."
    ;;
esac
