# Prueba de partición de red

## 1. Objetivo

Validar el comportamiento del sistema distribuido cuando un nodo pierde la comunicación con los demás por una partición de red. La prueba debe demostrar:

- Pérdida de comunicación gRPC entre nodos.
- Fallos de heartbeat y detección de nodos no disponibles.
- Estado del Replica Set de MongoDB durante la partición.
- Cambios en el inventario de nodos.
- Comportamiento del coordinador Bully.
- Estado de RabbitMQ, sus colas y consumidores.
- Reconexión de la VM aislada.
- Recuperación y convergencia del sistema.

La prueba está diseñada para la sustentación final, donde se debe inyectar una falla controlada y mostrar la recuperación en vivo.

El alcance de esta prueba es el aislamiento de red mediante `iptables`. No se detienen contenedores ni servicios. En particular, no se deben detener MongoDB, RabbitMQ ni `sd-nodo`.

## 2. Topología

| VM | Usuario | IP Tailscale | Nodo | Servicios | Rol inicial |
|---|---|---|---:|---|---|
| VM1 | `node1` | `100.110.214.118` | 1 | `sd-mongod`, `sd-nodo` | Follower |
| VM2 | `node2` | `100.124.47.95` | 2 | `sd-mongod`, `sd-nodo` | Follower |
| VM3 | `node3` | `100.88.34.28` | 3 | `sd-mongod`, `sd-rabbitmq`, `sd-mongo-init`, `sd-nodo` | Coordinador inicial |

Todos los contenedores utilizan `network_mode: host`. Por eso, las reglas `iptables` aplicadas en la VM afectan directamente a los servicios dentro de los contenedores.

Puertos relevantes:

| Servicio | Puerto |
|---|---:|
| SSH | `22/tcp` |
| gRPC y heartbeat | `5000/tcp` |
| MongoDB | `27017/tcp` |
| RabbitMQ AMQP | `5672/tcp` |
| RabbitMQ Management | `15672/tcp` |

El Replica Set utiliza:

```text
rs-grupo
100.110.214.118:27017
100.124.47.95:27017
100.88.34.28:27017
```

RabbitMQ se ejecuta en VM3:

```text
AMQP:       100.88.34.28:5672
Management: http://100.88.34.28:15672
Colas:      metrics, allocations, failover
```

## 3. Escenarios de prueba

### 3.1 Escenario recomendado: aislar VM1

Se recomienda para la demostración en vivo porque:

- VM3 mantiene disponible al coordinador inicial.
- VM3 mantiene disponible RabbitMQ.
- VM2 y VM3 conservan la mayoría de MongoDB.
- VM1 queda aislada en gRPC y MongoDB.
- VM3 puede detectar a VM1 como no disponible.
- VM1 puede reconectarse sin reiniciar servicios.
- No se provoca simultáneamente la pérdida del coordinador y del broker.


## 4. Requisitos previos

Antes de comenzar, las tres VMs deben estar:

- Encendidas.
- Con Tailscale activo.
- Accesibles mediante SSH.
- Con Docker activo.
- Con Docker Compose disponible.
- Con el repositorio disponible.
- Con el `.env` correcto para cada nodo.
- Con los contenedores ejecutándose.
- Con MongoDB saludable.
- Con RabbitMQ saludable en VM3.
- Con los tres procesos Go `sd-nodo` iniciados.

No iniciar la prueba si ya existen errores de conectividad, MongoDB o RabbitMQ.

## 5. Conexión SSH

Abrir una sesión para cada VM:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118
```

```bash
ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95
```

```bash
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28
```

En cada VM, ubicarse en la raíz del repositorio:

```bash
cd /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones
```

```bash
cd /home/node2/SD_Taller2_Integracion_Mensajeria_Transacciones
```

```bash
cd /home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones
```

## 6. Verificación de Tailscale

Ejecutar en cada VM:

```bash
tailscale status
tailscale ip -4
```

Las IP locales esperadas son:

- VM1: `100.110.214.118`.
- VM2: `100.124.47.95`.
- VM3: `100.88.34.28`.

Verificar que las tres máquinas aparezcan activas:

```bash
tailscale ping 100.110.214.118
tailscale ping 100.124.47.95
tailscale ping 100.88.34.28
```

Guardar la salida como evidencia de la fase **ANTES**.

## 7. Verificación de Docker y contenedores

### VM1

```bash
cd /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo systemctl is-active docker
sudo docker compose --profile nodo1 ps -a
```

Resultado esperado:

- `sd-mongod`: `Up` y `healthy`.
- `sd-nodo`: `Up`.

### VM2

```bash
cd /home/node2/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo systemctl is-active docker
sudo docker compose --profile nodo2 ps -a
```

Resultado esperado:

- `sd-mongod`: `Up` y `healthy`.
- `sd-nodo`: `Up`.

### VM3

```bash
cd /home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo systemctl is-active docker
sudo docker compose --profile nodo3 ps -a
```

Resultado esperado:

- `sd-mongod`: `Up` y `healthy`.
- `sd-rabbitmq`: `Up` y `healthy`.
- `sd-mongo-init`: `Exited (0)` después de inicializar el Replica Set.
- `sd-nodo`: `Up`.

En cada VM guardar también:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

No utilizar `docker compose down` durante la prueba. Esa orden detendría servicios que deben permanecer activos.

## 8. Verificación de conectividad previa

El aislamiento bloquea TCP `5000` y `27017`, pero no bloquea ICMP. Por eso `ping` puede seguir funcionando durante la partición. La validación principal debe hacerse sobre los puertos.

### Desde VM1

```bash
ping -c 3 100.124.47.95
ping -c 3 100.88.34.28
nc -vz 100.124.47.95 5000
nc -vz 100.88.34.28 5000
nc -vz 100.88.34.28 5672
```

### Desde VM2

```bash
ping -c 3 100.110.214.118
ping -c 3 100.88.34.28
nc -vz 100.110.214.118 5000
nc -vz 100.88.34.28 5000
nc -vz 100.88.34.28 5672
```

### Desde VM3

```bash
ping -c 3 100.110.214.118
ping -c 3 100.124.47.95
nc -vz 100.110.214.118 5000
nc -vz 100.124.47.95 5000
```

Antes de aplicar la partición, las pruebas a `5000`, `27017` y `5672` deben ser exitosas cuando corresponda.

## 9. Verificación de MongoDB antes de aislar

Ejecutar en VM3:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => m.name + ' -> ' + m.stateStr)"
```

El resultado inicial esperado es similar a:

```text
100.110.214.118:27017 -> SECONDARY
100.124.47.95:27017 -> SECONDARY
100.88.34.28:27017 -> PRIMARY
```

El `PRIMARY` puede cambiar si el Replica Set ya fue sometido a otra prueba. Registrar el estado real, no reemplazarlo por el estado esperado.

Verificar salud de los miembros:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name, state:m.stateStr, health:m.health}))"
```

Consultar el inventario:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find({_id: {$in: ['node_1', 'node_2', 'node_3']}}).pretty()"
```

Consultar el coordinador persistido:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

Guardar estas salidas como fase **ANTES**.

## 10. Verificación de RabbitMQ antes de aislar

Ejecutar en VM3:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics -q ping
```

El resultado esperado es:

```text
Ping succeeded
```

Consultar colas y consumidores:

```bash
sudo docker exec sd-rabbitmq rabbitmqctl list_queues \
  name messages_ready messages_unacknowledged consumers
```

```bash
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

Las colas principales son:

- `metrics`.
- `allocations`.
- `failover`.

RabbitMQ permanece en VM3 y el aislamiento actual no bloquea el puerto `5672` ni el panel `15672`.

## 11. Normalizar los scripts

Si los scripts fueron copiados desde Windows, corregir los finales de línea antes de ejecutar la prueba. Repetir en cada VM donde se utilicen scripts:

```bash
cd /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones
sed -i 's/\r$//' scripts/particion/*.sh
chmod +x scripts/particion/*.sh
```

En VM2:

```bash
cd /home/node2/SD_Taller2_Integracion_Mensajeria_Transacciones
sed -i 's/\r$//' scripts/particion/*.sh
chmod +x scripts/particion/*.sh
```

En VM3:

```bash
cd /home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones
sed -i 's/\r$//' scripts/particion/*.sh
chmod +x scripts/particion/*.sh
```

## 12. Abrir los logs

Abrir una terminal SSH independiente para cada VM.

En VM1:

```bash
sudo docker logs -f --tail=100 sd-nodo
```

En VM2:

```bash
sudo docker logs -f --tail=100 sd-nodo
```

En VM3:

```bash
sudo docker logs -f --tail=100 sd-nodo
```

Buscar en los logs:

- `coordinator`.
- `consuming metrics`.
- `heartbeat`.
- `election`.
- `failover`.
- `error`.
- `timeout`.
- `OFFLINE`.

Guardar una captura inicial de cada log como fase **ANTES**.

## 13. Registrar el estado inicial

En cada VM:

```bash
{
  echo '===== FASE ANTES ====='
  date -u
  hostname
  echo '===== TAILSCALE ====='
  tailscale status
  echo '===== CONTENEDORES ====='
  sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
  echo '===== PUERTOS ====='
  sudo ss -lntp | grep -E ':(5000|27017|5672|15672)\b' || true
  echo '===== LOG SD-NODO ====='
  sudo docker logs --timestamps --tail=100 sd-nodo
} | tee "estado-antes-$(hostname).log"
```

Desde VM3 guardar MongoDB y RabbitMQ:

```bash
{
  echo '===== REPLICA SET ====='
  sudo docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
  echo '===== INVENTARIO ====='
  sudo docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()"
  echo '===== COORDINADOR ====='
  sudo docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
  echo '===== RABBITMQ ====='
  sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers
  sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
} | tee estado-antes-servicios.log
```

## 14. Escenario recomendado: aislar VM1

La aplicación de la partición se realiza únicamente en VM1.

En VM1:

```bash
cd /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo bash scripts/particion/aislar.sh \
  --interface tailscale0 \
  --grpc-port 5000 \
  --mongo-port 27017
```

El script debe crear la cadena `PARTITION`, insertar reglas en `INPUT` y `OUTPUT` y mostrar las reglas activas.

Verificar las reglas:

```bash
sudo iptables -L PARTITION -n -v
sudo iptables -S INPUT
sudo iptables -S OUTPUT
```

El script permite TCP `22`, por lo que SSH debe continuar funcionando. Bloquea tráfico TCP de entrada y salida asociado a `5000` y `27017` sobre `tailscale0`.

No bloquea:

- ICMP/ping.
- Todo el tráfico de Tailscale.
- RabbitMQ en `5672`.
- RabbitMQ Management en `15672`.

## 15. Validar los puertos durante la partición

Desde VM1, los puertos gRPC y MongoDB de los otros nodos deben fallar o quedar en timeout:

```bash
nc -vz 100.124.47.95 5000
nc -vz 100.88.34.28 5000
nc -vz 100.124.47.95 27017
nc -vz 100.88.34.28 27017
```

La conexión SSH debe seguir funcionando:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118
```

El ping puede seguir respondiendo:

```bash
ping -c 3 100.124.47.95
ping -c 3 100.88.34.28
```

Esto es normal y no demuestra que la partición haya fallado. La validación importante es el bloqueo de los puertos `5000` y `27017`.

Desde VM2 y VM3, comprobar que tampoco pueden alcanzar los puertos bloqueados de VM1:

```bash
nc -vz 100.110.214.118 5000
nc -vz 100.110.214.118 27017
```

## 16. Observar la aplicación durante la partición

En cada VM, consultar los logs recientes:

```bash
sudo docker logs --since=2m sd-nodo | \
  grep -Ei 'heartbeat|election|coordinator|error|timeout|mongo|offline|failover'
```

### Comportamiento esperado al aislar VM1

VM1 es follower. Por lo tanto:

- VM1 pierde comunicación gRPC con VM2 y VM3.
- Los heartbeats hacia el coordinador fallan después del timeout configurado.
- VM1 puede iniciar una elección local al no alcanzar a sus peers.
- VM3 continúa siendo coordinador para el grupo que mantiene comunicación.
- VM2 y VM3 siguen operando entre sí.
- VM3 puede marcar VM1 como `OFFLINE` en el inventario.
- No se espera una nueva elección global si VM3 sigue disponible para VM2.

El tiempo de detección depende de `TIMEOUT_MS` y del intervalo del monitor de liveness. Con la configuración normal, el primer fallo debe aparecer aproximadamente después de tres segundos, aunque la actualización del inventario puede tardar más.

## 17. Verificar MongoDB durante la partición

En VM3:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health,msg:m.lastHeartbeatMessage}))"
```

Durante la partición se pueden observar:

- VM1 con `health: 0`.
- Mensajes de timeout hacia VM1.
- VM2 y VM3 manteniendo la mayoría.
- Un `PRIMARY` activo en el grupo disponible.

Consultar el inventario:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find({_id: {$in: ['node_1', 'node_2', 'node_3']}}).pretty()"
```

La evidencia esperada para VM1 es:

```text
status: OFFLINE
```

El estado `OFFLINE` debe confirmarse mediante la consulta real. Si la escritura no puede confirmarse por MongoDB, guardar el error y no declarar el resultado como exitoso.

En VM1 también se puede consultar el estado local:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
```

## 18. Verificar RabbitMQ durante la partición

En VM3:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics -q ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues \
  name messages_ready messages_unacknowledged consumers
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

RabbitMQ debe continuar saludable porque `aislar.sh` no bloquea el puerto `5672`.

El coordinador activo continúa siendo VM3 en este escenario. Por tanto, se espera que VM3 conserve el consumidor de las colas:

- `metrics`.
- `allocations`.
- `failover`.

La cola puede mostrar cero mensajes disponibles aunque exista actividad, porque el consumidor puede confirmar los mensajes rápidamente. Registrar también los logs de VM3:

```bash
sudo docker logs --since=2m sd-nodo | \
  grep -Ei 'consuming metrics|rabbit|metrics|allocation|failover|error'
```

## 19. Guardar evidencia de la fase DURANTE

En VM1:

```bash
{
  echo '===== FASE DURANTE - VM1 AISLADA ====='
  date -u
  sudo iptables -L PARTITION -n -v
  sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
  sudo docker logs --since=5m --timestamps sd-nodo
} | tee estado-durante-vm1.log
```

En VM3:

```bash
{
  echo '===== FASE DURANTE - VM3 ====='
  date -u
  sudo docker ps --format 'table {{.Names}}\t{{.Status}}'
  sudo docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
  sudo docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()"
  sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers
  sudo docker logs --since=5m --timestamps sd-nodo
} | tee estado-durante-vm3.log
```

En VM2:

```bash
sudo docker logs --since=5m --timestamps sd-nodo | tee estado-durante-vm2.log
```

## 20. Reconectar VM1

Cuando la evidencia de la partición esté completa, ejecutar en VM1:

```bash
cd /home/node1/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo bash scripts/particion/reconectar.sh
```

El resultado esperado incluye:

```text
Nodo reconectado: reglas PARTITION eliminadas.
OK: sin reglas residuales sobre 5000/27017.
```

Verificar manualmente:

```bash
sudo iptables -L PARTITION -n -v
sudo iptables -S INPUT
sudo iptables -S OUTPUT
```

La cadena `PARTITION` debe haber sido eliminada o no debe tener reglas activas. Si se usó latencia adicional, retirarla también:

```bash
sudo bash scripts/particion/latencia_netem.sh tailscale0 off
sudo tc qdisc show dev tailscale0
```

## 21. Verificar la recuperación y convergencia

Después de reconectar, esperar varios ciclos de heartbeat y consultar los logs:

```bash
sudo docker logs --since=2m sd-nodo | \
  grep -Ei 'heartbeat|election|coordinator|online|offline|mongo|error'
```

Verificar nuevamente desde VM3:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
```

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find({_id: {$in: ['node_1', 'node_2', 'node_3']}}).pretty()"
```

Esperar hasta que VM1 vuelva a comunicarse y su estado lógico vuelva a `ONLINE`, si la aplicación logra registrar el heartbeat y confirmar la escritura en MongoDB.

Verificar conectividad restaurada:

```bash
nc -vz 100.110.214.118 5000
nc -vz 100.110.214.118 27017
nc -vz 100.124.47.95 5000
nc -vz 100.88.34.28 5000
```

RabbitMQ debe continuar funcionando:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics -q ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues \
  name messages_ready messages_unacknowledged consumers
```

## 22. Escenario avanzado: aislar VM3

Este escenario es opcional y no es el recomendado para la demostración inicial.

En VM3:

```bash
cd /home/node3/SD_Taller2_Integracion_Mensajeria_Transacciones
sudo bash scripts/particion/aislar.sh \
  --interface tailscale0 \
  --grpc-port 5000 \
  --mongo-port 27017
```

El resultado probable es:

- VM1 y VM2 pierden los heartbeats de VM3.
- VM2 inicia Bully y puede convertirse en coordinador para VM1/VM2.
- VM3 conserva localmente su rol de coordinador porque no recibe heartbeats de sus followers mediante gRPC.
- Puede existir *split-brain* entre VM2 y VM3.
- MongoDB puede elegir un `PRIMARY` entre VM1 y VM2 porque conservan dos miembros.
- RabbitMQ permanece accesible en `100.88.34.28:5672`.
- VM1 y VM2 pueden continuar publicando eventos al broker de VM3.
- Pueden existir consumidores o coordinadores con visiones distintas del liderazgo.

Durante este escenario, guardar explícitamente las salidas de:

```bash
sudo docker logs --since=5m sd-nodo
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages_ready messages_unacknowledged consumers
```

No considerar este escenario exitoso solo porque aparece un nuevo coordinador. El resultado debe analizarse junto con el estado de MongoDB y RabbitMQ.

Para reconectar VM3:

```bash
sudo bash scripts/particion/reconectar.sh
```

Después de la reconexión, esperar la nueva elección y la convergencia de los tres nodos antes de tomar la evidencia final.

## 23. Verificación final

En cada VM:

```bash
sudo docker compose ps -a
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

En VM3:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
```

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics -q ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues \
  name messages_ready messages_unacknowledged consumers
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

Estado final esperado:

- VM1, VM2 y VM3 tienen `sd-nodo` activo.
- Las tres instancias `sd-mongod` están saludables.
- `sd-rabbitmq` está saludable en VM3.
- `sd-mongo-init` puede estar `Exited (0)`.
- No existen reglas `PARTITION` activas.
- Los tres miembros del Replica Set están visibles y saludables.
- El inventario contiene los tres nodos.
- VM1 vuelve a `ONLINE` después de la reconexión.
- RabbitMQ conserva sus colas y consumidores esperados.
- El coordinador final coincide con el comportamiento observado en los logs y en `cluster_metadata`.


Para guardar logs desde una máquina Linux de administración:

```bash
mkdir -p particion-red/antes particion-red/durante particion-red/despues

ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 \
  'sudo docker logs --since=15m --timestamps sd-nodo' \
  > particion-red/despues/nodo1.log

ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 \
  'sudo docker logs --since=15m --timestamps sd-nodo' \
  > particion-red/despues/nodo2.log

ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 \
  'sudo docker logs --since=15m --timestamps sd-nodo' \
  > particion-red/despues/nodo3.log
```

## 25. Criterios de éxito

La prueba recomendada de aislamiento de VM1 es exitosa si:

1. Las tres VMs son accesibles por SSH antes, durante y después de la partición.
2. Tailscale muestra las IP correctas y conectividad inicial.
3. Docker y Docker Compose están activos en las tres VMs.
4. Los contenedores iniciales cumplen el estado esperado.
5. MongoDB inicia con un Replica Set de tres miembros.
6. RabbitMQ inicia saludable con sus colas y consumidores.
7. Al aislar VM1, los puertos `5000` y `27017` dejan de ser accesibles desde VM1 hacia los otros nodos.
8. SSH continúa funcionando.
9. Ping puede continuar funcionando y se interpreta correctamente.
10. VM3 detecta la pérdida de heartbeats de VM1.
11. VM3 puede marcar VM1 como `OFFLINE`, o se registra claramente si la escritura no pudo confirmarse.
12. VM2 y VM3 continúan operando y mantienen la mayoría de MongoDB.
13. RabbitMQ permanece saludable y disponible.
14. Al ejecutar `reconectar.sh`, no quedan reglas residuales en `5000` ni `27017`.
15. VM1 recupera la comunicación y vuelve a converger con el grupo.
16. Las tres VMs terminan con sus servicios activos y el resultado queda respaldado por logs y consultas.