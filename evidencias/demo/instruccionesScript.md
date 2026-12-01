# Guía de demostraciones semi-automatizadas

Esta guía describe las pruebas de caída del coordinador y partición de red mediante los scripts ubicados en `scripts/demo/`.

## 1. Requisitos

Ejecuta los comandos desde **Git Bash**, WSL o Linux, ubicado en la raíz del repositorio:

```bash
cd /c/Repos/GitHub/SD_Taller2_Integracion_Mensajeria_Transacciones
```

En Linux, utiliza la ruta real del repositorio.

Topología utilizada:

| VM | IP | Rol inicial |
|---|---|---|
| VM1 | `100.110.214.118` | Agente, `node_1` |
| VM2 | `100.124.47.95` | Agente, `node_2` |
| VM3 | `100.88.34.28` | Coordinador, `node_3` |

La llave SSH esperada es:

```text
~/.ssh/id_ed25519_vm
```

Verifica que exista:

```bash
test -f ~/.ssh/id_ed25519_vm && echo "Llave encontrada"
```

Verifica SSH:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 hostname
ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 hostname
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 hostname
```

La salida esperada es:

```text
node1
node2
node3
```

Verifica `sudo` sin contraseña:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 'sudo -n true'
ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 'sudo -n true'
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 'sudo -n true'
```

Los tres comandos deben terminar sin solicitar contraseña.

## 2. Validar la sintaxis

Antes de iniciar cualquiera de las pruebas:

```bash
bash -n scripts/demo/estado_cluster.sh
bash -n scripts/demo/caida_nodo.sh
bash -n scripts/demo/particion_red.sh
```

Si los scripts fueron editados en Windows y aparece un error relacionado con `$'\r'`, conviértelos a finales de línea LF:

```bash
sed -i 's/\r$//' scripts/demo/*.sh
sed -i 's/\r$//' scripts/particion/*.sh
```

## 3. Script de captura de estado

`scripts/demo/estado_cluster.sh` consulta las tres VM y guarda una captura de evidencia. Registra:

- Tailscale, Docker y Docker Compose.
- Contenedores y puertos.
- Variables efectivas de `sd-nodo`.
- Logs de los nodos Go.
- Estado del Replica Set y `hello` de MongoDB.
- Inventario de nodos y coordinador persistido.
- Estado de RabbitMQ, colas y consumidores.
- Reglas `iptables` durante una partición.

Uso directo:

```bash
bash scripts/demo/estado_cluster.sh antes caida-nodo
bash scripts/demo/estado_cluster.sh durante caida-nodo
bash scripts/demo/estado_cluster.sh despues caida-nodo
```

Para partición de red:

```bash
bash scripts/demo/estado_cluster.sh antes particion-red
bash scripts/demo/estado_cluster.sh durante particion-red
bash scripts/demo/estado_cluster.sh despues particion-red
```

Normalmente los scripts de demostración llaman internamente a este capturador.

## 4. Prueba de caída del coordinador

### Objetivo

Comprobar que:

1. Los tres nodos comienzan activos.
2. `node_3` es el coordinador inicial.
3. Se detiene únicamente el proceso Go de VM3.
4. Bully elige a `node_2` como nuevo coordinador.
5. MongoDB y RabbitMQ continúan activos.
6. VM3 se recupera.
7. `node_3` vuelve a ser coordinador.

### Secuencia

Ejecuta los pasos en este orden:

```bash
bash scripts/demo/caida_nodo.sh 1_antes
bash scripts/demo/caida_nodo.sh 2_tumbar
bash scripts/demo/caida_nodo.sh 3_estado
bash scripts/demo/caida_nodo.sh 4_recuperar
bash scripts/demo/caida_nodo.sh 5_despues
```

### `1_antes`

Captura y valida el estado inicial. Debe confirmar:

```text
node_1 -> AGENT, ONLINE
node_2 -> AGENT, ONLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
Replica Set saludable
```

RabbitMQ debe tener un consumidor por cola:

```text
metrics       consumers=1
allocations   consumers=1
failover      consumers=1
```

No continúes si esta fase falla.

### `2_tumbar`

Detiene únicamente el contenedor `sd-nodo` de VM3:

```text
sd-nodo en VM3: detenido
sd-mongod en VM3: activo
sd-rabbitmq en VM3: activo
```

El script no detiene MongoDB ni RabbitMQ. Al finalizar muestra el siguiente paso:

```bash
bash scripts/demo/caida_nodo.sh 3_estado
```

### `3_estado`

Espera los heartbeats y valida la elección Bully. El resultado esperado es:

```text
node_2 -> COORDINATOR, ONLINE
active_coordinator -> node_2
```

En los logs pueden aparecer mensajes como:

```text
heartbeat failed
starting re-election
coordinator: consuming metrics, allocations and failover
```

Durante la explicación, indicar que VM3 dejó de responder, VM2 detectó la caída y asumió el consumo de RabbitMQ.

### `4_recuperar`

Inicia nuevamente `sd-nodo` en VM3:

```bash
sudo docker start sd-nodo
```

MongoDB y RabbitMQ no se reinician.

### `5_despues`

Captura y valida la recuperación final. Debe confirmar:

```text
node_1 -> AGENT, ONLINE
node_2 -> AGENT, ONLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
Replica Set saludable
Un consumidor por cola
```

Resultado esperado:

```text
[DEMO] Validación final completada: node_3 coordinador, nodos ONLINE, Replica Set saludable y un consumidor por cola.
```

## 5. Prueba de partición de red

### Objetivo

Comprobar que VM1 puede aislarse temporalmente sin apagarla, mientras VM3 continúa como coordinador.

La partición bloquea en VM1 únicamente:

```text
TCP 5000  -> gRPC
TCP 27017 -> MongoDB
```

Se mantienen disponibles:

```text
TCP 22   -> SSH
TCP 5672 -> RabbitMQ
```

### Secuencia

Ejecuta los pasos en este orden:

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
node_1 -> AGENT, ONLINE
node_2 -> AGENT, ONLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
Replica Set saludable
```

### `2_aislar`

Aplica las reglas de `iptables` en VM1 y verifica que existan reglas `DROP` para los puertos `5000` y `27017`.

No se detienen contenedores. VM1 continúa encendida y accesible por SSH.

Al finalizar, el script indica ejecutar:

```bash
bash scripts/demo/particion_red.sh 3_estado
```

### `3_estado`

Espera la detección del heartbeat y valida:

```text
node_1 -> AGENT, OFFLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
```

También captura:

- Logs de VM2 y VM3.
- Inventario de MongoDB.
- Estado del Replica Set.
- Reglas de `iptables` en VM1.
- Colas y consumidores de RabbitMQ.

Durante la partición se exige al menos un consumidor por cola. Puede aparecer más de un consumidor porque RabbitMQ continúa accesible por el puerto `5672`. Esta es una limitación conocida del alcance de la partición.

### `4_reconectar`

Elimina las reglas de partición de VM1 y comprueba la conectividad hacia VM2 y VM3 en los puertos `5000` y `27017`.

No reinicia MongoDB ni RabbitMQ.

### `5_despues`

Espera la convergencia y valida:

```text
node_1 -> AGENT, ONLINE
node_2 -> AGENT, ONLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
Replica Set saludable
Un consumidor por cola
```

También verifica que VM1 no conserve reglas `DROP` en la cadena `PARTITION`.

Resultado esperado:

```text
[DEMO] Partición finalizada: VM1 ONLINE, Replica Set saludable, node_3 coordinador y un consumidor por cola.
```

## 6. Evidencias

Las capturas se guardan automáticamente en:

```text
evidencias/demo/caida-nodo/
evidencias/demo/particion-red/
```

Para la caída:

```text
evidencias/demo/caida-nodo/antes/
evidencias/demo/caida-nodo/durante/
evidencias/demo/caida-nodo/despues/
```

Para la partición:

```text
evidencias/demo/particion-red/antes/
evidencias/demo/particion-red/durante/
evidencias/demo/particion-red/despues/
```

Si se desean conservar varias ejecuciones sin sobrescribir los resúmenes, puede usarse:

```bash
KEEP_HISTORY=1 bash scripts/demo/caida_nodo.sh 1_antes
KEEP_HISTORY=1 bash scripts/demo/particion_red.sh 1_antes
```

## 7. Reglas de seguridad

No ejecutar durante estas pruebas:

```bash
docker compose down -v
```

Esa orden puede eliminar los volúmenes de MongoDB y RabbitMQ.

La prueba de caída detiene únicamente `sd-nodo` en VM3. La prueba de partición modifica únicamente las reglas de red de VM1. No detener manualmente `sd-mongod` ni `sd-rabbitmq`.

## 8. Recuperación manual

Si VM3 queda con `sd-nodo` detenido:

```bash
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 \
  'sudo -n docker start sd-nodo'
```

Si VM1 conserva reglas de partición:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 \
  'sudo -n bash /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones/scripts/particion/reconectar.sh'
```

Después de una recuperación manual, ejecuta la fase final correspondiente:

```bash
bash scripts/demo/caida_nodo.sh 5_despues
bash scripts/demo/particion_red.sh 5_despues
```
