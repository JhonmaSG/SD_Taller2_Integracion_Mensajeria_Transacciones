# Sistema distribuido de gestión de recursos de borde

Proyecto de **Sistemas Distribuidos Modernos** para gestionar recursos de nodos de borde mediante coordinación distribuida, mensajería asíncrona y un inventario replicado.

La implementación utiliza Go, gRPC, RabbitMQ, MongoDB Replica Set, Docker Compose y Tailscale.

## Descripción

Cada nodo de borde reporta recursos como CPU, memoria y ancho de banda. Los nodos se comunican mediante gRPC, publican eventos en RabbitMQ y mantienen su estado en MongoDB.

Uno de los nodos asume dinámicamente el rol de coordinador mediante el algoritmo Bully. El coordinador consume eventos, coordina asignaciones y mantiene la metadata compartida. Los eventos utilizan relojes lógicos de Lamport para conservar el orden causal.

El sistema también incluye detección de fallos mediante heartbeats, replicación del inventario y compensación de operaciones mediante el patrón Saga.

## Alcance

El proyecto incluye:

- Tres nodos Go ejecutándose en máquinas virtuales Linux.
- Elección dinámica de coordinador.
- Comunicación síncrona mediante gRPC.
- Mensajería asíncrona mediante RabbitMQ.
- Inventario replicado con MongoDB Replica Set.
- Orden causal con relojes de Lamport.
- Gestión de conflictos mediante vectores de versión.
- Pruebas de caída de nodo y partición de red.
- Despliegue mediante Docker Compose.

El broker RabbitMQ se ejecuta en VM3. La configuración actual utiliza un broker único y no implementa fencing tokens para evitar split-brain durante una partición prolongada.

## Arquitectura

```text
                              ┌──────────────────────┐
                              │      RabbitMQ        │
                                          │      VM3 : 5672      │
                              └──────────┬───────────┘
                                         │ AMQP
                      ┌──────────────────┼─────────────────┐
                      │                  │                 │
                 ┌────▼────┐        ┌────▼────┐       ┌────▼─────┐
                 │  VM1     │       │  VM2    │       │  VM3     │
                 │ node_1   │◄─────►│ node_2  │◄─────►│ node_3   │
                 │ Go       │ gRPC  │ Go      │ gRPC  │ Go       │
                 │ MongoDB  │       │ MongoDB │       │ MongoDB  │
                 └──────────┘       └─────────┘       └────┬─────┘
                                                           │
                                                  ┌─────────▼───────────┐
                                                  │ MongoDB Replica Set │
                                                  │      rs-grupo       │
                                                  └─────────────────────┘
```

Los tres nodos ejecutan la misma aplicación Go. El coordinador es un rol dinámico, no un proceso separado.

## Componentes

| Componente | Tecnología | Función |
|---|---|---|
| Nodos de borde | Go | Reportan recursos, reciben órdenes y ejecutan operaciones |
| Comunicación | gRPC / Protobuf | Elección, heartbeats y operaciones entre nodos |
| Coordinación | Algoritmo Bully | Elige el coordinador disponible con mayor identificador |
| Reloj lógico | Lamport | Ordena eventos y operaciones distribuidas |
| Broker | RabbitMQ | Transporta eventos y desacopla productores y consumidores |
| Persistencia | MongoDB Replica Set | Replica inventario, metadata y estados |
| Despliegue | Docker Compose | Ejecuta los servicios en las VM |
| Red | Tailscale | Conecta las máquinas mediante una red privada |

## Topología

| VM | IP Tailscale | Nodo | Servicios |
|---|---|---|---|
| VM1 | `100.110.214.118` | `node_1` | `sd-mongod`, `sd-nodo` |
| VM2 | `100.124.47.95` | `node_2` | `sd-mongod`, `sd-nodo` |
| VM3 | `100.88.34.28` | `node_3` | `sd-mongod`, `sd-rabbitmq`, `mongo-init`, `sd-nodo` |

Estado inicial esperado:

```text
node_1 -> AGENT, ONLINE
node_2 -> AGENT, ONLINE
node_3 -> COORDINATOR, ONLINE
active_coordinator -> node_3
```

## Puertos

| Puerto | Uso |
|---:|---|
| `22` | SSH |
| `5000` | gRPC y heartbeats |
| `27017` | MongoDB |
| `5672` | RabbitMQ AMQP |
| `15672` | RabbitMQ Management |

Los contenedores utilizan `network_mode: host`, por lo que estos puertos pertenecen directamente a cada VM.

## Mensajería

RabbitMQ se ejecuta en VM3 y utiliza las colas:

```text
metrics
allocations
failover
```

El flujo general es:

1. Un nodo reporta sus recursos y publica un evento.
2. El coordinador consume el evento desde RabbitMQ.
3. El coordinador valida y ejecuta la asignación mediante gRPC.
4. El resultado se replica en MongoDB.
5. Si una etapa falla, la Saga ejecuta la compensación correspondiente.
6. El evento y la operación se registran con su información de Lamport.

## Base de datos

MongoDB utiliza el Replica Set:

```text
rs-grupo
```

Miembros:

```text
100.110.214.118:27017
100.124.47.95:27017
100.88.34.28:27017
```

El inventario se encuentra en la base `inventory`. La colección `nodes` almacena el estado y rol de cada nodo. El documento `cluster_metadata` registra el coordinador activo.

Consulta rápida del inventario:

```bash
sudo docker exec sd-mongod mongosh inventory --quiet --eval \
  "db.nodes.find().sort({_id:1}).pretty()"
```

Consulta del Replica Set:

```bash
sudo docker exec sd-mongod mongosh --quiet --eval \
  "rs.status().members.map(m => ({name:m.name,state:m.stateStr,health:m.health}))"
```

## Requisitos

- Ubuntu Server 26.04.1 LTS o Debian 13.
- Docker Engine y Docker Compose v2.
- Tailscale conectado entre las VM.
- SSH mediante clave pública.
- Go para desarrollo local.
- RabbitMQ y MongoDB ejecutándose mediante Docker.

## Ejecución

Clonar el repositorio en cada VM y configurar el nodo correspondiente. Después levantar el perfil de Docker asignado:

```bash
sudo docker compose --profile nodo1 up -d --build
sudo docker compose --profile nodo2 up -d --build
sudo docker compose --profile nodo3 up -d --build
```

También puede utilizarse:

```bash
bash scripts/levantar_vm.sh 1 --build -d
bash scripts/levantar_vm.sh 2 --build -d
bash scripts/levantar_vm.sh 3 --build -d
```

Verificar los contenedores:

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
```

No ejecutar `docker compose down -v`, porque puede eliminar los volúmenes de MongoDB y RabbitMQ.

## Pruebas de tolerancia a fallos

### Caída del coordinador

Detiene únicamente `sd-nodo` en VM3, valida la elección de `node_2` y recupera VM3:

```bash
bash scripts/demo/caida_nodo.sh 1_antes
bash scripts/demo/caida_nodo.sh 2_tumbar
bash scripts/demo/caida_nodo.sh 3_estado
bash scripts/demo/caida_nodo.sh 4_recuperar
bash scripts/demo/caida_nodo.sh 5_despues
```

### Partición de red

Aísla VM1 bloqueando gRPC y MongoDB, mantiene SSH y RabbitMQ, y valida la reconexión:

```bash
bash scripts/demo/particion_red.sh 1_antes
bash scripts/demo/particion_red.sh 2_aislar
bash scripts/demo/particion_red.sh 3_estado
bash scripts/demo/particion_red.sh 4_reconectar
bash scripts/demo/particion_red.sh 5_despues
```

Las evidencias se almacenan en:

```text
evidencias/demo/caida-nodo/
evidencias/demo/particion-red/
```

## Documentación relacionada

- [`docs/arquitectura.md`](docs/arquitectura.md)
- [`docs/consistencia.md`](docs/consistencia.md)
- [`docs/comandos.md`](docs/comandos.md)
- [`docs/decisiones/`](docs/decisiones/)
- [`infra/`](infra/)
- [`pruebas/caidaDeNodo.md`](pruebas/caidaDeNodo.md)
- [`pruebas/particionDeRed.md`](pruebas/particionDeRed.md)
- [`evidencias/demo/instruccionesScript.md`](evidencias/demo/instruccionesScript.md)
- [`scripts/`](scripts/)

## Licencias y seguridad

El proyecto utiliza bibliotecas libres documentadas en `go.mod` y `go.sum`. Las claves privadas SSH, credenciales y archivos de configuración sensibles no deben subirse al repositorio. Los servicios se acceden mediante la red privada de Tailscale y no deben exponerse directamente a Internet.
