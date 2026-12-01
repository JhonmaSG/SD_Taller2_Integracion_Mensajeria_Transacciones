#!/usr/bin/env bash
# Captura únicamente la evidencia necesaria para las demostraciones.
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_vm}"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)

PHASE="${1:-}"
SCENARIO="${2:-${DEMO_SCENARIO:-caida-nodo}}"
LOG_SINCE="${LOG_SINCE:-5m}"
LOG_TAIL="${LOG_TAIL:-100}"

usage() {
  echo "Uso: bash scripts/demo/estado_cluster.sh {antes|durante|despues} [caida-nodo|particion-red]" >&2
}

case "$PHASE" in antes|durante|despues) ;; *) usage; exit 64 ;; esac
case "$SCENARIO" in caida-nodo|particion-red) ;; *) echo "Escenario inválido: $SCENARIO" >&2; exit 64 ;; esac
[[ -f "$SSH_KEY" ]] || { echo "No existe la llave SSH: $SSH_KEY" >&2; exit 2; }
if LC_ALL=C grep -q $'\r' "${BASH_SOURCE[0]}"; then
  echo "ERROR: este script tiene finales CRLF. Conviértalo a LF." >&2
  exit 2
fi

OUT_DIR="$ROOT_DIR/evidencias/demo/$SCENARIO/$PHASE"
mkdir -p "$OUT_DIR"

NODES=(
  "node1@100.110.214.118|1|nodo1|/home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones"
  "node2@100.124.47.95|2|nodo2|/home/node2/SD_Taller2_Integracion_Mensajeria_Transacciones"
  "node3@100.88.34.28|3|nodo3|/home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones"
)

log() { printf '[demo][%s] %s\n' "$PHASE" "$*"; }

collect_node() {
  local spec="$1" user_host node_id profile repo file
  IFS='|' read -r user_host node_id profile repo <<< "$spec"
  file="$OUT_DIR/nodo${node_id}.log"
  log "Consultando VM${node_id} (${user_host}) -> $file"

  if ssh "${SSH_OPTS[@]}" "$user_host" \
    "bash -s -- '$repo' '$profile' '$node_id' '$PHASE' '$LOG_SINCE' '$LOG_TAIL' '$SCENARIO'" \
    >"$file" 2>&1 <<'REMOTE'
set +e
REPO="$1"
PROFILE="$2"
NODE_ID="$3"
PHASE="$4"
LOG_SINCE="$5"
LOG_TAIL="$6"
SCENARIO="$7"

if ! sudo -n true >/dev/null 2>&1; then
  echo "ERROR: sudo sin contraseña disponible en $(hostname)"
  exit 3
fi

section() { echo; echo "===== $1 ====="; }

echo "===== DEMO CLUSTER ====="
echo "fase=$PHASE fecha_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "node_id=$NODE_ID hostname=$(hostname)"

if [[ "$SCENARIO" == "caida-nodo" ]]; then
  section "DOCKER PS"
  sudo -n docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

  section "LOG SD-NODO"
  sudo -n docker logs --timestamps --since="$LOG_SINCE" --tail="$LOG_TAIL" sd-nodo 2>&1 || true

  section "MONGODB REPLICA SET"
  sudo -n docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))" 2>&1 || true

  section "INVENTARIO"
  sudo -n docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()" 2>&1 || true

elif [[ "$SCENARIO" == "particion-red" && "$PHASE" == "antes" ]]; then
  section "TAILSCALE"
  if command -v tailscale >/dev/null 2>&1; then
    tailscale ip -4
  else
    echo "tailscale: no instalado"
  fi

  section "IPTABLES ANTES"
  if [[ "$NODE_ID" == "1" ]]; then
    sudo -n iptables -L PARTITION -n -v 2>&1 || true
  else
    echo "Las reglas PARTITION se verifican en VM1"
  fi

  section "LOG SD-NODO"
  sudo -n docker logs --timestamps --since="$LOG_SINCE" --tail="$LOG_TAIL" sd-nodo 2>&1 || true

  section "MONGODB REPLICA SET"
  sudo -n docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))" 2>&1 || true

  section "INVENTARIO"
  sudo -n docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()" 2>&1 || true

else
  if [[ "$SCENARIO" == "particion-red" && "$PHASE" == "durante" ]]; then
    section "IPTABLES DURANTE"
    if [[ "$NODE_ID" == "1" ]]; then
      sudo -n iptables -L PARTITION -n 2>&1 | grep -E 'Chain PARTITION|DROP' || true
    else
      echo "Las reglas PARTITION se verifican en VM1"
    fi
  elif [[ "$SCENARIO" == "particion-red" && "$PHASE" == "despues" ]]; then
    section "IPTABLES DESPUES"
    if [[ "$NODE_ID" != "1" ]]; then
      echo "Las reglas PARTITION se verifican en VM1"
    elif sudo -n iptables -L PARTITION -n 2>/dev/null | grep -q DROP; then
      echo "ERROR: todavía existen reglas DROP en PARTITION"
    else
      echo "Sin reglas DROP: partición retirada"
    fi
  fi

  section "LOG SD-NODO"
  sudo -n docker logs --timestamps --since="$LOG_SINCE" --tail="$LOG_TAIL" sd-nodo 2>&1 || true

  section "MONGODB REPLICA SET"
  sudo -n docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))" 2>&1 || true

  section "INVENTARIO"
  sudo -n docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()" 2>&1 || true

  if [[ "$SCENARIO" == "particion-red" && "$PHASE" == "despues" ]]; then
    section "COORDINADOR PERSISTIDO"
    sudo -n docker exec sd-mongod mongosh inventory --quiet --eval \
      "db.nodes.findOne({_id:'cluster_metadata'})" 2>&1 || true
  fi
fi
REMOTE
  then
    :
  else
    local status=$?
    echo "ERROR: la captura SSH falló para $user_host" >>"$file"
    return "$status"
  fi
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

printf 'fecha_utc=%s\nescenario=%s\nfase=%s\nfallos_captura=%s\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SCENARIO" "$PHASE" "$failures"

if (( failures > 0 )); then
  echo "ERROR: $failures VM(s) no pudieron ser consultadas. Revise $OUT_DIR" >&2
  exit 1
fi
log "Captura completada: $OUT_DIR/nodo1.log, nodo2.log y nodo3.log"
