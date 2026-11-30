# Prueba de caída del coordinador `sd-nodo`

**Proyecto:** Sistema de Gestión Distribuida de Recursos de Borde  
**Asignatura:** Sistemas Distribuidos Modernos  
**Prueba:** caída controlada del proceso Go `sd-nodo` en VM3  
**Fecha de ejecución:** completar al realizar la prueba  
**Responsable:** completar  

## 1. Objetivo y alcance

Validar que el sistema mantiene la operación cuando se detiene únicamente el proceso Go `sd-nodo` del coordinador inicial, ubicado en VM3. La prueba debe comprobar que el nodo 2 detecta la ausencia de heartbeats, ejecuta una nueva elección Bully, se convierte en coordinador y continúa consumiendo eventos de RabbitMQ.

Esta prueba **no detiene ni reinicia MongoDB ni RabbitMQ**. No se deben ejecutar `docker compose down`, `docker compose stop`, `docker restart sd-mongod` ni `docker restart sd-rabbitmq`.

El contenedor detenido será únicamente:

```bash
sudo docker stop sd-nodo
```

El contenedor se recuperará únicamente con:

```bash
sudo docker start sd-nodo
```

## 2. Topología e IPs

| VM | Usuario y dirección | Nodo | Servicios esperados |
|---|---|---:|---|
| VM1 | `node1@100.110.214.118` | 1 | `sd-mongod`, `sd-nodo` |
| VM2 | `node2@100.124.47.95` | 2 | `sd-mongod`, `sd-nodo` |
| VM3 | `node3@100.88.34.28` | 3 | `sd-mongod`, `sd-rabbitmq`, `sd-mongo-init`, `sd-nodo` |

Parámetros relevantes:

- gRPC y heartbeats entre nodos: puerto `5000`.
- MongoDB: puerto `27017`.
- RabbitMQ AMQP: puerto `5672`.
- RabbitMQ Management: puerto `15672`.
- Replica Set de MongoDB: `rs-grupo`.
- Coordinador inicial: nodo 3.
- Coordinador esperado durante la falla: nodo 2.
- `TIMEOUT_MS`: `3000` ms.
- `HEARTBEAT_MS`: `1000` ms.

Todos los servicios usan `network_mode: host`, por lo que los puertos pertenecen directamente a cada VM y se accede a ellos mediante las IP de Tailscale.

## 3. Preparación

### 3.1 Conectarse por SSH

Abrir una sesión SSH para cada VM:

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
cd ~/SD_Taller2_Integracion_Mensajeria_Transacciones
```

No se debe ejecutar la prueba desde una VM distinta con un `.env` equivocado. Cada VM debe tener su propio archivo `.env`, copiado desde `.env.vm1`, `.env.vm2` o `.env.vm3` respectivamente.

### 3.2 Verificar Tailscale

En cada VM:

```bash
tailscale status
```

La salida debe mostrar los tres dispositivos activos. Verificar además la dirección local:

```bash
tailscale ip -4
```

Desde cada VM, probar el acceso Tailscale a las otras dos:

```bash
tailscale ping 100.110.214.118
tailscale ping 100.124.47.95
tailscale ping 100.88.34.28
```

La VM desde la que se ejecuta el comando debe excluirse de la interpretación si la prueba local no aplica. Registrar cualquier pérdida, timeout o latencia anormal antes de continuar.

### 3.3 Verificar Docker y Docker Compose

En cada VM:

```bash
docker --version
sudo docker compose version
sudo systemctl is-active docker
```

Resultado esperado:

- Docker está instalado.
- Docker Compose responde con su versión.
- El servicio Docker muestra `active`.

Si Docker no está activo, no iniciar la prueba hasta corregir el entorno:

```bash
sudo systemctl status docker --no-pager
```

## 4. Verificación de contenedores antes de la falla

En cada VM:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

También revisar el estado de Compose desde la raíz del repositorio:

```bash
sudo docker compose ps
```

El estado inicial esperado es:

- VM1: `sd-mongod` y `sd-nodo` activos.
- VM2: `sd-mongod` y `sd-nodo` activos.
- VM3: `sd-mongod`, `sd-rabbitmq` y `sd-nodo` activos.
- `sd-mongo-init` puede aparecer como `exited (0)` después de inicializar correctamente el Replica Set. Esto es normal porque es un inicializador de ejecución única.

Confirmar que el contenedor Go corresponde al nodo de la VM:

```bash
sudo docker inspect sd-nodo --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -E 'NODE_ID|NODE_HOST|PEERS|RABBITMQ_URL'
```

La salida debe mostrar:

- VM1: `NODE_ID=1` y `NODE_HOST=100.110.214.118`.
- VM2: `NODE_ID=2` y `NODE_HOST=100.124.47.95`.
- VM3: `NODE_ID=3` y `NODE_HOST=100.88.34.28`.

En VM1 y VM2, `RABBITMQ_URL` debe apuntar a `100.88.34.28:5672`. En VM3, el servicio `nodo3` usa RabbitMQ local en `localhost:5672`.

## 5. Verificar conectividad entre nodos

Desde cada VM, comprobar los puertos gRPC y MongoDB de las tres direcciones:

```bash
for ip in 100.110.214.118 100.124.47.95 100.88.34.28; do
  echo "==> $ip"
  timeout 5 bash -c "</dev/tcp/$ip/5000" && echo "gRPC 5000: OK" || echo "gRPC 5000: ERROR"
  timeout 5 bash -c "</dev/tcp/$ip/27017" && echo "MongoDB 27017: OK" || echo "MongoDB 27017: ERROR"
done
```

Desde VM1 y VM2, verificar RabbitMQ en VM3:

```bash
timeout 5 bash -c '</dev/tcp/100.88.34.28/5672' && echo 'RabbitMQ AMQP 5672: OK' || echo 'RabbitMQ AMQP 5672: ERROR'
```

Si `nc` está instalado, también puede utilizarse:

```bash
nc -zv 100.88.34.28 5672
nc -zv 100.88.34.28 15672
```

No continuar si los nodos no tienen conectividad normal antes de la falla.

## 6. Verificar el Replica Set de MongoDB

Desde VM2, VM1 o VM3, mientras `sd-mongod` esté activo:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name, stateStr:m.stateStr, health:m.health}))"
```

Resultado esperado:

- Tres miembros del Replica Set `rs-grupo`.
- Estado `PRIMARY` en uno de ellos.
- Los demás miembros en estado `SECONDARY`.
- `health: 1` para los tres miembros.

Confirmar el nombre y el estado del Replica Set:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "({set: rs.status().set, ok: rs.status().ok, members: rs.status().members.length})"
```

Debe mostrar `set: 'rs-grupo'`, `ok: 1` y tres miembros.

Consultar el inventario de nodos:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

Consultar la elección persistida:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

Antes de la falla se espera encontrar los tres nodos registrados como `ONLINE` y `node_3` como coordinador activo. Guardar ambas salidas como evidencia.

## 7. Verificar RabbitMQ, colas y consumidores

En VM3, sin detener el contenedor:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
```

Resultado esperado:

```text
Ping succeeded
```

Consultar las colas y la cantidad de consumidores:

```bash
sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers
```

Consultar los consumidores conectados:

```bash
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

Las colas esperadas por la aplicación son:

- `metrics`
- `allocations`
- `failover`

El nombre exacto de las colas debe tomarse de la salida de RabbitMQ, porque pueden no aparecer hasta que la aplicación las declare. Registrar la salida inicial y confirmar que RabbitMQ permanece activo durante toda la prueba:

```bash
sudo docker inspect sd-rabbitmq --format '{{.State.Status}} {{.State.Health.Status}}'
```

El estado esperado es `running healthy`.

## 8. Registrar el estado inicial

Antes de detener VM3, guardar la hora y las salidas de diagnóstico. Por ejemplo, en cada VM:

```bash
mkdir -p pruebas/evidencias/caida-coordinador/antes
{
  echo "===== FECHA UTC ====="
  date -u
  echo "===== HOST ====="
  hostname
  echo "===== TAILSCALE ====="
  tailscale status
  echo "===== DOCKER ====="
  sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
  echo "===== COMPOSE ====="
  sudo docker compose ps
  echo "===== LOG SD-NODO ====="
  sudo docker logs --timestamps --tail=100 sd-nodo
} | tee "pruebas/evidencias/caida-coordinador/antes/$(hostname).log"
```

En VM2 o VM3, guardar además el estado de MongoDB:

```bash
{
  echo "===== RS STATUS ====="
  sudo docker exec sd-mongod mongosh --quiet --eval \
    "rs.status().members.map(m => m.name + ' -> ' + m.stateStr + ' health=' + m.health)"
  echo "===== CLUSTER METADATA ====="
  sudo docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
  echo "===== NODES ====="
  sudo docker exec sd-mongod mongosh inventory --quiet --eval \
    "db.nodes.find().sort({_id:1}).pretty()"
} | tee "pruebas/evidencias/caida-coordinador/antes/$(hostname)-mongo.log"
```

En VM3, guardar el estado de RabbitMQ:

```bash
{
  echo "===== RABBITMQ HEALTH ====="
  sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
  echo "===== QUEUES ====="
  sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers
  echo "===== CONSUMERS ====="
  sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
} | tee "pruebas/evidencias/caida-coordinador/antes/rabbitmq.log"
```

## 9. Iniciar la observación de logs

Antes de inyectar la falla, abrir una terminal para VM1 y otra para VM2:

```bash
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 \
  'sudo docker logs -f --timestamps sd-nodo' | tee durante-node1.log
```

```bash
ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 \
  'sudo docker logs -f --timestamps sd-nodo' | tee durante-node2.log
```

En una tercera terminal, observar VM3:

```bash
ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 \
  'sudo docker logs -f --timestamps sd-nodo' | tee durante-node3.log
```

Registrar la hora exacta de la caída en UTC:

```bash
date -u
```

## 10. Ejecutar la caída controlada del coordinador

En la sesión SSH de VM3, detener únicamente el contenedor del proceso Go:

```bash
sudo docker stop sd-nodo
```

Verificar inmediatamente que solo se detuvo `sd-nodo`:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

En VM3 deben continuar activos:

- `sd-mongod`.
- `sd-rabbitmq`.

No ejecutar `docker compose down`, porque esa operación detendría servicios adicionales del perfil `nodo3`.

Confirmar que RabbitMQ sigue disponible:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
```

Confirmar que MongoDB sigue disponible:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval "db.adminCommand('ping').ok"
```

## 11. Detectar el heartbeat fallido y verificar la elección Bully

En VM1 y VM2, mantener abiertos los logs:

```bash
sudo docker logs -f --timestamps sd-nodo
```

El comportamiento esperado es:

1. VM1 y VM2 dejan de recibir respuestas de heartbeat de VM3.
2. Después de aproximadamente `TIMEOUT_MS`, el fallo de heartbeat se registra como timeout o nodo no disponible.
3. El nodo 2 inicia el algoritmo Bully.
4. El nodo 2 contacta o intenta contactar a los nodos con ID superior.
5. Al no responder el nodo 3, VM2 se proclama nuevo coordinador.
6. VM2 registra o anuncia el nuevo coordinador y continúa operando.

El tiempo de detección esperado es aproximadamente tres segundos, más el tiempo de elección y propagación. Registrar las marcas de tiempo de:

- Último heartbeat exitoso de VM3.
- Primer timeout detectado.
- Inicio de la elección.
- Anuncio de `node_2` como coordinador.

No se debe exigir un texto literal si el formato de log cambia. La evidencia debe demostrar la secuencia timeout → elección → nuevo coordinador.

## 12. Confirmar que VM2 es el nuevo coordinador

Desde VM2, consultar el estado persistido en MongoDB local:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

Resultado esperado durante la falla:

- `active_coordinator` es `node_2`.
- El nodo 2 aparece con rol `COORDINATOR`.
- El nodo 1 continúa disponible como follower.
- El nodo 3 deja de responder y puede aparecer temporalmente como `ONLINE` o `COORDINATOR` hasta que el barrido de liveness actualice su estado. Esa ventana debe registrarse, no interpretarse automáticamente como error.

Repetir la consulta después de unos segundos para confirmar que el estado converge:

```bash
sleep 5
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

Verificar que VM2 sigue escuchando gRPC:

```bash
ss -ltnp | grep ':5000'
```

## 13. Confirmar que VM2 consume RabbitMQ

RabbitMQ permanece en VM3, aunque el proceso Go de VM3 esté detenido. Desde VM3, revisar que el broker continúa saludable:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

La salida debe mostrar consumidores asociados al proceso de VM2 en las colas que la aplicación utiliza. Comparar la salida con el estado inicial y registrar:

- Nombre de la cola.
- Cantidad de consumidores antes de la falla.
- Cantidad de consumidores durante la falla.
- Mensajes listos y no confirmados.
- Identificador o conexión correspondiente a VM2, si RabbitMQ lo muestra.

Desde VM2, revisar los logs buscando la conexión o consumo del broker:

```bash
sudo docker logs --since 2m --timestamps sd-nodo
```

El resultado esperado es que VM2 continúe conectado a RabbitMQ en `100.88.34.28:5672` y consuma eventos después de convertirse en coordinador. No es necesario ni permitido reiniciar RabbitMQ para obtener este resultado.

## 14. Estado de MongoDB y RabbitMQ durante la falla

Mientras VM3 está sin `sd-nodo`, verificar que MongoDB y RabbitMQ siguen activos:

En VM3:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => m.name + ' -> ' + m.stateStr + ' health=' + m.health)"
sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
```

En VM2:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

Criterios durante la falla:

- `sd-mongod` no se detiene en ninguna VM.
- El Replica Set conserva sus tres miembros y salud normal.
- `sd-rabbitmq` continúa en estado `healthy`.
- Las colas permanecen declaradas.
- VM2 aparece como consumidor activo.
- El coordinador activo en la metadata pasa a `node_2`.

Guardar una captura o salida de estos comandos en la carpeta `durante`.

## 15. Recuperar VM3

Después de documentar el failover, volver a la sesión SSH de VM3 y arrancar solamente el proceso Go:

```bash
sudo docker start sd-nodo
```

Confirmar el estado del contenedor:

```bash
sudo docker ps --filter name=sd-nodo
sudo docker inspect sd-nodo --format '{{.State.Status}} restart={{.RestartCount}}'
```

Consultar los logs de recuperación:

```bash
sudo docker logs --since 2m --timestamps sd-nodo
```

También se puede seguir el log en tiempo real:

```bash
sudo docker logs -f --timestamps sd-nodo
```

El nodo 3 debe volver a conectarse a MongoDB, a RabbitMQ local y a sus peers. Al tener el ID más alto, el comportamiento esperado del algoritmo Bully es que pueda iniciar una nueva elección al regresar y recuperar el rol de coordinador. Registrar este comportamiento, incluido el tiempo de convergencia.

No reiniciar `sd-mongod` ni `sd-rabbitmq` como parte de la recuperación.

## 16. Verificación final

Esperar unos segundos después de iniciar VM3 y ejecutar en las tres VMs:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
sudo docker compose ps
```

El resultado final esperado es:

- VM1: `sd-mongod` y `sd-nodo` activos.
- VM2: `sd-mongod` y `sd-nodo` activos.
- VM3: `sd-mongod`, `sd-rabbitmq` y `sd-nodo` activos.
- `sd-mongo-init` puede permanecer finalizado con código 0.

Verificar el Replica Set:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => m.name + ' -> ' + m.stateStr + ' health=' + m.health)"
```

Verificar los nodos registrados:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

Verificar el coordinador final:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.cluster_metadata.findOne({_id:'cluster_metadata'})"
```

Verificar RabbitMQ:

```bash
sudo docker exec sd-rabbitmq rabbitmq-diagnostics ping
sudo docker exec sd-rabbitmq rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers
sudo docker exec sd-rabbitmq rabbitmqctl list_consumers
```

Finalmente, recopilar los logs recientes:

```bash
sudo docker logs --since 15m --timestamps sd-nodo
```

Repetir el comando en VM1, VM2 y VM3 y guardar los archivos como `nodo1.log`, `nodo2.log` y `nodo3.log`.

## 17. Evidencias que deben guardarse

Crear una carpeta de evidencia fuera del flujo operativo de la prueba:

```bash
mkdir -p pruebas/evidencias/caida-coordinador/{antes,durante,despues}
```

Guardar como mínimo:

### Antes

- Salida de `tailscale status` en las tres VMs.
- Versiones de Docker y Docker Compose.
- `docker ps` y `docker compose ps` de cada VM.
- Conectividad a puertos `5000`, `27017` y `5672`.
- Estado inicial de `rs.status()`.
- Estado inicial de `db.nodes`.
- Estado inicial de `cluster_metadata`.
- Estado de RabbitMQ, colas y consumidores.
- Logs recientes de los tres `sd-nodo`.

### Durante

- Hora exacta de `sudo docker stop sd-nodo` en VM3.
- Evidencia de que `sd-mongod` y `sd-rabbitmq` permanecieron activos.
- Logs de VM1 y VM2 con el timeout del heartbeat.
- Logs de VM2 con el inicio y resultado de la elección Bully.
- Estado de `cluster_metadata` con `node_2` como coordinador.
- Estado de `db.nodes` durante la falla.
- Colas y consumidores de RabbitMQ.
- Evidencia de que VM2 continúa consumiendo.

### Después

- Hora exacta de `sudo docker start sd-nodo`.
- Estado de los contenedores en las tres VMs.
- Logs de recuperación de VM3.
- Estado final del Replica Set.
- Estado final de `db.nodes` y `cluster_metadata`.
- Estado final de RabbitMQ, colas y consumidores.
- Logs finales de los tres nodos.

Para guardar logs remotos desde una máquina Linux de control:

```bash
mkdir -p pruebas/evidencias/caida-coordinador/despues
ssh -i ~/.ssh/id_ed25519_vm node1@100.110.214.118 \
  'sudo docker logs --since 15m --timestamps sd-nodo' \
  > pruebas/evidencias/caida-coordinador/despues/nodo1.log

ssh -i ~/.ssh/id_ed25519_vm node2@100.124.47.95 \
  'sudo docker logs --since 15m --timestamps sd-nodo' \
  > pruebas/evidencias/caida-coordinador/despues/nodo2.log

ssh -i ~/.ssh/id_ed25519_vm node3@100.88.34.28 \
  'sudo docker logs --since 15m --timestamps sd-nodo' \
  > pruebas/evidencias/caida-coordinador/despues/nodo3.log
```

## 18. Criterios de éxito

La prueba se considera exitosa si se cumplen todos estos criterios:

1. Las tres VMs son accesibles por SSH mediante sus IP de Tailscale.
2. Tailscale muestra conectividad entre los tres nodos.
3. Docker y Docker Compose funcionan en las tres VMs.
4. Antes de la falla, los tres procesos `sd-nodo` están activos.
5. Antes de la falla, `node_3` es el coordinador.
6. La detención de VM3 afecta únicamente a `sd-nodo`.
7. `sd-mongod` continúa activo en VM3 durante toda la prueba.
8. `sd-rabbitmq` continúa activo y saludable durante toda la prueba.
9. VM1 y VM2 detectan la ausencia de heartbeats de VM3.
10. VM2 inicia y gana la elección Bully frente a VM1.
11. `cluster_metadata.active_coordinator` cambia a `node_2`.
12. VM2 continúa conectado a RabbitMQ y aparece como consumidor.
13. El Replica Set permanece disponible con sus tres miembros y con salud válida.
14. VM3 se recupera mediante `docker start sd-nodo`, sin reiniciar MongoDB ni RabbitMQ.
15. Los tres nodos vuelven a estar activos y sus logs muestran la recuperación.
16. El estado final del coordinador coincide con el comportamiento esperado del algoritmo Bully y queda registrado junto con la hora de convergencia.

## 19. Precauciones

- No borrar el contenedor `sd-nodo` con `docker rm`.
- No usar `docker compose down` ni `docker compose down -v`.
- No detener `sd-mongod`, `sd-rabbitmq` ni borrar sus volúmenes.
- No ejecutar los scripts de partición `aislar.sh` o `reconectar.sh` en esta prueba. Esos scripts corresponden a una prueba diferente de aislamiento de red.
- No eliminar archivos de bloqueo de `dpkg` ni ejecutar actualizaciones del sistema durante la prueba.
- Si MongoDB o RabbitMQ ya presentan errores en la verificación inicial, detener la prueba y corregir el entorno antes de inyectar la falla.
