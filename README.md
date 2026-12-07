# Proyecto de Sistemas Distribuidos

## Levantar el sistema

El archivo [`docker-compose.yml`](./docker-compose.yml) define tres instancias
de cada módulo y tres balanceadores NGINX:

- **NGINX A** es el único punto de entrada de los módulos y publica
  `127.0.0.1:8080`; distribuye hacia A1–A3 en `8080`.
- **NGINX B** distribuye internamente en el puerto `5000` hacia B1–B3.
- **NGINX C** distribuye internamente en el puerto `6001` hacia C1–C3.
- B conserva el acceso a PostgreSQL; C conserva el acceso a MongoDB.

PostgreSQL ya está migrado a un clúster Patroni de tres nodos con dos HAProxy.
El servicio legado se conserva detenido y aislado en el perfil
`legacy-migration`; el arranque normal no lo inicia. Si aún no existe `.env`,
créalo desde el ejemplo:

```bash
cp .env.example .env
```

En Windows PowerShell, el primer comando puede reemplazarse por
`Copy-Item .env.example .env`. El `.env` configura PostgreSQL y no debe
subirse al repositorio. Inicia el stack normal con:

```bash
docker compose up -d --build
```

Entre los módulos de aplicación, solamente NGINX A se publica en
`127.0.0.1:8080`. Ningún puerto de A1–A3, B1–B3, C1–C3, NGINX B, NGINX C ni
los nodos de base de datos se publica directamente en el host.

Para comprobar estado y logs:

```bash
docker compose ps
docker compose logs -f nginx-a nginx-b nginx-c
```

`docker compose down` detiene todo el stack, pero conserva los volúmenes.
Nunca uses `docker compose down -v`: eliminaría los datos persistentes.

## Balanceo, tolerancia a fallos y observabilidad

Los upstreams usan Round Robin (algoritmo predeterminado de NGINX). Cada
instancia tiene un nombre DNS explícito (`modulo-a1`, ..., `modulo-c3`) y
NGINX consulta el DNS embebido de Docker (`127.0.0.11`) cada 5 segundos. La
opción `resolve` actualiza las direcciones cuando se recrea un contenedor. Los
logs de acceso incluyen la IP y puerto del upstream (`upstream=<IP:puerto>`)
y el estado. Para identificar la instancia, compárala con el hostname
(`instance_id`) de `/health` y las IP actuales de los contenedores:

```bash
docker inspect -f '{{.Name}} {{range $networkName, $network := .NetworkSettings.Networks}}{{$networkName}}={{$network.IPAddress}} {{end}}' $(docker compose ps -q modulo-a1 modulo-a2 modulo-a3)
docker inspect -f '{{.Name}} {{range $networkName, $network := .NetworkSettings.Networks}}{{$networkName}}={{$network.IPAddress}} {{end}}' $(docker compose ps -q modulo-b1 modulo-b2 modulo-b3)
docker inspect -f '{{.Name}} {{range $networkName, $network := .NetworkSettings.Networks}}{{$networkName}}={{$network.IPAddress}} {{end}}' $(docker compose ps -q modulo-c1 modulo-c2 modulo-c3)
```

Los `healthcheck` de Docker se mantienen y verifican cada instancia y cada
balanceador para el estado del contenedor y el orden de arranque. NGINX Open
Source no incluye health checks activos de upstream. NGINX usa detección
pasiva (`max_fails=1`, `fail_timeout=10s`): una conexión fallida excluye
temporalmente esa instancia y, al vencer el intervalo, vuelve a probarla con
tráfico real. No se garantiza una transición instantánea según el `healthcheck`
de Docker.

Los proxies esperan hasta 3 segundos para conectar y 30 segundos al enviar o
leer. Tienen un único intento (`proxy_next_upstream_tries 1`) para no reenviar
una petición que podría haber sido procesada; no se habilita
`non_idempotent`, por lo que NGINX no reintenta automáticamente POST después
de enviarlo. Durante la detección pasiva, la primera petición que encuentre
una instancia caída puede fallar; las siguientes usarán instancias disponibles.

Los tres balanceadores son puntos únicos de falla: no tienen réplicas ni
failover propio.

### Comprobar Round Robin

Las instancias devuelven su hostname en `/health`. Ejecuta cada bucle y
confirma que aparecen los tres hostnames respectivos:

```bash
docker compose exec -T nginx-a sh -c 'for i in 1 2 3 4 5 6 7 8 9; do wget -qO- http://127.0.0.1:8080/health; echo; done'
docker compose exec -T nginx-b sh -c 'for i in 1 2 3 4 5 6 7 8 9; do wget -qO- http://127.0.0.1:5000/health; echo; done'
docker compose exec -T nginx-c sh -c 'for i in 1 2 3 4 5 6 7 8 9; do wget -qO- http://127.0.0.1:6001/health; echo; done'
```

El registro de cada balanceador permite verificar las direcciones upstream:

```bash
docker compose logs nginx-a nginx-b nginx-c
```

### Comprobar caída y recuperación de réplicas

Detén una instancia por módulo. Repite los bucles anteriores: después de que
NGINX observe el fallo, deben seguir respondiendo las otras dos instancias de
cada módulo. Luego inicia las réplicas y repite las solicitudes; después de
que Docker las marque saludables, espera hasta 15 segundos para cubrir la
resolución DNS (5 segundos) y `fail_timeout` (10 segundos). Usa un timeout de
cliente mayor a `proxy_connect_timeout` (3 segundos) para que NGINX alcance a
registrar la falla upstream.

```powershell
docker compose stop modulo-a1 modulo-b1 modulo-c1
docker compose ps
# Ejecutar nuevamente los tres bucles de /health
$replicas = docker compose ps --all -q modulo-a1 modulo-b1 modulo-c1
docker start $replicas
docker compose ps
# Esperar estado healthy y repetir los tres bucles
```

Los servicios se identifican individualmente en los logs y estados:

```bash
docker compose logs nginx-a nginx-b nginx-c
docker compose ps
```

### Comprobar rutas y persistencia

El gateway público sigue atendiendo las mismas rutas y métodos, ahora detrás
de NGINX A. Comprueba el flujo de escritura ya documentado (`POST
/api/transacciones` o `POST /api/pedidos`) y luego consulta los registros:

```bash
curl -i http://localhost:8080/api/salud
curl -i http://localhost:8080/api/pedidos
curl -i http://localhost:8080/api/auditoria
```

En PowerShell, `curl.exe` evita el alias de `Invoke-WebRequest`. No se
modificaron las bases ni sus volúmenes.

## MongoDB Replica Set (etapa actual)

MongoDB 7 usa `rs0` con tres contenedores y volúmenes independientes:
`mongodb1` (preferido como primario inicial), `mongodb2` y `mongodb3`. El
volumen existente `mongo-data` se conserva y se reutiliza para `mongodb1`;
`mongo2-data` y `mongo3-data` se crean para las réplicas nuevas. El bootstrap
inicializa el Replica Set, crea un usuario administrativo y un usuario de
aplicación con acceso limitado a `auditoria_db`, y espera un primario y dos
secundarios antes de iniciar C.

Las credenciales, la URI de aplicación y la clave interna del Replica Set se
generan una sola vez en volúmenes Docker privados; no se escriben en `.env`, el
repositorio ni los logs. La URI de C usa los tres nodos,
`replicaSet=rs0`, `retryWrites=true` y `w=majority`. MongoDB no publica puertos
al host y sólo se conecta a C por la red interna `mongodb-net`. La red no usa
TLS; no conectes contenedores no confiables a esa red.

### Corte seguro desde MongoDB standalone

Antes de cambiar el volumen, crea y verifica un respaldo lógico en una
ubicación segura fuera del repositorio. El despliegue pausa temporalmente las
escrituras externas mientras `mongo-data` cambia de standalone a Replica Set.
No borres volúmenes:

```powershell
docker exec db-nosql mongodump --db auditoria_db --archive=/tmp/mongo-pre-replicaset.archive.gz --gzip
docker cp db-nosql:/tmp/mongo-pre-replicaset.archive.gz C:\ruta-segura\mongo-pre-replicaset.archive.gz
docker exec db-nosql mongorestore --dryRun --gzip --archive=/tmp/mongo-pre-replicaset.archive.gz

docker compose stop nginx-a modulo-c1 modulo-c2 modulo-c3
docker stop db-nosql
docker compose up -d --build modulo-c1 modulo-c2 modulo-c3
$nginxA = docker compose ps --all -q nginx-a
docker start $nginxA
docker compose ps
```

La orden de Compose levanta únicamente C y sus dependencias Mongo; no migra ni
reinicia PostgreSQL. Conserva detenido el contenedor `db-nosql` hasta verificar
el Replica Set y no ejecutes `docker compose down -v`. Las auditorías existentes
se mantienen en `mongo-data`; no se restauran sobre el volumen en uso.
Después de verificar los tres miembros y conservar el respaldo, puedes retirar
sólo el contenedor standalone obsoleto con `docker rm db-nosql`; no agregues
`-v`, porque `mongo-data` ahora pertenece a `mongodb1`.

### Estado, réplica y conmutación

Consulta el estado autenticado del conjunto y cuenta las auditorías de cada
nodo sin publicar credenciales:

```powershell
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --eval "printjson(rs.status())"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --member mongodb1 --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --member mongodb2 --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --member mongodb3 --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
```

El helper no muestra las URIs ni contraseñas; `--member` conecta directamente a
un nodo para verificar que cada secondary recibió los datos. Ejecuta la prueba
reproducible desde PowerShell para generar escrituras concurrentes, medir TPS y
latencias p95/p99, detener al primario actual, verificar la elección, escribir
de nuevo mediante A y esperar la reincorporación del nodo:

```powershell
.\infra\mongodb\test-replica-set.ps1 -Iterations 12
```

La prueba limpia únicamente las transacciones y auditorías que ella creó. La
elección y la reconexión no implican cero errores durante la ventana de
transición; la escritura se comprueba después de que ya existe un nuevo
primario. NGINX no reintenta automáticamente POST. La recuperación de Saga ante
un fallo parcial y la caída de PostgreSQL no forman parte de esta prueba.

Los health checks de Docker verifican el estado local de los servicios, pero no
son health checks activos de upstream integrados en NGINX Open Source. NGINX
usa detección pasiva y puede devolver un error en la primera solicitud que
encuentre un miembro caído. MongoDB elige automáticamente un nuevo primario;
el driver Go descubre el cambio mediante la URI del Replica Set.

## Endpoint principal

### Crear un pedido

El gateway también permite registrar un pedido mediante el flujo completo
Módulo A → Módulo B → Módulo C:

```http
POST http://localhost:8080/api/pedidos
Content-Type: application/json
```

Ejemplo de cuerpo:

```json
{
  "cliente": "Juan Pérez",
  "direccion": "Av. Siempre Viva 123",
  "descripcion": "Paquete de documentos"
}
```

El pedido se persiste usando el servicio existente del Módulo B y se registra
en la auditoría del Módulo C con el evento `PEDIDO_CREADO`. La respuesta incluye
el identificador del pedido, su estado y la auditoría asociada.

### Consultar pedidos

```http
GET http://localhost:8080/api/pedidos
```

Módulo A reenvía esta solicitud a `GET /pedidos` del Módulo B y devuelve su
respuesta JSON sin asumir cómo se almacenan los datos. El contrato de respuesta
que debe implementar B es:

```json
{
  "pedidos": [
    {
      "pedido_id": "ped-001",
      "cliente": "Juan Pérez",
      "direccion": "Av. Siempre Viva 123",
      "descripcion": "Paquete de documentos",
      "estado": "pendiente"
    }
  ]
}
```

### Asignar repartidor

```http
POST http://localhost:8080/api/entregas/asignar
Content-Type: application/json
```

Body enviado por el cliente y reenviado sin transformación a B:

```json
{
  "pedido_id": "ped-001",
  "repartidor": "Carlos Gómez"
}
```

Módulo B debe implementar `POST /entregas/asignar` y responder, por ejemplo:

```json
{
  "pedido_id": "ped-001",
  "repartidor": "Carlos Gómez",
  "estado": "asignada"
}
```

Si B responde correctamente, A registra el evento `REPARTIDOR_ASIGNADO` en C
y devuelve la respuesta de B junto con la auditoría. A no guarda datos ni conoce
el esquema de PostgreSQL.

Para cambiar las rutas internas sin modificar A, se pueden configurar
`MODULO_B_PEDIDOS_URL`, `MODULO_B_ASIGNAR_URL`, `MODULO_B_ESTADO_URL` y
`MODULO_B_SEGUIMIENTO_URL`.

### Actualizar estado de entrega

```http
PATCH http://localhost:8080/api/entregas/{pedido_id}/estado
Content-Type: application/json
```

Body:

```json
{
  "estado": "en_camino"
}
```

Módulo A reenvía `PATCH /entregas/{pedido_id}/estado` a B. B debe devolver el
pedido actualizado, por ejemplo:

```json
{
  "pedido_id": "ped-001",
  "estado": "en_camino"
}
```

Luego A registra en C el evento `ESTADO_ENTREGA_ACTUALIZADO` y devuelve la
respuesta de B junto con la auditoría. Los estados sugeridos son `pendiente`,
`asignada`, `en_camino`, `entregada` y `cancelada`; B es responsable de
validar las transiciones.

### Consultar seguimiento

```http
GET http://localhost:8080/api/entregas/{pedido_id}
```

A reenvía la solicitud a `GET /pedidos/{pedido_id}/seguimiento` de B y devuelve
su respuesta JSON sin conocer cómo se almacena el historial. B puede responder:

```json
{
  "pedido_id": "ped-001",
  "estado_actual": "en_camino",
  "historial": [
    {
      "estado": "pendiente",
      "fecha": "2026-11-01T15:00:00Z"
    },
    {
      "estado": "en_camino",
      "fecha": "2026-11-01T15:10:00Z"
    }
  ]
}
```

### Transacciones

El gateway recibe transacciones mediante:

```http
POST http://localhost:8080/api/transacciones
Content-Type: application/json
```

Envía el cuerpo como JSON (en Postman, selecciona **Body → raw → JSON**). Si
falta el cuerpo o no es un objeto JSON, el gateway responde con `400`.

Ejemplo de cuerpo:

```json
{
  "monto": 100,
  "moneda": "ARS",
  "cuenta_origen": "001",
  "cuenta_destino": "002",
  "descripcion": "Transferencia de prueba"
}
```

## Flujo de una transacción

El cliente solo debe llamar al **Módulo A**, que funciona como puerta de
enlace:

1. Módulo A valida el JSON y envía la transacción a Módulo B.
2. Módulo B registra el estado y la fecha en PostgreSQL.
3. Módulo A envía el evento al Módulo C.
4. Módulo C registra la auditoría en MongoDB.
5. Módulo A devuelve al cliente la respuesta combinada.

Por eso Módulos B y C no necesitan estar publicados en `localhost`; son
accesibles mediante la red interna de Docker. MongoDB tampoco publica el
puerto `27017`; para inspecciones usa el servicio administrativo interno.

### Prueba rápida con Postman

Configura:

- Método: `POST`
- URL: `http://localhost:8080/api/transacciones`
- Header: `Content-Type: application/json`
- Body → raw → JSON:

```json
{
  "monto": 100,
  "moneda": "ARS",
  "cuenta_origen": "001",
  "cuenta_destino": "002",
  "descripcion": "Transferencia de prueba"
}
```

Una operación correcta devuelve `201` e incluye `transaccion` y `auditoria`.
El endpoint de salud de una instancia A puede consultarse de forma balanceada:

```bash
curl -i http://localhost:8080/health
```

La respuesta incluye `instance_id` para identificar cuál A atendió la petición.

## PostgreSQL 17 con Patroni

El clúster activo consta de `patroni1`, `patroni2` y `patroni3`, con tres
miembros etcd como DCS y dos HAProxy. HAProxy solo envía conexiones de escritura
al nodo cuyo endpoint Patroni `/primary` responde correctamente. Módulo B usa
el alias interno `postgres-proxy:5432`, compartido por los dos HAProxy.

La política activa es replicación síncrona estricta con un standby síncrono y
`synchronous_commit=on`. Un commit confirmado espera la escritura del standby;
esto protege los datos confirmados, pero puede bloquear escrituras si no queda
un standby síncrono disponible. Patroni administra esta política en su
configuración dinámica de etcd; cambiar solo `bootstrap.dcs` en
`infra/patroni/patroni.yml` no modifica un clúster ya inicializado.

Módulo B usa `pool_pre_ping` y reintenta únicamente la apertura de conexiones
durante aproximadamente 25 segundos. No reejecuta sentencias ni transacciones
con resultado incierto. Durante una elección pueden producirse errores `502` o
`503`; los POST no se reenvían automáticamente. Un cliente no debe repetir una
operación hasta comprobar si fue confirmada.

El corte desde `db-relacional` se completó con respaldo lógico verificado. Los
conteos migrados y replicados en los tres nodos fueron: 4 `transacciones`, 3
`pedidos` y 6 `seguimiento`. Se probó una creación y eliminación de transacción
a través del gateway. El volumen legado `pg-data` se conserva sin cambios; el
contenedor `db-relacional` está detenido bajo el perfil `legacy-migration` y no
debe arrancarse junto con Patroni. El respaldo final y su checksum se conservan
fuera del repositorio. Mantén ambos hasta cerrar la ventana de rollback.

Para comprobar estado y replicación:

```bash
docker exec "$(docker compose ps -q patroni1)" patronictl -c /etc/patroni.yml list
docker compose exec -T patroni1 psql -U postgres -d transacciones \
  -c "SELECT (SELECT count(*) FROM transacciones), (SELECT count(*) FROM pedidos), (SELECT count(*) FROM seguimiento);"
```

En Windows PowerShell, consulta el estado de Patroni así:

```powershell
$pg = docker compose ps -q patroni1
docker exec $pg patronictl -c /etc/patroni.yml list
```

La prueba de failover genera solicitudes POST y puede producir resultados
inciertos durante la elección; ejecútala en una ventana sin otro tráfico de
escritura y no reintentes manualmente las solicitudes que fallen:

```bash
scripts/test-postgres-failover.sh
```

La caída probada eligió `patroni3` después de detener `patroni1`; ambos HAProxy
volvieron a enrutar escrituras y el nodo anterior se reincorporó como réplica.
Se observaron desconexiones transitorias durante la elección, por lo que no se
garantiza cero errores HTTP. Esta arquitectura tolera fallas de contenedor, pero
los nodos PostgreSQL, etcd y HAProxy comparten el mismo host Docker: la caída
del host sigue siendo un punto único de falla.

## Verificación de persistencia y salud

El gateway expone endpoints para comprobar las bases sin conectarse directamente
desde Postman a los contenedores internos:

```http
GET http://localhost:8080/api/salud
```

Devuelve `200` solamente cuando PostgreSQL y MongoDB responden. Si alguna base
no está disponible devuelve `503`, indicando cuál dependencia falló.

Para comprobar los datos guardados:

```http
GET http://localhost:8080/api/pedidos
GET http://localhost:8080/api/auditoria
GET http://localhost:8080/api/entregas/{pedido_id}
```

`/api/pedidos` consulta PostgreSQL, `/api/auditoria` consulta la colección
`auditoria_db.historial_transacciones` de MongoDB y `/api/entregas/{pedido_id}`
consulta el historial del pedido en PostgreSQL. Ninguno devuelve datos de
memoria si la base correspondiente está caída.

Para eliminar una transacción/pedido y sus auditorías asociadas:

```http
DELETE http://localhost:8080/api/transacciones/{transaccion_id}
```

El gateway coordina `DELETE /transacciones/{transaccion_id}` en B y
`DELETE /auditoria?transaccion_id={transaccion_id}` en C. B elimina de
PostgreSQL y C elimina todos los registros de auditoría de MongoDB que tengan
ese identificador. Si la eliminación en C falla después de eliminar B, la
respuesta será `503` y avisará que puede haber datos pendientes de limpieza.
Los endpoints internos también pueden probarse dentro de la red:

```http
DELETE http://nginx-b:5000/transacciones/{transaccion_id}
DELETE http://nginx-c:6001/auditoria?transaccion_id={transaccion_id}
```

Cuando se crea una transacción o pedido, A primero solicita el registro a B y
después registra la auditoría en C. Si C falla, A solicita una compensación a B
mediante `DELETE /transacciones/{transaccion_id}`; la respuesta informa si esa
reversión pudo completarse. Esto implementa una transacción compensatoria
(patrón Saga), no una transacción ACID distribuida. Por eso se debe revisar
`/api/salud` y los logs si la respuesta indica que la compensación falló.

## Docker: conceptos importantes

### Servicios, DNS y redes

Compose crea redes virtuales para los servicios. Dentro de la red de aplicación,
los nombres `nginx-b` y `nginx-c` apuntan a los balanceadores internos; cada
NGINX resuelve por DNS los nombres individuales `modulo-a1`–`modulo-a3`,
`modulo-b1`–`modulo-b3` o `modulo-c1`–`modulo-c3`. No se debe usar `localhost`
entre contenedores, porque allí significa “este mismo contenedor”. El DNS
embebido de Docker y la opción NGINX `resolve` permiten actualizar las IP al
recrear las réplicas.

Este proyecto usa redes separadas para aplicación, bases y coordinación:

- `distributed-network`: módulos A, B y C, NGINX y el alias interno
  `postgres-proxy`.
- `mongodb-net`: miembros MongoDB, administración interna y Módulo C; es una
  red `internal` sin publicación de puertos.
- `patroni-dcs-net`: comunicación privada de los nodos Patroni con etcd.
- `patroni-postgres-net`: replicación PostgreSQL y conexión a HAProxy.
- `db-relacional-admin-net`: administración de PostgreSQL; no se publica
  directamente ningún nodo Patroni.
- `db-relacional-net`: red conservada para el servicio PostgreSQL legado.

Los puertos `expose` son internos. NGINX A publica `127.0.0.1:8080`; B y C de
aplicación y sus balanceadores son internos. HAProxy publica puertos locales
dinámicos en `127.0.0.1` para administración opcional; consulta el puerto con
`docker compose port haproxy-postgres1 5432`. La publicación local de
PostgreSQL se conserva para su etapa correspondiente; MongoDB no publica
`27017`. `depends_on` espera los estados
saludables iniciales; los `healthcheck` de Docker no son health checks activos
de upstream en NGINX.

### Comunicación y sockets

Los servicios se comunican mediante HTTP sobre TCP usando los nombres DNS y
puertos internos (`nginx-b:5000`, `nginx-c:6001`). El “socket” es el extremo
de esa conexión TCP; no se está usando el `docker.sock` del host. Montar
`/var/run/docker.sock` no es necesario para este proyecto y daría permisos muy
amplios al contenedor.

Los volúmenes PostgreSQL y etcd se conservan para la migración futura.
`mongo-data`, `mongo2-data`, `mongo3-data` y los volúmenes Docker privados de
credenciales/claves persisten aunque se recreen contenedores. `docker compose
down -v` elimina esos datos y no debe usarse.

## Visualizar las bases de datos

### PostgreSQL con pgAdmin

El acceso administrativo del host al clúster PostgreSQL usa un puerto local
dinámico de HAProxy ligado a `127.0.0.1`, no una conexión directa a un nodo:

1. Para pgAdmin en el host, consultar el puerto con
   `docker compose port haproxy-postgres1 5432` y conectarse a `127.0.0.1` en
   ese puerto, base `${DB_NAME}`, usuario `${DB_USER}` y contraseña
   `${DB_PASSWORD}`.
2. Para pgAdmin en un contenedor, conectarlo a `patroni-postgres-net` y usar
   `haproxy-postgres1:5432`.
3. El servicio legado solo se activa explícitamente con el perfil
   `legacy-migration`; no lo arranques como destino normal después del corte.

Una vez conectado, las tablas principales son `transacciones`, `pedidos` y
`seguimiento`.

### MongoDB

MongoDB no publica `27017` en el host. Consulta estado y datos usando el
servicio administrativo, que lee la URI root desde el volumen privado y no
imprime credenciales:

```powershell
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --eval "printjson(rs.status())"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
```




endpoint para le get para solicitar datos del mongo db
