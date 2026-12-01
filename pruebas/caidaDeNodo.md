# Prueba de caída del coordinador

## Objetivo

Validar que, al detener únicamente `sd-nodo` en VM3:

1. VM2 detecta la pérdida de heartbeats.
2. Bully elige a `node_2` como coordinador.
3. MongoDB y RabbitMQ permanecen activos.
4. VM3 se recupera.
5. `node_3` vuelve a ser coordinador.

La prueba se ejecuta desde Git Bash, WSL o Linux, en la raíz del repositorio.

## Topología

| VM | Dirección | Nodo | Servicios |
|---|---|---|---|
| VM1 | `node1@100.110.214.118` | `node_1` | `sd-mongod`, `sd-nodo` |
| VM2 | `node2@100.124.47.95` | `node_2` | `sd-mongod`, `sd-nodo` |
| VM3 | `node3@100.88.34.28` | `node_3` | `sd-mongod`, `sd-rabbitmq`, `sd-nodo` |

## Requisitos previos

Desde la raíz del repositorio:

```bash
cd /c/Repos/GitHub/SD_Taller2_Integracion_Mensajeria_Transacciones
```

Verificar la llave SSH:

```bash
test -f ~/.ssh/id_ed25519_vm && echo "Llave encontrada"
```

Verificar SSH y `sudo` sin contraseña:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 'sudo -n true'
ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 'sudo -n true'
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 'sudo -n true'
```

Verificar la sintaxis:

```bash
bash -n scripts/demo/estado_cluster.sh
bash -n scripts/demo/caida_nodo.sh
```

Antes de iniciar, las tres VM deben estar encendidas, con Docker activo, MongoDB saludable, RabbitMQ activo y los tres procesos `sd-nodo` ejecutándose.

## Flujo semi-automatizado

Ejecutar exactamente en este orden:

```bash
bash scripts/demo/caida_nodo.sh 1_antes
bash scripts/demo/caida_nodo.sh 2_tumbar
bash scripts/demo/caida_nodo.sh 3_estado
bash scripts/demo/caida_nodo.sh 4_recuperar
bash scripts/demo/caida_nodo.sh 5_despues
```

### `1_antes`

Valida el estado inicial:

```text
node_1 AGENT ONLINE
node_2 AGENT ONLINE
node_3 COORDINATOR ONLINE
active_coordinator=node_3
Replica Set saludable
```

No continuar si esta fase falla.

### `2_tumbar`

Detiene únicamente `sd-nodo` en VM3. MongoDB y RabbitMQ deben continuar activos.

### `3_estado`

Valida la elección Bully. El resultado esperado es:

```text
node_2 COORDINATOR ONLINE
active_coordinator=node_2
```

En los logs deben aparecer eventos equivalentes a `heartbeat failed` y `starting re-election`.

### `4_recuperar`

Inicia nuevamente `sd-nodo` en VM3. No reinicia MongoDB ni RabbitMQ.

### `5_despues`

Valida la recuperación:

```text
node_1 AGENT ONLINE
node_2 AGENT ONLINE
node_3 COORDINATOR ONLINE
active_coordinator=node_3
Replica Set saludable
Un consumidor por cola
```

## Evidencias

Las capturas se guardan en:

```text
evidencias/demo/caida-nodo/antes/
evidencias/demo/caida-nodo/durante/
evidencias/demo/caida-nodo/despues/
```

## Comandos manuales esenciales

Usarlos solo si el script semi-automatizado falla.

### Consultar inventario y coordinador

Desde VM3 o VM2:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.findOne({_id:'cluster_metadata'})"
```

### Consultar Replica Set

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
```

### Consultar RabbitMQ

En VM3:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics -q ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers
```

### Detener manualmente el coordinador

En VM3:

```bash
sudo docker stop sd-nodo
```

Verificar que MongoDB y RabbitMQ sigan activos:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

### Revisar logs del failover

En VM1 y VM2:

```bash
sudo docker logs --since=10m sd-nodo 2>&1 | \
  grep -Ei 'heartbeat failed|starting re-election|coordinator|consuming|timeout|error'
```

### Recuperar manualmente VM3

```bash
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 \
  'sudo -n docker start sd-nodo'
```

### Reglas importantes

No ejecutar:

```bash
docker compose down -v
sudo docker restart sd-mongod
sudo docker restart sd-rabbitmq
```

La prueba debe detener y recuperar únicamente `sd-nodo` en VM3.
