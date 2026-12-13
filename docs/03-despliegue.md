# Despliegue

## 1. Despliegue local con Docker Compose

### 1.1 Los contenedores

Cada componente tiene su propia imagen. Las dos se construyen desde la raíz del
repositorio, porque el trabajador compila el motor y el despachador compila el
generador, y los dos viven en `motor/`.

| Imagen | Dockerfile | Etapa 1 (compilación) | Etapa 2 (lo que corre) |
|---|---|---|---|
| Trabajador | [`trabajador/Dockerfile`](../trabajador/Dockerfile) | `python:3.12-slim` con `g++` y `make`: `make -C motor motor` con `-std=c++17 -O2 -Wall -Wextra -fopenmp` | `python:3.12-slim` con `libgomp1`, el binario del motor y `servidor.py`, con un usuario sin privilegios |
| Despachador | [`despachador/Dockerfile`](../despachador/Dockerfile) | La misma base: `make -C motor generar` | `python:3.12-slim` con `libgomp1`, el generador y `despachar.py`; declara el volumen `/datos` y corre con un usuario sin privilegios (ver la sección 4.3) |

La compilación en dos etapas deja fuera de la imagen final el compilador y los
fuentes: la imagen que se replica solo lleva lo que necesita para correr. Las
dos etapas usan la misma base para que el binario encuentre en tiempo de
ejecución las mismas versiones de `libstdc++` y `libgomp` con que se compiló.
El [`.dockerignore`](../.dockerignore) deja fuera del contexto el historial de
Git, el informe, las mediciones y los binarios locales.

### 1.2 El archivo de Compose

[`deploy/local/docker-compose.yml`](../deploy/local/docker-compose.yml) declara
los dos servicios y el volumen:

```yaml
services:
  trabajador:
    build: { context: ../.., dockerfile: trabajador/Dockerfile }
    environment:
      OMP_NUM_THREADS: "2"     # hilos del motor por réplica
      PROCESOS_MOTOR: "1"      # una imagen a la vez por réplica
    cpus: 2                    # la réplica tiene tantas CPU como hilos usa el motor
    mem_limit: 512m
    healthcheck:               # /readyz: el despachador arranca cuando el motor responde
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/readyz', timeout=3)"]
  despachador:
    build: { context: ../.., dockerfile: despachador/Dockerfile }
    environment:
      URL_TRABAJADOR: "http://trabajador:8000"   # el nombre del servicio, nunca una réplica
      CONCURRENCIA: "8"                           # peticiones en vuelo
      FILTROS: "gris,gaussiano,sobel,otsu"
      IMAGENES: "64"
      LADO: "1024"
      ENTORNO: "local"
      TRABAJADORES: "${TRABAJADORES:-1}"         # solo etiqueta la fila del reporte
    volumes:
      - lote:/datos                              # el único que monta el almacenamiento
    depends_on:
      trabajador: { condition: service_healthy }
volumes:
  lote:
```

Las decisiones que se leen en el archivo:

- **El reparto lo hace el DNS de Compose.** El despachador siempre pide a
  `trabajador:8000`; con `--scale trabajador=N` ese nombre resuelve a las N
  réplicas, y como el despachador abre una conexión nueva por petición, cada
  una puede caer en una réplica distinta.
- **`cpus: 2` y `PROCESOS_MOTOR=1`.** Una réplica es siempre la misma unidad de
  cómputo: el motor con dos hilos sobre dos CPU, una imagen a la vez. Sin eso,
  una sola réplica atendería las 8 peticiones en vuelo a la vez y ocuparía toda
  la máquina, y comparar 1 contra 4 trabajadores no mediría el reparto.
- **`depends_on` con `service_healthy`.** El despachador no empieza hasta que
  `/readyz` responde 200, es decir, hasta que el binario del motor está
  presente y responde.
- **Solo el despachador monta `lote`.** Si el volumen está vacío, el
  despachador genera ahí el lote; los trabajadores no tocan disco compartido.

### 1.3 Una sola orden

```console
$ cd deploy/local
$ TRABAJADORES=1 docker compose up --build --scale trabajador=1 --abort-on-container-exit --exit-code-from despachador
$ TRABAJADORES=4 docker compose up --build --scale trabajador=4 --abort-on-container-exit --exit-code-from despachador
$ docker compose down -v
```

`--abort-on-container-exit` detiene los trabajadores cuando el despachador
termina, y `--exit-code-from despachador` hace que la orden devuelva el código
del despachador: 0 si procesó todo el lote, distinto de 0 si alguna imagen
falló. `TRABAJADORES` tiene que coincidir con `--scale`, porque solo etiqueta la
fila del reporte.

### 1.4 Throughput con uno y cuatro trabajadores

**Metodología.** [`deploy/local/medir.sh`](../deploy/local/medir.sh) corre cada
escenario con el mismo lote de 64 imágenes de 1024x1024 y la cadena
`gris,gaussiano,sobel,otsu`, `CONCURRENCIA=8` y `OMP_NUM_THREADS=2` por
réplica. Por escenario hace una corrida de calentamiento que no se registra
(la primera paga los contenedores recién creados y la caché fría) y cinco
corridas que sí; se reporta la mediana, igual que en la medición del motor.
El tiempo va desde el envío de la primera imagen hasta la llegada de la
última y no incluye la generación del lote. Las filas están en
[`mediciones/servicio.csv`](../mediciones/servicio.csv).

**Máquina.** AMD Ryzen 5 7520U, 4 núcleos físicos y 8 hilos (SMT), 7,3 GB de
RAM, de los que WSL2 ve 3,5 GB; Windows 11 Home con WSL2 (kernel
6.18.58.1-microsoft-standard-WSL2), Docker 29.10.1 y Compose 5.8.1, portátil
conectado a la corriente con el plan de energía equilibrado.

| Trabajadores | Corridas (s) | Mediana (s) | Throughput (imágenes/s) |
|---|---|---|---|
| 1 | 5,580 · 4,947 · 4,314 · 3,952 · 4,263 | 4,314 | 14,84 |
| 4 | 2,176 · 2,008 · 2,155 · 1,584 · 5,636 | 2,155 | 29,70 |

El throughput se calcula como

$$X = \frac{\text{imágenes}}{\text{segundos}}, \qquad \frac{X_4}{X_1} = \frac{29{,}70}{14{,}84} \approx 2{,}0$$

**Lectura.** Cuatro trabajadores procesan el lote el doble de rápido que uno,
no cuatro veces más rápido. La causa se ve en el tiempo del motor por imagen
que reporta cada réplica en `X-Tiempo-Ms`: con un trabajador la mediana fue de
52 a 72 ms por imagen; con cuatro, de 68 a 95 ms en las corridas normales.
Cuatro réplicas de dos hilos piden 8 hilos de cómputo, que es exactamente lo
que tiene la máquina, pero solo hay 4 núcleos físicos: los dos hilos de SMT de
un mismo núcleo comparten sus unidades de ejecución y su caché, así que cada
imagen tarda más cuando todos están ocupados. Además, la máquina virtual de
WSL2 corre también Docker, el despachador y el sistema. Como anticipa el
enunciado, repartir no crea capacidad nueva: el reparto llevó la máquina
completa al límite, y la ganancia la pone el hardware que estaba ocioso con
un solo trabajador (dos hilos de ocho).

La quinta corrida con cuatro trabajadores (5,636 s, con 221 ms por imagen) se
aparta de las demás: es interferencia de la máquina compartida en ese momento
(otros procesos de Windows o del portátil), y por eso se reporta la mediana y
no el promedio, que esa corrida habría subido a 2,71 s.

El reparto entre réplicas fue parejo: en las cinco corridas con cuatro
trabajadores cada réplica atendió entre 10 y 21 de las 64 imágenes. El DNS de
Compose no garantiza un reparto exacto, pero con conexiones nuevas por
petición ninguna réplica quedó sin trabajo.

## 2. Despliegue en GKE

### 2.1 Qué se crea y cómo

Todo lo que existe en Google Cloud lo crea
[`deploy/nube/crear-gcp.sh`](../deploy/nube/crear-gcp.sh) con `gcloud`, y todo
lo que corre dentro del clúster está en los manifiestos YAML de
[`deploy/nube/`](../deploy/nube/). Nada se configuró desde la consola web.

| Recurso | Dónde se declara | Para qué |
|---|---|---|
| Repositorio Docker `filtros` en Artifact Registry (`us-central1`), con `--immutable-tags` | `crear-gcp.sh` | Guarda las imágenes. Con etiquetas inmutables, una etiqueta `${{ github.sha }}` que ya existe no se puede volver a publicar con otro contenido |
| Clúster zonal `filtros` (`us-central1-a`), un nodo `e2-standard-8` (8 vCPU, 32 GB) | `crear-gcp.sh` | Corre el servicio. Un nodo de 8 vCPU alcanza para tres réplicas de 2 CPU y el despachador |
| Cuenta de servicio `desplegador` | `crear-gcp.sh` | La identidad del flujo de Actions, con `artifactregistry.writer` solo sobre el repositorio `filtros` y `container.developer` (aplicar objetos de Kubernetes, sin poder crear ni borrar el clúster) |
| Grupo y proveedor de identidades `github` | `crear-gcp.sh` | La federación con GitHub (sección 3.2) |
| ConfigMap `parametros` | [`00-parametros.yaml`](../deploy/nube/00-parametros.yaml) | `OMP_NUM_THREADS`, `PROCESOS_MOTOR`, la cadena de filtros, la concurrencia y el tamaño del lote |
| Deployment y Service `trabajador` | [`10-trabajador.yaml`](../deploy/nube/10-trabajador.yaml) | Tres réplicas del trabajador detrás de un Service `ClusterIP` |
| PersistentVolumeClaim `lote` | [`20-lote.yaml`](../deploy/nube/20-lote.yaml) | El almacenamiento: 2 GiB en un disco `pd-balanced` |
| Job `despachador` | [`30-despachador.yaml`](../deploy/nube/30-despachador.yaml) | Corre el lote y termina |

```mermaid
flowchart LR
    subgraph gh["GitHub"]
        A["Flujo desplegar<br/>(push a main)"]
    end
    subgraph gcp["Proyecto de Google Cloud"]
        AR[("Artifact Registry<br/>filtros/trabajador:SHA<br/>filtros/despachador:SHA")]
        subgraph gke["Clúster GKE filtros · 1 nodo e2-standard-8"]
            CM["ConfigMap<br/>parametros"]
            J["Job despachador<br/>250m–1 CPU"]
            S{{"Service ClusterIP<br/>trabajador:8000"}}
            T1["Pod trabajador 1<br/>2 CPU · 512 MiB"]
            T2["Pod trabajador 2<br/>2 CPU · 512 MiB"]
            T3["Pod trabajador 3<br/>2 CPU · 512 MiB"]
            P[("PVC lote<br/>pd-balanced 2 GiB")]
        end
    end
    A -- "docker push" --> AR
    A -- "kubectl apply" --> gke
    AR -. "imágenes" .-> T1 & T2 & T3 & J
    CM -.-> J & T1
    J -- "POST /procesar" --> S
    S --> T1 & T2 & T3
    J <--> P
```

La arquitectura es la misma de Compose ([01-arquitectura.md](./01-arquitectura.md)):
el despachador pide siempre a `http://trabajador:8000`, y en el clúster ese
nombre lo resuelve el DNS de Kubernetes a la IP del Service. El reparto lo hace
`kube-proxy`, que escoge un pod listo para cada conexión nueva; como el
despachador abre una conexión por petición, cada imagen puede caer en una
réplica distinta. No hay un balanceador externo: el Service es `ClusterIP` y el
servicio no se publica fuera del clúster, porque el único cliente es el Job.

### 2.2 Requests y limits

| Contenedor | CPU request / limit | Memoria request / limit | Almacenamiento efímero | Por qué |
|---|---|---|---|---|
| `trabajador` | 2 / 2 | 512 MiB / 512 MiB | 256 MiB | Es la misma unidad de cómputo de Compose (`cpus: 2`, `mem_limit: 512m`): el motor con `OMP_NUM_THREADS=2` sobre 2 CPU, una imagen a la vez (`PROCESOS_MOTOR=1`). Con request igual a limit el pod queda en QoS *Guaranteed*: el planificador le reserva las 2 CPU en el nodo y nadie se las quita durante la medición, así que una réplica es siempre la misma cantidad de máquina y el número de réplicas es lo único que cambia entre escenarios. Una imagen de 1024x1024 ocupa 3 MB de entrada y 1 MB de salida, y el motor con la cadena completa trabaja con unas pocas copias en `double` (unos 25 MB por imagen intermedia), muy por debajo de 512 MiB. El efímero cubre los archivos temporales de cada petición en `/tmp` |
| `despachador` | 0,25 / 1 | 256 MiB / 512 MiB | 128 MiB | Casi no calcula: lee archivos, abre conexiones y espera. El límite de 1 CPU evita que, al generar el lote, le quite CPU a las réplicas que comparten el nodo. En memoria guarda a lo sumo `CONCURRENCIA`=8 imágenes de 3 MB a la vez |

Con tres réplicas el nodo tiene reservadas $3 \times 2 + 0{,}25 = 6{,}25$ CPU de
las cerca de 7,9 que GKE deja asignables en un `e2-standard-8`; el resto lo
usan los pods del sistema. Si las réplicas no tuvieran request, el planificador
podría amontonarlas sin saber cuánta máquina necesitan, y la medición no se
podría interpretar.

### 2.3 Sondas y seguridad de los pods

- **`livenessProbe` → `GET /healthz`** cada 10 s: si el proceso HTTP deja de
  responder tres veces seguidas, Kubernetes reinicia el contenedor.
- **`readinessProbe` → `GET /readyz`** cada 5 s: responde 200 solo si el
  binario del motor existe y responde. Mientras no, el pod no entra en los
  *endpoints* del Service y no recibe peticiones, y `kubectl rollout status`
  no da el despliegue por terminado.
- Los dos contenedores corren con el usuario 65534 (`runAsNonRoot`), sin
  escalar privilegios, sin *capabilities* y sin el token de la cuenta de
  servicio de Kubernetes montado, porque ninguno habla con la API del clúster.
  En el Job, `fsGroup: 65534` le da al disco del PVC el grupo del usuario para
  que el despachador pueda escribir el lote sin ser root.

### 2.4 El despachador como Job

El Job corre `despachar.py` una vez: si el disco está vacío genera el lote de 64
imágenes de 1024x1024, espera a que `/readyz` responda, reparte, escribe las
salidas en el PVC y termina; la última línea de su registro es la fila de
`mediciones/servicio.csv`. Tiene `backoffLimit: 0` para que una corrida fallida
se revise en vez de repetirse sola. El PVC sobrevive al Job, así que el lote se
genera una vez y las corridas siguientes procesan exactamente las mismas
imágenes. Como el pod de un Job no se puede modificar, el flujo y
[`deploy/nube/medir.sh`](../deploy/nube/medir.sh) borran el Job anterior antes
de crearlo otra vez.

### 2.5 Evidencia del despliegue

<!-- PENDIENTE (David): pegar la salida de `kubectl get deployment,pods,service,job,pvc -o wide`
     del paso "Evidencia del despliegue" de la corrida de Actions, o una captura en docs/img/. -->

### 2.6 Throughput con una y tres réplicas

**Metodología.** La misma del despliegue local (sección 1.4):
[`deploy/nube/medir.sh`](../deploy/nube/medir.sh) escala el Deployment a 1 y a
3 réplicas, espera el *rollout* y por escenario corre el Job una vez de
calentamiento, que no se registra, y cinco veces más; se reporta la mediana. El
lote es el mismo (64 imágenes de 1024x1024, cadena `gris,gaussiano,sobel,otsu`,
`CONCURRENCIA=8`, `OMP_NUM_THREADS=2` por réplica) y el tiempo va del envío de
la primera imagen a la llegada de la última.

<!-- PENDIENTE (David): llenar con la salida de `bash deploy/nube/medir.sh`. -->

| Entorno | Trabajadores | Mediana (s) | Throughput (imágenes/s) |
|---|---|---|---|
| Local (Compose) | 1 | 4,314 | 14,84 |
| Local (Compose) | 4 | 2,155 | 29,70 |
| GKE | 1 | | |
| GKE | 3 | | |

### 2.7 Gasto del crédito y apagado

<!-- PENDIENTE (David): gasto tomado del tablero de facturación y la salida de
     `bash deploy/nube/apagar-gcp.sh` (clústeres, discos y VM vacíos). -->

El clúster se bajó con
[`deploy/nube/apagar-gcp.sh`](../deploy/nube/apagar-gcp.sh), que primero borra
el PVC (el disco que GKE creó para él no se borra solo con el clúster) y
después el clúster:

```console
$ kubectl delete pvc lote --wait=true
$ gcloud container clusters delete filtros --zone us-central1-a --quiet
```

## 3. Despliegue automatizado con GitHub Actions

### 3.1 El flujo

[`.github/workflows/desplegar.yml`](../.github/workflows/desplegar.yml) corre en
cada *push* a `main`, en cada pull request hacia `main` y a mano
(`workflow_dispatch`). Tiene tres trabajos:

```mermaid
flowchart LR
    E(["push a main<br/>o pull request"]) --> P & Q
    P["probar<br/>make -C motor test<br/>docker build x2<br/>contrato HTTP"]
    Q["sonarqube<br/>servidor y escáner<br/>en contenedores"]
    P -- "solo push a main" --> D
    D["desplegar<br/>WIF → push a Artifact Registry<br/>con la etiqueta del SHA<br/>kubectl apply<br/>rollout status<br/>Job del lote"]
```

1. **`probar`** compila el motor con `-Wall -Wextra` y corre `make -C motor
   test`, que incluye la comparación byte a byte entre la salida secuencial y la
   paralela con 1 y 8 hilos para cada filtro y para la cadena completa. Después
   construye las dos imágenes desde la raíz y corre
   [`trabajador/prueba_contrato.sh`](../trabajador/prueba_contrato.sh) contra la
   imagen recién construida.
2. **`sonarqube`** corre el análisis estático (sección 4) y guarda la lista de
   hallazgos como artefacto de la corrida.
3. **`desplegar`**, solo si `probar` pasó y el cambio entró a `main`:
   - se autentica en Google Cloud por federación de identidades;
   - construye y publica `trabajador` y `despachador` en Artifact Registry con
     la etiqueta `${{ github.sha }}`. Nunca se usa `latest`, y el repositorio
     tiene etiquetas inmutables;
   - obtiene las credenciales del clúster, reemplaza `@REGISTRO@` y
     `@ETIQUETA@` en los manifiestos por el repositorio y el SHA, borra el Job
     anterior, aplica todo con `kubectl apply` y espera con `kubectl rollout
     status deployment/trabajador`;
   - deja en el registro `kubectl get` de todos los objetos, la imagen
     desplegada y la salida del Job del lote.

Si el clúster no existe (porque ya se apagó tras la medición), el trabajo
publica las imágenes y termina con un aviso, sin fallar: así los cambios del
informe que entran a `main` después del apagado no dejan el flujo en rojo.

Frente al ejemplo del enunciado hay dos diferencias, las dos a propósito. La
imagen se construye con `-f trabajador/Dockerfile .` desde la raíz, porque el
trabajador compila el motor y el motor vive en `motor/`. Y no se usa `kubectl
set image` antes de `kubectl apply`: el `apply` posterior devolvería el
Deployment a la imagen escrita en el YAML. La etiqueta se escribe en los
manifiestos antes de aplicarlos, así el `apply` es la única fuente de verdad.

### 3.2 Autenticación: federación de identidades, sin llaves

Se usó **Workload Identity Federation**. En cada corrida, GitHub emite un token
OIDC firmado que dice de qué repositorio y de qué rama viene
(`permissions: id-token: write`); la acción `google-github-actions/auth`
se lo entrega a Google, que lo valida contra el proveedor `github` y lo cambia
por credenciales de la cuenta de servicio `desplegador` que duran una hora.

```mermaid
sequenceDiagram
    participant A as Corrida de Actions
    participant G as GitHub OIDC
    participant S as Google STS + proveedor github
    participant I as IAM (desplegador)
    A->>G: pide token (id-token: write)
    G-->>A: JWT con repository y ref
    A->>S: JWT
    S->>S: ¿repository = CamiloTr10/infra-...<br/>y ref = refs/heads/main?
    S-->>A: token federado
    A->>I: suplantar desplegador (workloadIdentityUser)
    I-->>A: credenciales de 1 hora
```

Por qué esta forma y no la llave de cuenta de servicio:

- **No hay nada que robar ni rotar.** Una llave JSON es una credencial de larga
  vida: quien la copie del secreto o de un registro puede usar el proyecto hasta
  que alguien la revoque. Aquí las credenciales duran una hora y solo se emiten
  a una corrida de este repositorio.
- **El alcance está en la condición del proveedor:** `assertion.repository ==
  'CamiloTr10/infra-2026-2-proyecto-filtros' && assertion.ref ==
  'refs/heads/main'`. Un fork, otra rama o un pull request no pueden
  autenticarse, aunque copien el flujo.
- **No hace falta guardar secretos en el repositorio.** El nombre del proveedor
  y el correo de la cuenta de servicio quedan escritos en el `env:` del flujo
  y no en `secrets`, porque no son credenciales: sin un token que GitHub haya
  firmado para este repositorio y esta rama no sirven para nada. Además, en un
  repositorio de cuenta personal solo el dueño puede crear secretos, y así el
  integrante que monta la nube no depende de él. Ninguna llave, token ni archivo
  de configuración de `gcloud` está en el repositorio.

### 3.3 Evidencia del *rollout*

<!-- PENDIENTE (David): enlace a la corrida de Actions en main y captura del paso
     "Aplicar los manifiestos" con `deployment "trabajador" successfully rolled out`
     y el paso con la imagen desplegada (…/trabajador:<SHA>). -->

## 4. Calidad de código con SonarQube

### 4.1 Integración

SonarQube corre como contenedor, y el escáner también. Lo hace
[`deploy/sonar/analizar.sh`](../deploy/sonar/analizar.sh), el mismo script en
la máquina local y en el trabajo `sonarqube` del flujo:

1. levanta la imagen oficial `sonarqube:community` y espera a que
   `/api/system/status` diga `UP`;
2. crea el proyecto y su perfil de calidad `filtros` (sección 4.2);
3. genera un token en ese servidor efímero y se lo pasa por la variable
   `SONAR_TOKEN` al escáner oficial `sonarsource/sonar-scanner-cli`, que lee
   [`sonar-project.properties`](../sonar-project.properties);
4. espera a que el servidor procese el análisis, escribe las métricas, los
   hallazgos abiertos y los *hotspots* en `sonar-hallazgos.txt` y revoca el
   token.

No hay ningún token guardado: el servidor nace y muere con el análisis. Con
`CONSERVAR=1 bash deploy/sonar/analizar.sh` el servidor queda arriba para ver el
tablero en `http://localhost:9000`.

`sonar-project.properties` analiza `trabajador/`, `despachador/`, `deploy/` y
`.github/`: el Python de la capa HTTP y del despachador, los Dockerfile y los
manifiestos de Kubernetes. El motor en C++ no entra: SonarQube Community Build
no trae el analizador de C y C++ (es de las ediciones de pago). El motor lo
revisa el compilador con `-Wall -Wextra` sin avisos, en el mismo flujo.

### 4.2 Perfil de calidad

El perfil `filtros` es el *Sonar way* de Python más la regla `python:S5713`
(una clase de excepción redundante porque su clase base ya está en el mismo
`except`). Se agregó porque en el despachador el manejo de errores decide qué se
reintenta y qué no, y un `except` que nombra clases de más esconde cuáles son
los errores que de verdad se esperan.

### 4.3 Hallazgos y correcciones

El primer análisis encontró cuatro hallazgos:

| Regla | Archivo | Hallazgo | Qué se hizo |
|---|---|---|---|
| `docker:S6471` | `despachador/Dockerfile:15` | La imagen corre como root | **Corregido** |
| `python:S5713` | `despachador/despachar.py:69` y `:100` | `URLError` es redundante junto a `OSError` | **Corregido** |
| `python:S5332` | `trabajador/servidor.py:150` | El servidor habla HTTP sin TLS | Revisado y aceptado |

![Hallazgos antes de corregir](img/sonar-antes-hallazgos.png)

**Hallazgo 1: el despachador corría como root (`docker:S6471`).** El trabajador
ya bajaba a un usuario sin privilegios, pero el despachador no. Si un archivo
malformado del lote explotara un error en el despachador, el atacante tendría
root dentro del contenedor y sobre el disco del lote. El problema para cambiarlo
era el volumen: un volumen nuevo hereda el dueño del directorio de la imagen, y
el de Kubernetes nace de root.

Antes:

```dockerfile
ENV DATOS=/datos \
    GENERADOR=/app/generar \
    PYTHONUNBUFFERED=1
VOLUME ["/datos"]
CMD ["python", "/app/despachar.py"]
```

Después:

```dockerfile
ENV DATOS=/datos \
    GENERADOR=/app/generar \
    PYTHONUNBUFFERED=1
# El volumen nace con el dueño de /datos en la imagen, así que el usuario sin
# privilegios puede escribir el lote. En Kubernetes lo asegura fsGroup.
RUN mkdir -p /datos && chown 65534:65534 /datos
VOLUME ["/datos"]
USER 65534
CMD ["python", "/app/despachar.py"]
```

En Compose, el volumen `lote` se crea con el dueño de `/datos` de la imagen. En
Kubernetes, el pod del Job declara `runAsUser: 65534` y `fsGroup: 65534`, y el
kubelet le da al disco ese grupo antes de arrancar el contenedor. Un volumen de
Compose que venga de antes del cambio se borra con `docker compose down -v`.

**Hallazgo 2: `except` con una clase redundante (`python:S5713`).**
`urllib.error.URLError` hereda de `OSError`, así que nombrar las dos en el mismo
`except` no agrega nada y da a entender que son errores distintos.

Antes, al esperar a los trabajadores y al reintentar una petición:

```python
        except (urllib.error.URLError, OSError):
            pass
...
        except (urllib.error.URLError, OSError) as e:
            if intento == REINTENTOS:
                raise RuntimeError(f"{nombre}: {e}")
```

Después:

```python
        except OSError:  # URLError y los tiempos agotados heredan de OSError
            pass
...
        except OSError as e:  # URLError, conexión rechazada o tiempo agotado
            if intento == REINTENTOS:
                raise RuntimeError(f"{nombre}: {e}")
```

El comportamiento es el mismo (el `HTTPError` de un 4xx o 5xx se sigue atrapando
antes, en su propio `except`), y ahora el código dice qué cubre.

**Hallazgo aceptado: HTTP sin TLS (`python:S5332`).** El trabajador sirve HTTP
plano. Se dejó así porque el contrato del enunciado es HTTP, el Service es
`ClusterIP` y el tráfico nunca sale del clúster ni de la red de Compose, y
cifrar cada imagen de 3 MB entre dos pods del mismo nodo solo agregaría costo
al tiempo que se mide. Si el servicio se publicara fuera del clúster, el TLS
iría en el punto de entrada (un Ingress con certificado), no en cada réplica.

Después de las correcciones queda solo ese hallazgo:

![Hallazgos después de corregir](img/sonar-despues-hallazgos.png)

![Tablero después de corregir](img/sonar-despues-tablero.png)
