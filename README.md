# Proyecto de Sistemas Distribuidos

## Levantar el sistema

El archivo [`docker-compose.yml`](./docker-compose.yml) define tres instancias
de cada módulo y tres balanceadores NGINX:

- **NGINX A** es el único punto de entrada de los módulos y publica
  `127.0.0.1:8080`; distribuye hacia A1–A3 en `8080`.
- **NGINX B** distribuye internamente en el puerto `5000` hacia B1–B3.
- **NGINX C** distribuye internamente en el puerto `6001` hacia C1–C3.
- B conserva el acceso a PostgreSQL; C conserva el acceso a MongoDB.

Desde la raíz del repositorio, crea `.env` si todavía no existe y levanta el
stack:

```bash
cp .env.example .env
docker compose up -d --build
docker compose ps
```

En Windows PowerShell, el primer comando puede reemplazarse por
`Copy-Item .env.example .env`. El `.env` configura PostgreSQL y no debe
subirse al repositorio. La publicación preexistente de los puertos de las
bases se conserva; entre los módulos de aplicación, solamente NGINX A se
publica en el host. Ningún puerto de A1–A3, B1–B3, C1–C3, NGINX B o NGINX C se
publica.

Para comprobar estado y logs:

```bash
docker compose ps
docker compose logs -f nginx-a nginx-b nginx-c
```

Para detener los servicios sin borrar datos:

```bash
docker compose down
```

Este comando conserva los volúmenes `pg-data` y `mongo-data`. No uses
`docker compose down -v` si deseas conservarlos.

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
que Docker las marque saludables y se actualice DNS (hasta 5 segundos), deben
volver a aparecer en las respuestas.

```bash
docker compose stop modulo-a1 modulo-b1 modulo-c1
docker compose ps
# Ejecutar nuevamente los tres bucles de /health
docker compose start modulo-a1 modulo-b1 modulo-c1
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
accesibles entre sí mediante la red interna de Docker. MongoDB sí publica el
puerto `27017` para facilitar inspecciones locales, pero tampoco es necesario
para probar el flujo desde Postman.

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

## Alta disponibilidad de PostgreSQL 17

El Compose configura tres nodos PostgreSQL administrados por Patroni, tres
miembros etcd y dos HAProxy. Patroni coordina un primario y dos réplicas con
streaming replication; HAProxy consulta `/primary` y solo envía conexiones al
primario vigente. B se conecta al alias interno `postgres-proxy:5432`. No se
publican directamente los puertos de los nodos PostgreSQL.

Arranca la arquitectura nueva sin activar el servicio legado:

```bash
docker compose up -d --build
docker compose ps
docker compose exec -T patroni1 patronictl -c /etc/patroni.yml list
docker compose exec -T etcd1 etcdctl endpoint health --cluster
```

El clúster usa replicación síncrona estricta con un standby síncrono y
`synchronous_commit=on`. Los commits confirmados esperan a que el standby
síncrono confirme su escritura en disco. Esto prioriza la integridad frente a
la disponibilidad: si no queda un standby síncrono elegible, las escrituras
se bloquean. La replicación asíncrona reduce esa espera y permite escribir con
mayor disponibilidad, pero puede perder transacciones confirmadas recientemente
si el primario falla antes de que la réplica reciba el WAL. La política se
administra en la configuración dinámica de Patroni (DCS); cambiar solo
`bootstrap.dcs` en `patroni.yml` no modifica un clúster ya inicializado.
Para priorizar disponibilidad y aceptar la posible pérdida de WAL aún no
replicado, se puede cambiar explícitamente el clúster en ejecución a modo
asíncrono:

```bash
docker compose exec patroni1 patronictl -c /etc/patroni.yml edit-config \
  distributed-postgres --set synchronous_mode=false \
  --set synchronous_mode_strict=false --force
```

Revisa el resultado con `patronictl list` y `patronictl show-config` antes de
reanudar escrituras. Para volver a priorizar integridad, establece
`synchronous_mode=true`, `synchronous_mode_strict=true` y
`synchronous_node_count=1` en la configuración dinámica; no edites solo el
archivo de bootstrap.

El servicio legado `db-relacional` está en el perfil `legacy-migration` y
conserva el volumen original `pg-data`. No se monta ese volumen en Patroni.
Antes de migrar, deja de aceptar tráfico y crea un respaldo fuera del
repositorio. El primer respaldo se puede tomar mientras la base sigue activa:

```bash
scripts/backup-postgres.sh /ruta-segura/transacciones-pre-migracion.dump
scripts/verify-postgres-backup.sh /ruta-segura/transacciones-pre-migracion.dump
```

El segundo comando restaura el dump en una instancia PostgreSQL 17 temporal y
muestra los conteos de `transacciones`, `pedidos` y `seguimiento`. El primer
comando también guarda un checksum SHA-256 `.sha256`; ambos comandos lo
verifican. Conserva los dos archivos fuera del repositorio. Para el respaldo
final, detén el ingreso de nuevas solicitudes y todas las instancias antiguas
de A/B que aún puedan escribir en la base. Luego:

```bash
scripts/backup-postgres.sh /ruta-segura/transacciones-final.dump
scripts/verify-postgres-backup.sh /ruta-segura/transacciones-final.dump
docker compose --profile legacy-migration stop db-relacional
MIGRATION_MAINTENANCE=1 scripts/restore-postgres-patroni.sh \
  /ruta-segura/transacciones-final.dump transacciones
docker compose up -d --build
docker compose ps
docker compose exec -T patroni1 patronictl -c /etc/patroni.yml list
```

La restauración se niega a continuar si falta el respaldo, la base destino ya
existe, el servicio legado sigue corriendo o el clúster no tiene un primario y
dos réplicas en streaming. Usa una base destino vacía; no borres tablas ni
volúmenes para forzar la migración. Después valida `/api/salud`, crea y consulta
una transacción y compara los conteos. Conserva `pg-data` y los dos respaldos
hasta cerrar la ventana de rollback. Si ya hubo escrituras en Patroni, volver
a arrancar PostgreSQL legado por sí solo perdería esas escrituras; primero se
debe planificar su reconciliación.

El failover de prueba genera solicitudes nuevas de prueba (no las reintenta
automáticamente) mientras detiene el primario actual, mide cuándo la nueva
conexión de escritura por HAProxy vuelve a funcionar y reinicia el nodo
anterior. Ejecútalo en una ventana sin otras escrituras para que la comparación
de conteos sea concluyente:

```bash
scripts/test-postgres-failover.sh
docker compose exec -T patroni1 patronictl -c /etc/patroni.yml list
```

Durante el cambio de primario, conexiones existentes pueden interrumpirse.
Módulo B reintenta la apertura de conexión durante un máximo aproximado de
25 segundos y usa `pool_pre_ping` para descartar conexiones obsoletas; no
repite operaciones SQL ni transacciones cuyo resultado sea incierto. Una
operación que ya estaba en curso cuando se perdió el primario puede devolver
`503` aunque la nueva conexión se recupere dentro de esa ventana; el gateway A
puede exponerlo como `502`. El script informa los estados de las solicitudes y
compara el delta de filas con las respuestas exitosas. No reenvíes ciegamente
una solicitud de escritura sin comprobar si se confirmó.

Los tres miembros etcd y los tres nodos PostgreSQL tienen volúmenes separados,
pero se ejecutan en el mismo host/daemon Docker. Perder ese host sigue siendo
un punto único de falla. etcd requiere dos de sus tres miembros para mantener
el quórum. Las dos instancias HAProxy evitan un único contenedor proxy, pero
no solucionan la pérdida del host; NGINX y MongoDB tampoco forman clústeres de
alta disponibilidad en esta etapa.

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

- `distributed-network`: módulos A, B y C, NGINX, MongoDB y el alias interno
  `postgres-proxy`.
- `patroni-dcs-net`: comunicación privada de los nodos Patroni con etcd.
- `patroni-postgres-net`: replicación PostgreSQL y conexión a HAProxy.
- `db-relacional-admin-net`: administración de PostgreSQL; no se publica
  directamente ningún nodo Patroni.
- `db-relacional-net`: red conservada para el servicio PostgreSQL legado.

Los puertos `expose` son internos. NGINX A publica `127.0.0.1:8080`; B y C de
aplicación y sus balanceadores son internos. HAProxy publica puertos locales
dinámicos en `127.0.0.1` para administración opcional; consulta el puerto con
`docker compose port haproxy-postgres1 5432`. El PostgreSQL legado también
conserva su publicación dinámica cuando se activa su perfil. MongoDB conserva
su publicación existente en `27017`. `depends_on` espera los estados
saludables iniciales; los `healthcheck` de Docker no son health checks activos
de upstream en NGINX.

### Comunicación y sockets

Los servicios se comunican mediante HTTP sobre TCP usando los nombres DNS y
puertos internos (`nginx-b:5000`, `nginx-c:6001`). El “socket” es el extremo
de esa conexión TCP; no se está usando el `docker.sock` del host. Montar
`/var/run/docker.sock` no es necesario para este proyecto y daría permisos muy
amplios al contenedor.

Los volúmenes `pg-data`, `patroni1-data`–`patroni3-data`,
`etcd1-data`–`etcd3-data` y `mongo-data` mantienen sus respectivos datos
aunque se recreen los contenedores. `docker compose down -v` elimina también
esos volúmenes y, por tanto, los datos.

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

MongoDB publica `27017`, por lo que se puede usar MongoDB Compass u otra
interfaz compatible desde el host con:

```text
mongodb://localhost:27017
```

Selecciona la base `auditoria_db` y la colección
`historial_transacciones`. También se puede consultar desde el contenedor con
`mongosh`; no es obligatorio instalar un administrador adicional para que el
sistema funcione, pero Compass es la opción gráfica equivalente a pgAdmin.




endpoint para le get para solicitar datos del mongo db
