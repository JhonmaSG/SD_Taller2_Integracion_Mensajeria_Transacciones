#!/usr/bin/env bash
# Demostración semi-automatizada de caída controlada de sd-nodo en VM3.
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
SCENARIO="caida-nodo"
ACTION="${1:-}"
LOG_DIR="$ROOT_DIR/evidencias/demo/$SCENARIO"

usage() {
  cat >&2 <<'EOF'
Uso:
  bash scripts/demo/caida_nodo.sh 1_antes
  bash scripts/demo/caida_nodo.sh 2_tumbar
  bash scripts/demo/caida_nodo.sh 3_estado
  bash scripts/demo/caida_nodo.sh 4_recuperar
  bash scripts/demo/caida_nodo.sh 5_despues
EOF
}

case "$ACTION" in 1_antes|2_tumbar|3_estado|4_recuperar|5_despues) ;; *) usage; exit 64 ;; esac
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
  remote "$1" \
    'sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "print(JSON.stringify(db.nodes.find().sort({_id:1}).toArray().map(n => ({id:n._id,node_role:n.node_role,status:n.status}))))"'
}

query_metadata() {
  remote "$1" \
    'sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "print(JSON.stringify(db.nodes.findOne({_id:\"cluster_metadata\"})))"'
}

assert_node() {
  local host="$1" id="$2" role="$3" status="$4" nodes
  nodes="$(query_nodes "$host")" || {
    echo "ERROR: no se pudo consultar nodes en $host" >&2
    return 1
  }
  grep -q "\"id\":\"$id\",\"node_role\":\"$role\",\"status\":\"$status\"" <<< "$nodes" || {
    echo "ERROR: $id no tiene estado esperado role=$role status=$status" >&2
    echo "$nodes" >&2
    return 1
  }
}

assert_coordinator_metadata() {
  local host="$1" expected="$2" metadata
  metadata="$(query_metadata "$host")" || { echo "ERROR: no se pudo consultar cluster_metadata en $host" >&2; return 1; }
  grep -q "\"active_coordinator\":\"$expected\"" <<< "$metadata" || {
    echo "ERROR: active_coordinator no es $expected" >&2
    echo "$metadata" >&2
    return 1
  }
}

assert_replica_set() {
  local host="$1" result
  result="$(remote "$host" 'sudo -n docker exec sd-mongod mongosh --quiet --eval "const s=rs.status(); print(JSON.stringify({set:s.set,ok:s.ok,count:s.members.length,healthy:s.members.every(m=>m.health===1),primary:s.members.filter(m=>m.stateStr===\"PRIMARY\").length}))"')" || {
    echo "ERROR: no se pudo consultar el Replica Set en $host" >&2
    return 1
  }
  grep -q '"set":"rs-grupo"' <<< "$result" &&
  grep -q '"ok":1' <<< "$result" &&
  grep -q '"count":3' <<< "$result" &&
  grep -q '"healthy":true' <<< "$result" &&
  grep -q '"primary":1' <<< "$result" || {
    echo "ERROR: Replica Set no cumple 3 miembros saludables y un PRIMARY:" >&2
    echo "$result" >&2
    return 1
  }
}

assert_queues_exactly_one() {
  local host="$1" queues queue
  mkdir -p "$LOG_DIR/despues"
  queues="$(remote "$host" 'sudo -n docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers')" || return 1
  printf '%s\n' "$queues" | tee "$LOG_DIR/despues/rabbitmq-consumidores.txt"
  for queue in metrics allocations failover; do
    if ! awk -v q="$queue" '$1 == q && $4 == 1 {found++} END {exit(found == 1 ? 0 : 1)}' <<< "$queues"; then
      echo "ERROR: $queue no tiene exactamente un consumidor." >&2
      return 1
    fi
  done
}

assert_initial_state() {
  assert_node "$VM3" node_1 AGENT ONLINE
  assert_node "$VM3" node_2 AGENT ONLINE
  assert_node "$VM3" node_3 COORDINATOR ONLINE
  assert_coordinator_metadata "$VM3" node_3
  assert_replica_set "$VM3"
}

assert_final_state() {
  assert_node "$VM3" node_1 AGENT ONLINE
  assert_node "$VM3" node_2 AGENT ONLINE
  assert_node "$VM3" node_3 COORDINATOR ONLINE
  assert_coordinator_metadata "$VM3" node_3
  assert_replica_set "$VM3"
  assert_queues_exactly_one "$VM3"
}

case "$ACTION" in
  1_antes)
    check_sudo
    mkdir -p "$LOG_DIR/antes"
    echo "[DEMO] Capturando y validando estado inicial."
    run_state antes
    assert_initial_state
    echo "[DEMO] Estado inicial válido: node_3 coordinador, tres nodos ONLINE y Replica Set saludable."
    ;;

  2_tumbar)
    check_sudo
    mkdir -p "$LOG_DIR/durante"

    echo "[DEMO] Deteniendo únicamente sd-nodo en VM3..."
    remote "$VM3" 'sudo -n docker stop sd-nodo'

    echo "[DEMO] Estado inmediato de VM3:"
    remote "$VM3" \
      'cd /home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones && sudo -n docker compose --profile nodo3 ps -a' \
      | tee "$LOG_DIR/durante/caida-vm3.txt"

    echo "[DEMO] Verificando que sd-nodo quedó detenido..."
    remote "$VM3" \
      'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = false'

    echo "[DEMO] Verificando que MongoDB y RabbitMQ siguen activos..."
    remote "$VM3" \
      'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && \
       test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-rabbitmq)" = true'

    echo "[DEMO] Estado de los contenedores en VM3:"
    remote "$VM3" \
      'sudo -n docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"'

    echo "[DEMO] Coordinador detenido. Ejecuta ahora:"
    echo "        bash scripts/demo/caida_nodo.sh 3_estado"
    ;;

  3_estado)
    check_sudo
    echo "[DEMO] Esperando detección de heartbeat y elección Bully..."
    sleep 3
    run_state durante
    {
      echo "===== VM1: eventos relevantes ====="
      remote "$VM1" "sudo -n docker logs --since=10m sd-nodo 2>&1 | grep -Ei 'heartbeat failed|starting re-election|election state=.*coordinator|coordinator: consuming metrics|error|timeout' || true"
      echo "===== VM2: eventos relevantes ====="
      remote "$VM2" "sudo -n docker logs --since=10m sd-nodo 2>&1 | grep -Ei 'heartbeat failed|starting re-election|election state=.*coordinator|coordinator: consuming metrics|error|timeout' || true"
    } | tee "$LOG_DIR/durante/eleccion.log"
    valid=0
    for attempt in {1..15}; do
      if assert_node "$VM2" node_2 COORDINATOR ONLINE && assert_coordinator_metadata "$VM2" node_2; then
        valid=1
        break
      fi
      echo "[DEMO] VM2 aún no converge; reintento $attempt/15..."
      sleep 1
    done
    (( valid == 1 )) || { echo "ERROR: VM2 no se confirmó como coordinador." >&2; exit 1; }
    echo "[DEMO] Pausa de demostración: explique timeout, Bully y consumo en VM2."
    ;;

  4_recuperar)
    check_sudo
    mkdir -p "$LOG_DIR/durante"
    echo "[DEMO] Recuperando únicamente sd-nodo en VM3..."
    remote "$VM3" 'sudo -n docker start sd-nodo'
    echo "[DEMO] Esperando 2 segundos para que el contenedor acepte conexiones..."
    sleep 2
    remote "$VM3" 'sudo -n docker ps --filter name=sd-nodo --format "table {{.Names}}\t{{.Status}}"; sudo -n docker logs --since=2m sd-nodo' | tee "$LOG_DIR/durante/recuperacion-vm3.log"
    ;;

  5_despues)
    check_sudo
    echo "[DEMO] Capturando y validando estado final..."
    run_state despues
    remote "$VM1" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    remote "$VM2" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    remote "$VM3" 'test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-mongod)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-rabbitmq)" = true && test "$(sudo -n docker inspect -f "{{.State.Running}}" sd-nodo)" = true'
    valid=0
    for attempt in {1..15}; do
      if assert_final_state; then
        valid=1
        break
      fi
      echo "[DEMO] Estado final aún no converge; reintento $attempt/15..."
      sleep 1
    done
    (( valid == 1 )) || { echo "ERROR: el cluster no alcanzó el estado final esperado." >&2; exit 1; }
    echo "[DEMO] Validación final completada: node_3 coordinador, nodos ONLINE, Replica Set saludable y un consumidor por cola."
    ;;
esac
