# Proyecto de Sistemas Distribuidos

## Levantar el sistema

El archivo [`docker-compose.yml`](./docker-compose.yml) define tres instancias
de cada módulo y tres balanceadores NGINX:

- **NGINX A** es el único punto de entrada de los módulos y publica
  `127.0.0.1:8080`; distribuye hacia A1–A3 en `8080`.
- **Frontend NGINX** publica `127.0.0.1:8081` y sirve la interfaz existente;
  las solicitudes `/api` se envían a NGINX A.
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

Si existe el contenedor de MongoDB standalone legado `db-nosql`, asegúrate de
que esté detenido antes del arranque normal: `mongodb1` reutiliza su volumen
`mongo-data` y dos procesos MongoDB no pueden abrirlo simultáneamente. Puedes
comprobarlo con `docker ps -a`; si está ejecutándose, usa `docker stop db-nosql`.
No elimines el contenedor ni el volumen para resolver un conflicto de bloqueo.

`postgres-bootstrap` espera que Patroni y ambos HAProxy estén saludables. Si
`DB_NAME` todavía no existe, crea la base y aplica el esquema inicial y el
particionamiento RANGE antes de arrancar Módulo B. Si ya existe, no modifica su
esquema ni sus datos.

Entre los módulos de aplicación, solamente NGINX A se publica como gateway en
`127.0.0.1:8080`; la interfaz web se publica por separado en
`127.0.0.1:8081`. Ningún puerto de A1–A3, B1–B3, C1–C3, NGINX B, NGINX C ni
los nodos de base de datos se publica directamente en el host.

### Diagrama de arquitectura

```mermaid
flowchart LR
    Browser["Navegador"] --> Frontend["Frontend NGINX :8081"]
    Frontend --> NginxA["NGINX A :8080"]
    NginxA --> A1["Módulo A x3"]
    A1 --> NginxB["NGINX B"]
    A1 --> NginxC["NGINX C"]
    NginxB --> B1["Módulo B x3"]
    B1 --> HAProxy1["HAProxy PostgreSQL 1"]
    B1 --> HAProxy2["HAProxy PostgreSQL 2"]
    HAProxy1 --> PG["Patroni: PostgreSQL primario/réplicas x3"]
    HAProxy2 --> PG
    PG -. "DCS / elección" .-> Etcd["etcd x3"]
    NginxC --> C1["Módulo C x3"]
    C1 --> Hash["Partición lógica FNV-1a"]
    Hash --> RS0["MongoDB rs0: 3 miembros"]
    Hash --> RS1["MongoDB rs1: 3 miembros"]
    Monitor["Monitor"] --> DockerProxy["Proxy Docker de solo lectura"]
    Monitor --> PG
    Monitor --> NginxC
```

Compose segmenta las redes de aplicación, PostgreSQL, etcd y MongoDB. Las
réplicas de aplicación y de datos tienen contenedores/volúmenes separados; el
diagrama no implica distribución entre hosts. Los balanceadores NGINX, el
frontend, el monitor y el host Docker siguen siendo instancias/puntos únicos
de falla.

### Usar el frontend

Abre <http://localhost:8081> después de iniciar Compose. El panel conserva la
interfaz HTML/CSS/JavaScript existente y obtiene los datos por NGINX A:

- **Monitoreo:** consulta cada 15 segundos el estado de A/B/C, NGINX/HAProxy,
  miembros Patroni, primarios y réplicas MongoDB, eventos de contenedor,
  cambios de primario, errores y lag reportado por Patroni para las réplicas
  PostgreSQL; también puedes actualizar manualmente. El estado `streaming` de
  Patroni se muestra como una réplica disponible.
- **Pedidos:** crea pedidos y selecciónalos en la lista filtrable para consultar
  sus datos, progreso e historial cronológico en una ficha única. Desde ella
  puedes asignar o cambiar repartidor mientras siga pendiente/asignado, y
  actualizarlo a los estados permitidos por B. El reparto no se asigna
  automáticamente al crear el pedido. La eliminación de pedidos/transacciones
  existentes sigue disponible desde la ficha y el historial.
- La vista de pedidos es responsive; transacciones, ráfagas e historial de
  auditoría permanecen disponibles en el panel plegable. La cancelación se
  representa como interrumpida, nunca como una entrega completada.
- **Transacciones:** el panel separa el registro, la ráfaga y el historial en
  tarjetas responsive. Al registrar una transacción, el formulario se limpia
  para la siguiente operación. La ráfaga reutiliza esos datos, es secuencial y
  limitada a 1–50 envíos, con un intervalo configurable de 100–10000 ms; si
  ocurre un error no reintenta solicitudes cuyo resultado podría ser incierto.
- Las respuestas muestran los identificadores de instancia A/B/C cuando los
  servicios los entregan. Para registros antiguos, el nodo que los creó no se
  inventa ni se reconstruye si no está persistido.

El monitor consulta Docker mediante un proxy interno de solo lectura
(endpoints de contenedores y eventos; `POST` deshabilitado), consulta roles
PostgreSQL a través de la API REST interna de Patroni y obtiene la topología
MongoDB por el endpoint de estado del Módulo C. El proxy y el monitor no
publican puertos en el host; el navegador no recibe acceso al Docker Socket ni
credenciales. Módulo C consulta el estado de MongoDB con una cuenta separada
que solo tiene el rol `clusterMonitor`; sus URI se guardan en un volumen Docker
privado distinto de las credenciales de escritura de auditoría. Los eventos
Docker se consultan en una ventana reciente y los cambios de primario se
detectan mientras el monitor está activo.

Para comprobar estado y logs:

```bash
docker compose ps
docker compose logs -f nginx-a nginx-b nginx-c
```

`docker compose down` detiene todo el stack, pero conserva los volúmenes.
Nunca uses `docker compose down -v`: eliminaría los datos persistentes.

### Ejecutar pruebas de carga y failover

Ejecuta cada prueba en un entorno de pruebas, con el stack levantado y sin
tráfico de otros usuarios. Las pruebas de failover detienen o aíslan
temporalmente servicios; la carga y el failover crean datos de prueba. Los
logs y, cuando corresponda, los CSV quedan en `test-results/`, excluido de Git.

#### Preparar PowerShell

En Windows, abre PowerShell desde la raíz del repositorio y habilita scripts
solo para esa sesión (no cambia la política permanente del equipo):

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
```

Mantén esa misma terminal abierta para ejecutar las pruebas PowerShell de abajo.
Como alternativa, puedes lanzar un script en un proceso separado con
`powershell.exe -NoProfile -ExecutionPolicy Bypass -File <ruta-del-script>`.

#### Prueba de carga

La prueba envía POST de transacciones y GET de pedidos en dos etapas: con el
número de usuarios indicado y con el doble. Por ejemplo, con 3 usuarios y 10
solicitudes por usuario, espera 30 solicitudes en `baseline` y 60 en
`double-load` (72 escrituras POST en total si todas las solicitudes funcionan).
Genera un resumen CSV con solicitudes exitosas/fallidas, TPS y latencias p95/p99;
también captura CPU/memoria de los contenedores y conexiones activas de
PostgreSQL. Intenta borrar las transacciones de prueba que recibió como
respuesta:

```powershell
.\scripts\test-load.ps1 -Users 3 -RequestsPerUser 10
```

**Éxito:** las dos etapas terminan sin solicitudes fallidas y, si las 90
solicitudes completaron, el CSV refleja 30/30 y 60/60. Confirma también que la
salida indique que se limpiaron las 72 transacciones de prueba; si hay un aviso
de limpieza, revisa los IDs indicados. TPS y p95/p99 son mediciones, no tienen
un umbral fijo de aprobación en este script.

#### Failover de PostgreSQL

Esta prueba Bash detiene brevemente al primario actual mientras envía solicitudes
al gateway. En Windows, ejecútala desde Git Bash o WSL con Docker disponible;
desde la raíz del repositorio:

```bash
scripts/test-postgres-failover.sh
```

De forma predeterminada usa 2 workers con 6 solicitudes cada uno y espera hasta
90 segundos por la elección. Durante la promoción puede haber errores `502` o
`503`; un cliente no debe reintentar a ciegas una escritura cuyo resultado sea
incierto. Las solicitudes con respuesta exitosa sí deben devolver un ID de
transacción y sobrevivir al failover.

**Éxito:** el script termina con código de salida 0, informa un nuevo líder,
verifica que ambos HAProxy acepten escrituras y que la API vuelva a estar
saludable, y confirma que todas las transacciones reconocidas por HTTP sigan en
PostgreSQL (`missing=0`). Al final deben quedar exactamente un líder y dos
réplicas en streaming. Una solicitud que falla durante la ventana no implica
por sí sola que la prueba haya fallado; revisa el resultado HTTP y los conteos
de RPO y el cambio en el número de filas. Para que el ensayo sea concluyente,
debe haber al menos una solicitud 2xx; si todas fallan, considera el resultado
inconcluso aunque el script no reporte pérdida de datos. El script deja las
transacciones de este ensayo en la base: ejecútalo en un entorno de pruebas
aislado. El log se guarda como
`test-results/postgres-failover-<fecha>.log`.

#### Partición de red de PostgreSQL (opcional)

Esta prueba aísla al primario de la red de etcd por al menos 30 segundos y
requiere confirmación explícita. Puede pausar escrituras mientras Patroni vence
el lease. El script puede extender el aislamiento hasta 60 segundos adicionales
mientras verifica la elección y el enrutamiento; después vuelve a conectar el
nodo y comprueba la recuperación del clúster:

```powershell
.\scripts\test-postgres-network-partition.ps1 -ConfirmPrimaryNetworkPartition
```

**Éxito:** el script termina sin error y el log muestra que Patroni eligió un
nuevo primario, ambos HAProxy recuperaron rutas de escritura, el endpoint de
salud del gateway respondió y el nodo aislado volvió a formar un clúster con un
primario y dos réplicas en streaming. El log se guarda en `test-results/`.

#### Failover de MongoDB

```powershell
.\infra\mongodb\test-replica-set.ps1 -Iterations 12
```

Con `-Iterations 12`, primero envía 12 transacciones concurrentes y luego detiene
el primario de cada Replica Set, verifica una nueva elección y escribe una
auditoría tras cada elección. El nodo detenido se vuelve a iniciar al terminar
cada escenario.

**Éxito:** las 12 solicitudes concurrentes tienen éxito; cada Replica Set
conserva exactamente un primario y dos secundarios; cada auditoría aceptada se
replica en los tres miembros de su set; y los nodos detenidos se reincorporan.
Busca en la salida las líneas de elección, escritura posterior al failover,
replicación y `RPO check`; no debe haber excepciones ni avisos de limpieza. TPS
y p95/p99 son métricas informativas, no umbrales de aprobación. El transcript
se guarda en `test-results/mongodb-replica-set-<id>.log`.

Si una prueba falla, conserva el log y revisa primero `docker compose ps` y los
logs de los servicios afectados; no vuelvas a ejecutar una prueba disruptiva
hasta confirmar que el clúster se recuperó. Guarda y adjunta logs/CSV al
informe. Las capturas del dashboard deben tomarse durante la ejecución; no se
generan automáticamente. Estas pruebas no sustituyen un ensayo de pérdida del
host: toda la topología Compose se ejecuta en una sola máquina.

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

## MongoDB: distribución lógica y alta disponibilidad

Las auditorías se distribuyen entre dos shards lógicos deterministas,
implementados como Replica Sets independientes:

- `rs0`: `mongodb1`–`mongodb3`; reutiliza el volumen existente `mongo-data` en
  `mongodb1`.
- `rs1`: `mongodb4`–`mongodb6`; usa tres volúmenes nuevos e independientes.

El Módulo C aplica FNV-1a al UTF-8 de `transaccion_id` y calcula el resto entre
dos. Cada auditoría vive en exactamente uno de los shards; sus tres miembros
replican esa partición y no los datos del otro shard. POST y DELETE se dirigen
al mismo Replica Set, mientras GET consulta ambos y falla explícitamente si no
puede completar la lectura. Los contratos HTTP y la colección
`auditoria_db.historial_transacciones` se conservan.

Se eligió esta distribución lógica porque está permitida por el objetivo y
evita desplegar config servers, routers `mongos` y un balanceador de shards
nativo. Los seis nodos tienen un límite de 512 MiB y una caché WiredTiger de
0.25 GiB para respetar los recursos locales. La cantidad de shards forma parte
del algoritmo: pasar de dos requiere una migración completa de los documentos.
No se debe confundir la replicación interna de cada RS con la distribución
entre `rs0` y `rs1`.

Las credenciales, las URI privadas y la clave interna se generan en volúmenes
Docker privados. C lee las dos URI como archivos; MongoDB no publica puertos al
host y sólo se conecta por `mongodb-net`. La red no usa TLS; no conectes
contenedores no confiables a ella.

### Migrar con seguridad desde MongoDB standalone

El respaldo se genera en una ubicación privada fuera del repositorio y se
restaura en un MongoDB temporal para comprobar su contenido. Durante el corte
se detienen las escrituras y el contenedor standalone; su volumen no se borra ni
se vuelve a montar simultáneamente:

```bash
backup=/ruta/segura/mongo-pre-distribucion.archive.gz
scripts/backup-mongodb-standalone.sh "$backup"

docker compose stop nginx-a modulo-c1 modulo-c2 modulo-c3
docker stop db-nosql
docker compose up -d mongodb1 mongodb2 mongodb3 mongodb4 mongodb5 mongodb6 \
  mongodb-bootstrap mongodb-bootstrap-rs1
docker compose ps

scripts/migrate-mongodb-logical-shards.sh "$backup"
docker compose up -d --build modulo-c1 modulo-c2 modulo-c3 nginx-c nginx-a
```

La migración copia y verifica cada documento en `rs1` antes de quitarlo de
`rs0`; es idempotente frente a una interrupción. Conserva detenido `db-nosql`
y no uses `docker compose down -v`. El volumen `mongo-data` ya pertenece a
`mongodb1`; no se restaura encima del volumen activo.

### Estado, réplica y conmutación

Consulta el estado autenticado del conjunto y cuenta las auditorías de cada
nodo sin publicar credenciales:

```powershell
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --replica-set rs0 --eval "printjson(rs.status())"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --replica-set rs1 --eval "printjson(rs.status())"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --member mongodb1 --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
docker compose --profile mongo-tools run --rm --no-deps mongodb-admin --member mongodb4 --eval "print(db.getSiblingDB('auditoria_db').historial_transacciones.countDocuments({}))"
```

El helper no muestra URI ni contraseñas; `--member` permite comprobar cada
réplica y `--replica-set` consulta la topología completa. La prueba reproducible
comprueba ambos conjuntos, genera escrituras concurrentes, mide TPS y
latencias p95/p99, detiene un primario de cada RS, verifica la elección y
escribe por el Módulo C en el shard afectado:

```powershell
.\infra\mongodb\test-replica-set.ps1 -Iterations 12
```

La prueba limpia únicamente las transacciones y auditorías que ella creó. Cada
RS tiene su propia elección; la escritura se comprueba después de que existe
un nuevo primario. No se garantiza cero errores durante la elección. NGINX no
reintenta automáticamente POST. La recuperación de Saga ante un fallo parcial
y la caída de PostgreSQL no forman parte de esta prueba.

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

HAProxy enruta las conexiones de escritura al primario; actualmente no hay un
pool separado de lectura que distribuya consultas entre las réplicas. El
failover automático redirige conexiones nuevas al primario elegido.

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

Para ejecutar el ensayo y consultar sus criterios de éxito, sigue la sección
[Ejecutar pruebas de carga y failover](#ejecutar-pruebas-de-carga-y-failover).
El failover genera solicitudes POST y puede producir resultados inciertos
durante la elección; ejecútalo sin otro tráfico de escritura y no reintentes
manualmente las solicitudes que fallen.

#### Runbook: caída del primario PostgreSQL

1. Consultar el estado desde cualquier nodo Patroni disponible:

   ```powershell
   docker compose exec -T patroni1 patronictl -c /etc/patroni.yml list
   ```

2. Patroni debe elegir un nuevo `Leader`; confirmar que hay exactamente un
   primario y dos réplicas `streaming`. Durante la elección puede haber errores
   `502`/`503`; no reintentar a ciegas una escritura cuyo resultado sea
   incierto.
3. Confirmar que ambos proxies enrutan a un primario escribible y que la API
   está saludable:

   ```powershell
   docker compose exec -T patroni1 sh -c 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres1 --username="$PATRONI_SUPERUSER_USERNAME" --dbname=postgres --tuples-only --no-align --command="SELECT pg_is_in_recovery();"'
   docker compose exec -T patroni1 sh -c 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres2 --username="$PATRONI_SUPERUSER_USERNAME" --dbname=postgres --tuples-only --no-align --command="SELECT pg_is_in_recovery();"'
   Invoke-WebRequest -UseBasicParsing -Uri http://localhost:8080/api/salud
   ```

   Ambos proxies deben devolver `f` en `pg_is_in_recovery()` y la API HTTP
   `200`.
4. No promover nodos manualmente ni borrar volúmenes. El antiguo primario debe
   volver como réplica; si no lo hace, conservar los logs y el estado del
   clúster, mantener el primario nuevo activo y revisar el procedimiento de
   recuperación con el respaldo verificado antes de reinicializar cualquier
   nodo.
5. El ensayo automatizado registra tiempos de recuperación del proxy y de la
   API, comprueba que las transacciones confirmadas antes del failover sigan
   presentes y escribe su transcript en `test-results/`. Adjuntar esos
   resultados al informe.

El objetivo de RPO para escrituras confirmadas es cero, dado que Patroni está
configurado con replicación síncrona estricta. No presentar ese objetivo como
resultado medido hasta ejecutar el ensayo y adjuntar el log.

La caída probada eligió `patroni3` después de detener `patroni1`; ambos HAProxy
volvieron a enrutar escrituras y el nodo anterior se reincorporó como réplica.
Se observaron desconexiones transitorias durante la elección, por lo que no se
garantiza cero errores HTTP. Esta arquitectura tolera fallas de contenedor, pero
los nodos PostgreSQL, etcd y HAProxy comparten el mismo host Docker: la caída
del host sigue siendo un punto único de falla.

## Particionamiento RANGE de `transacciones`

`transacciones` se particiona mensualmente por `marca_de_tiempo` en UTC. La
migración crea las particiones mensuales necesarias para los datos actuales y
los próximos doce meses, más una partición `DEFAULT` para fechas fuera de ese
rango. Las inserciones normales siguen dirigiéndose automáticamente según su
timestamp.

PostgreSQL exige incluir la clave de partición en una PK o restricción UNIQUE
de una tabla particionada. La PK física pasa a ser
`(transaccion_id, marca_de_tiempo)`; para conservar la unicidad global anterior
de `transaccion_id`, `transacciones_id_registry` mantiene ese UUID como PK y un
trigger registra cada inserción. Una FK con `ON DELETE CASCADE` mantiene el
registro sincronizado. El DELETE de B consulta el timestamp del registro, lo
que permite podar a la partición correspondiente sin cambiar el contrato HTTP.
El corte conserva la tabla anterior como `transacciones_legacy`; no borra el
respaldo ni el volumen PostgreSQL.

Antes de migrar, detener las escrituras y verificar un respaldo reciente del
clúster Patroni en una ubicación privada fuera del repositorio:

```bash
backup=/ruta/segura/patroni-pre-partitioning.dump
scripts/backup-patroni-postgres.sh "$backup"
scripts/verify-postgres-backup.sh "$backup" transacciones

docker compose stop nginx-a nginx-b modulo-b1 modulo-b2 modulo-b3
MIGRATION_MAINTENANCE=1 scripts/migrate-transacciones-partitioning.sh "$backup"
docker compose up -d modulo-b1 modulo-b2 modulo-b3 nginx-b nginx-a
```

El script verifica checksum, formato del dump y el rol primario a través de
HAProxy antes de ejecutar el DDL en una transacción. Si una validación falla,
PostgreSQL revierte toda la migración. Tras el corte, comprobar la estructura,
los conteos y la replicación:

```bash
docker compose exec -T patroni1 sh -c \
  'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql -h haproxy-postgres1 -U "$PATRONI_SUPERUSER_USERNAME" -d "$DB_NAME" -c "SELECT relid::regclass, isleaf FROM pg_partition_tree('\''public.transacciones'\'');" -c "SELECT count(*) FROM transacciones;" -c "SELECT count(*) FROM transacciones_id_registry;"'
```

La prueba de integración debe crear una transacción por el gateway, consultar
el registro en PostgreSQL y cancelarla por el endpoint existente. También se
verifica que la misma UUID no pueda insertarse con otra fecha y que Patroni
replique las particiones y el registro en ambos nodos standby. Las fechas
posteriores al horizonte precreado caen en `DEFAULT`; antes de necesitar nuevas
particiones mensuales hay que ampliar el horizonte. No colocar tablas con FKs
que referencien `transacciones` sin adaptar antes esta migración.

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
