# Prueba de partición de red

## Objetivo

Validar el aislamiento temporal de VM1 mediante `iptables`, sin apagar contenedores ni servicios.

La prueba debe demostrar que:

1. VM1 pierde comunicación gRPC y MongoDB.
2. VM1 aparece como `OFFLINE`.
3. VM3 continúa como coordinador.
4. RabbitMQ permanece disponible.
5. VM1 se reconecta y el sistema converge.

## Topología

| VM | Dirección | Nodo | Servicios |
|---|---|---|---|
| VM1 | `node1@100.110.214.118` | `node_1` | `sd-mongod`, `sd-nodo` |
| VM2 | `node2@100.124.47.95` | `node_2` | `sd-mongod`, `sd-nodo` |
| VM3 | `node3@100.88.34.28` | `node_3` | `sd-mongod`, `sd-rabbitmq`, `sd-nodo` |

La partición en VM1 bloquea:

```text
TCP 5000  -> gRPC y heartbeats
TCP 27017 -> MongoDB
```

Se mantienen disponibles:

```text
TCP 22   -> SSH
TCP 5672 -> RabbitMQ
```

## Requisitos previos

Desde la raíz del repositorio:

```bash
cd /c/Repos/GitHub/SD_Taller2_Integracion_Mensajeria_Transacciones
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
bash -n scripts/demo/particion_red.sh
```

Antes de iniciar, las tres VM deben estar encendidas, con Docker activo, MongoDB saludable, RabbitMQ activo y los tres procesos `sd-nodo` ejecutándose.

## Flujo semi-automatizado

Ejecutar exactamente en este orden:

```bash
bash scripts/demo/particion_red.sh 1_antes
bash scripts/demo/particion_red.sh 2_aislar
bash scripts/demo/particion_red.sh 3_estado
bash scripts/demo/particion_red.sh 4_reconectar
bash scripts/demo/particion_red.sh 5_despues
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

### `2_aislar`

Aplica las reglas de partición en VM1. No detiene contenedores.

El script normaliza y ejecuta remotamente `aislar.sh`, y verifica reglas `DROP` para `5000` y `27017`.

### `3_estado`

Espera la detección de heartbeats y valida:

```text
node_1 AGENT OFFLINE
node_3 COORDINATOR ONLINE
active_coordinator=node_3
```

También captura logs, inventario, Replica Set, RabbitMQ y reglas `iptables`.

Durante la partición puede haber más de un consumidor por cola, porque el puerto `5672` de RabbitMQ permanece abierto. La validación durante esta fase exige al menos un consumidor por cola.

### `4_reconectar`

Elimina las reglas de partición de VM1 y comprueba la conectividad hacia VM2 y VM3.

### `5_despues`

Valida la convergencia final:

```text
node_1 AGENT ONLINE
node_2 AGENT ONLINE
node_3 COORDINATOR ONLINE
active_coordinator=node_3
Replica Set saludable
Un consumidor por cola
```

También verifica que VM1 no conserve reglas `DROP` en la cadena `PARTITION`.

## Evidencias

Las capturas se guardan en:

```text
evidencias/demo/particion-red/antes/
evidencias/demo/particion-red/durante/
evidencias/demo/particion-red/despues/
```

## Comandos manuales esenciales

Usarlos solo si el script semi-automatizado falla.

### Consultar inventario y coordinador

Desde VM3:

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

### Aislar manualmente VM1

En VM1:

```bash
sudo bash scripts/particion/aislar.sh \
  --interface tailscale0 \
  --grpc-port 5000 \
  --mongo-port 27017
```

Verificar reglas:

```bash
sudo iptables -L PARTITION -n -v
```

La conexión SSH debe continuar funcionando, pero los puertos `5000` y `27017` deben quedar bloqueados.

### Revisar logs durante la partición

En VM3:

```bash
sudo docker logs --since=10m sd-nodo 2>&1 | \
  grep -Ei 'heartbeat|timeout|offline|error|failover'
```

### Reconectar manualmente VM1

En VM1:

```bash
sudo bash scripts/particion/reconectar.sh
```

Verificar que no queden reglas de partición:

```bash
sudo iptables -L PARTITION -n -v
```

### Comprobar puertos después de reconectar

Desde VM1:

```bash
nc -zvw5 100.124.47.95 5000
nc -zvw5 100.88.34.28 5000
nc -zvw5 100.124.47.95 27017
nc -zvw5 100.88.34.28 27017
```

## Reglas importantes

No ejecutar durante la prueba:

```bash
docker compose down -v
sudo docker restart sd-mongod
sudo docker restart sd-rabbitmq
sudo docker stop sd-nodo
```

La prueba de partición solo modifica `iptables` en VM1. No se deben detener contenedores ni servicios.
