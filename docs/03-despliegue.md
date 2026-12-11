# Despliegue

## 1. Despliegue local con Docker Compose

### 1.1 Los contenedores

Cada componente tiene su propia imagen. Las dos se construyen desde la raíz del
repositorio, porque el trabajador compila el motor y el despachador compila el
generador, y los dos viven en `motor/`.

| Imagen | Dockerfile | Etapa 1 (compilación) | Etapa 2 (lo que corre) |
|---|---|---|---|
| Trabajador | [`trabajador/Dockerfile`](../trabajador/Dockerfile) | `python:3.12-slim` con `g++` y `make`: `make -C motor motor` con `-std=c++17 -O2 -Wall -Wextra -fopenmp` | `python:3.12-slim` con `libgomp1`, el binario del motor y `servidor.py`, con un usuario sin privilegios |
| Despachador | [`despachador/Dockerfile`](../despachador/Dockerfile) | La misma base: `make -C motor generar` | `python:3.12-slim` con `libgomp1`, el generador y `despachar.py`; declara el volumen `/datos` |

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
