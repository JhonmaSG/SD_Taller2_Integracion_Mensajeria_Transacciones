#!/usr/bin/env bash
# Captura el estado distribuido con una sesión SSH reutilizable por VM.
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_vm}"
# Se evita la multiplexación SSH porque puede dejar sockets inválidos en Git Bash/Windows.
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)

PHASE="${1:-}"
SCENARIO="${2:-${DEMO_SCENARIO:-caida-nodo}}"
KEEP_HISTORY="${KEEP_HISTORY:-0}"
LOG_SINCE="${LOG_SINCE:-3m}"
LOG_TAIL="${LOG_TAIL:-60}"

usage() {
  echo "Uso: bash scripts/demo/estado_cluster.sh {antes|durante|despues} [caida-nodo|particion-red]" >&2
}

case "$PHASE" in antes|durante|despues) ;; *) usage; exit 64 ;; esac
case "$SCENARIO" in caida-nodo|particion-red) ;; *) echo "Escenario inválido: $SCENARIO" >&2; exit 64 ;; esac
[[ -f "$SSH_KEY" ]] || { echo "No existe la llave SSH: $SSH_KEY" >&2; exit 2; }
if LC_ALL=C grep -q $'\r' "${BASH_SOURCE[0]}"; then
  echo "ERROR: este script tiene finales CRLF. Conviértalo a LF antes de ejecutarlo." >&2
  exit 2
fi

OUT_DIR="$ROOT_DIR/evidencias/demo/$SCENARIO/$PHASE"
mkdir -p "$OUT_DIR"
if [[ "$KEEP_HISTORY" == "1" ]]; then
  SUFFIX="-$(date -u +%Y%m%dT%H%M%SZ)"
else
  SUFFIX=""
fi
SUMMARY="$OUT_DIR/resumen${SUFFIX}.txt"

NODES=(
  "node1@100.110.214.118|1|nodo1|/home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones|0"
  "node2@100.124.47.95|2|nodo2|/home/node2/SD_Taller2_Integracion_Mensajeria_Transacciones|0"
  "node3@100.88.34.28|3|nodo3|/home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones|1"
)

log() { printf '[demo][%s] %s\n' "$PHASE" "$*"; }

collect_node() {
  local spec="$1" user_host node_id profile repo has_rabbit file
  IFS='|' read -r user_host node_id profile repo has_rabbit <<< "$spec"
  file="$OUT_DIR/nodo${node_id}${SUFFIX}.log"
  log "Consultando VM${node_id} (${user_host}) -> $file"

  if ! ssh "${SSH_OPTS[@]}" "$user_host" "sudo -n true" >/dev/null 2>&1; then
    echo "ERROR: SSH o sudo sin contraseña no disponible en $user_host" | tee "$file" >&2
    return 1
  fi

  ssh "${SSH_OPTS[@]}" "$user_host" "bash -s -- '$repo' '$profile' '$node_id' '$has_rabbit' '$PHASE' '$LOG_SINCE' '$LOG_TAIL'" >"$file" 2>&1 <<'REMOTE'
set +e
REPO="$1"
PROFILE="$2"
NODE_ID="$3"
HAS_RABBIT="$4"
PHASE="$5"
LOG_SINCE="$6"
LOG_TAIL="$7"

echo "===== DEMO CLUSTER ====="
echo "fase=$PHASE fecha_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "node_id=$NODE_ID hostname=$(hostname)"
echo "===== TAILSCALE ====="
if command -v tailscale >/dev/null 2>&1; then
  tailscale ip -4
  tailscale status
else
  echo "tailscale: no instalado"
fi

echo "===== DOCKER ====="
sudo -n systemctl is-active docker
echo "===== COMPOSE ====="
cd "$REPO" && sudo -n docker compose --profile "$PROFILE" ps -a
echo "===== CONTENEDORES ====="
sudo -n docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
echo "===== PUERTOS ====="
sudo -n ss -lntp 2>/dev/null | grep -E ':(5000|27017|5672|15672)\b' || true

echo "===== VARIABLES EFECTIVAS DE SD-NODO ====="
sudo -n docker inspect sd-nodo --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | grep -E '^(NODE_ID|NODE_HOST|PEERS|RABBITMQ_URL|TIMEOUT_MS|HEARTBEAT_MS)=' || true

echo "===== LOG SD-NODO ====="
sudo -n docker logs --timestamps --since="$LOG_SINCE" --tail="$LOG_TAIL" sd-nodo 2>&1 || true

echo "===== MONGODB REPLICA SET ====="
sudo -n docker exec sd-mongod mongosh --quiet --eval "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health,lastHeartbeatMessage:m.lastHeartbeatMessage}))" 2>&1 || true
echo "===== MONGODB HELLO ====="
sudo -n docker exec sd-mongod mongosh --quiet --eval "db.adminCommand({hello:1})" 2>&1 || true
echo "===== INVENTARIO ====="
sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "db.nodes.find().sort({_id:1}).pretty()" 2>&1 || true
echo "===== COORDINADOR PERSISTIDO ====="
sudo -n docker exec sd-mongod mongosh inventory --quiet --eval "db.cluster_metadata.findOne({_id:'cluster_metadata'})" 2>&1 || true

if [[ "$HAS_RABBIT" == "1" ]]; then
  echo "===== RABBITMQ HEALTH ====="
  sudo -n docker inspect sd-rabbitmq --format '{{.State.Status}} {{.State.Health.Status}}' 2>&1 || true
  sudo -n docker exec sd-rabbitmq rabbitmq-diagnostics -q ping 2>&1 || true
  echo "===== RABBITMQ COLAS ====="
  sudo -n docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers 2>&1 || true
  echo "===== RABBITMQ CONSUMIDORES ====="
  sudo -n docker exec sd-rabbitmq rabbitmqctl list_consumers 2>&1 || true
fi

if [[ "$PHASE" == "durante" ]]; then
  echo "===== IPTABLES PARTITION ====="
  sudo -n iptables -L PARTITION -n -v 2>&1 || true
fi
REMOTE
}

log "Capturando en paralelo: escenario=$SCENARIO fase=$PHASE"
pids=()
for spec in "${NODES[@]}"; do
  collect_node "$spec" &
  pids+=("$!")
done

failures=0
for pid in "${pids[@]}"; do
  wait "$pid" || failures=$((failures + 1))
done

{
  echo "fecha_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "escenario=$SCENARIO"
  echo "fase=$PHASE"
  echo "archivos=$OUT_DIR"
  echo "modo_historial=$KEEP_HISTORY"
  echo "fallos_captura=$failures"
} | tee "$SUMMARY"

if (( failures > 0 )); then
  echo "ERROR: $failures VM(s) no pudieron ser consultadas. Revise $OUT_DIR" >&2
  exit 1
fi
log "Captura completada: $OUT_DIR"
