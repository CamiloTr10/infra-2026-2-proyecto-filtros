# Arquitectura del servicio

El servicio procesa un lote de imágenes con la cadena
`gris → gaussiano → sobel → otsu`. Tiene tres componentes, cada uno en su
propio contenedor: el **trabajador**, que corre el motor en C++; el
**despachador**, que reparte el lote; y el **almacenamiento**, un volumen con
`entrada/` y `salida/`. La misma arquitectura corre en Docker Compose y en
Kubernetes; lo único que cambia entre los dos es quién resuelve el nombre
`trabajador`.

```mermaid
flowchart LR
    subgraph red["Red de Compose o clúster de Kubernetes"]
        D["Despachador<br/>Python · 1 réplica"]
        S{{"Nombre del servicio<br/>trabajador:8000"}}
        T1["Trabajador 1<br/>Python + motor C++"]
        T2["Trabajador 2<br/>Python + motor C++"]
        T3["Trabajador N<br/>Python + motor C++"]
        D -- "POST /procesar" --> S
        S --> T1
        S --> T2
        S --> T3
    end
    V[("Almacenamiento<br/>/datos/entrada<br/>/datos/salida")]
    V <-- "lee y escribe" --> D
```

## Componentes

| Componente | Código | Qué hace | Qué no hace |
|---|---|---|---|
| Trabajador | [`trabajador/servidor.py`](../trabajador/servidor.py), [`trabajador/Dockerfile`](../trabajador/Dockerfile) | Recibe una imagen y la cadena por HTTP, corre el binario del motor y devuelve la imagen resultante | No toca disco compartido ni guarda estado entre peticiones |
| Despachador | [`despachador/despachar.py`](../despachador/despachar.py), [`despachador/Dockerfile`](../despachador/Dockerfile) | Lee el lote, lo reparte con varias peticiones en vuelo, escribe las salidas y reporta el throughput | No sabe cuántos trabajadores hay ni dónde están |
| Almacenamiento | volumen `lote` en [Compose](../deploy/local/docker-compose.yml); `PersistentVolumeClaim` en Kubernetes | Guarda `entrada/`, `salida/` y la fila del reporte | Solo lo monta el despachador |

**El cómputo de los filtros se hace en C++.** La capa en Python del trabajador
escribe el cuerpo de la petición en un archivo temporal, ejecuta
`motor <filtros> <entrada> <salida>` y devuelve el archivo de salida. El motor
va dentro del contenedor del trabajador, compilado en la primera etapa del
Dockerfile con las mismas banderas del Makefile (`-std=c++17 -O2 -Wall -Wextra
-fopenmp`). La segunda etapa solo lleva el binario, `libgomp1` y Python, y
corre con un usuario sin privilegios.

## Contrato HTTP del trabajador

| Ruta | Respuesta |
|---|---|
| `POST /procesar?filtros=<cadena>` | `200` con la imagen resultante en el cuerpo (`application/octet-stream`) y las cabeceras `X-Tiempo-Ms`, `X-Hilos` y `X-Trabajador` |
| | `400` si falta la cadena, si tiene un filtro desconocido, si no se le puede aplicar a la imagen (por ejemplo `otsu` sobre un PPM de color) o si el cuerpo no es un PPM o PGM válido |
| | `411` sin `Content-Length`, `413` si el cuerpo supera `MAX_BYTES` (64 MiB), `415` si el tipo no es `application/octet-stream` |
| | `500` si el motor falla por otra causa |
| `GET /healthz` | `200` si el proceso está vivo. Es la sonda de *liveness* |
| `GET /readyz` | `200` si el binario del motor existe, es ejecutable y responde; `503` si no. Es la sonda de *readiness* |
| `GET /procesar` | `405` con `Allow: POST` |
| Cualquier otra ruta | `404` |

Ejemplo de una petición del lote:

```http
POST /procesar?filtros=gris,gaussiano,sobel,otsu HTTP/1.1
Content-Type: application/octet-stream
Content-Length: 3145745

<bytes del PPM de entrada>

HTTP/1.1 200 OK
Content-Type: application/octet-stream
X-Tiempo-Ms: 412
X-Hilos: 2
X-Trabajador: 2b85e0e47a68

<bytes del PGM de salida>
```

Las cabeceras son las que usa el despachador para su reporte:

- `X-Tiempo-Ms` es el tiempo de pared de la ejecución del motor, medido por el
  trabajador alrededor del subproceso.
- `X-Hilos` es `OMP_NUM_THREADS`, el número de hilos con que corrió el motor.
- `X-Trabajador` es el nombre del contenedor o del pod que atendió la
  petición; con ella se comprueba que el lote sí se repartió entre réplicas.

El trabajador valida los nombres de los filtros antes de correr el motor, así
que un filtro desconocido se rechaza sin crear archivos ni procesos. La
compatibilidad de canales la valida el motor antes de aplicar nada y sale con
código 1, que el trabajador traduce a `400`, porque el motor solo sale con 1
cuando la imagen o la cadena de la petición no sirven.

El contrato se prueba automáticamente con
[`trabajador/prueba_contrato.sh`](../trabajador/prueba_contrato.sh), que
construye la imagen, la levanta y revisa cada ruta, código y cabecera, además
de que la imagen devuelta sea idéntica byte a byte a la que produce el motor
fuera del contenedor.

### Por qué las imágenes viajan en crudo

Cada imagen del lote es un PPM de 1024x1024 de unos 3 MB, y las de medición
llegan a 48 MB. Codificarlas en base64 dentro de un JSON agrega un tercio al
tamaño ($4/3$ de los bytes originales) y obliga a codificar y decodificar en
cada petición, en el despachador y en el trabajador, sin ningún beneficio: el
único dato además de la imagen es la cadena de filtros, que cabe en la
consulta. Con el cuerpo en crudo, el trabajador escribe los bytes tal como
llegan al archivo que lee el motor.

## Cómo reparte el despachador

```mermaid
sequenceDiagram
    participant D as Despachador
    participant S as Nombre trabajador:8000
    participant T as Trabajador (réplica)
    participant M as Motor C++
    D->>D: genera el lote si /datos/entrada está vacío
    D->>S: GET /readyz (espera hasta 200)
    par CONCURRENCIA peticiones en vuelo
        D->>S: POST /procesar?filtros=... (imagen i)
        S->>T: la red escoge una réplica
        T->>M: motor cadena entrada salida
        M-->>T: código 0 y archivo de salida
        T-->>D: 200 + PGM + X-Tiempo-Ms, X-Hilos, X-Trabajador
        D->>D: escribe /datos/salida/img_i.pgm
    end
    D->>D: segundos totales → fila de servicio.csv
```

1. **Prepara el lote.** Si `entrada/` tiene menos de `IMAGENES` imágenes,
   corre el generador del repositorio, que va compilado dentro de la imagen del
   despachador, y deja 64 imágenes de 1024x1024. El generador es determinista,
   así que todas las imágenes cuestan lo mismo y el throughput no depende de
   cuáles le tocaron a cada réplica.
2. **Espera a que el servicio esté listo** consultando `/readyz`.
3. **Reparte con un `ThreadPoolExecutor`** de `CONCURRENCIA` hilos (8 por
   defecto). Cada hilo envía una imagen y espera la respuesta; mientras tanto
   los demás siguen enviando, así que siempre hay hasta `CONCURRENCIA`
   peticiones en vuelo. Los hilos de Python bastan porque el trabajo del
   despachador es esperar la red: el cómputo ocurre en los trabajadores.
4. **Siempre pide al mismo nombre**, `http://trabajador:8000`. En Compose lo
   resuelve el DNS interno, que devuelve las direcciones de todas las réplicas;
   en Kubernetes, el `Service`. El despachador abre una conexión nueva por
   petición: una conexión persistente quedaría atada a una sola réplica.
5. **Reintenta** hasta tres veces los errores de red y los `5xx` (una réplica
   que reinicia), pero no los `4xx`, que no se arreglan reintentando.
6. **Reporta** cuántas imágenes atendió cada réplica, la mediana de
   `X-Tiempo-Ms` y la fila `entorno,trabajadores,concurrencia,imagenes,segundos`,
   que se añade a [`mediciones/servicio.csv`](../mediciones/servicio.csv). El
   tiempo va desde el envío de la primera imagen hasta la llegada de la
   última, y no incluye la generación del lote.

Subir el número de trabajadores no cambia ninguna línea del despachador: es la
propiedad que se mide en las dos fases de despliegue. `TRABAJADORES` solo
etiqueta la fila del reporte.

En una prueba de humo con cuatro réplicas y la cadena `gris,caja`, el
despachador repartió las 64 imágenes en 17, 12, 13 y 22 entre las cuatro, lo
que confirma que el DNS de Compose sí distribuye las conexiones nuevas.

## Por qué el almacenamiento lo monta solo el despachador

Los trabajadores reciben la imagen en la petición y la devuelven en la
respuesta, así que no necesitan disco compartido. Eso es lo que permite
replicarlos sin coordinación:

- No hay que decidir qué réplica lee qué archivo ni evitar que dos escriban la
  misma salida: el despachador es el único que lee y escribe.
- Un volumen montado por varias réplicas obliga, en Kubernetes, a un modo de
  acceso `ReadWriteMany`, que en GKE requiere un almacenamiento de red
  distinto. Con un solo lector y escritor basta un disco `ReadWriteOnce`.
- Una réplica que se cae no deja archivos a medias en el volumen: la imagen se
  vuelve a enviar a otra.

Por esa misma razón el lote lo genera el despachador y no un contenedor
aparte: un tercer contenedor que escribiera la entrada tendría que montar el
volumen.

## Decisiones que se apartan del enunciado o lo completan

| Decisión | Por qué |
|---|---|
| El contexto de construcción de las dos imágenes es la raíz del repositorio y no `./trabajador` | El trabajador compila el motor y el despachador compila el generador, y los dos viven en `motor/`. El ejemplo del enunciado (`build: ./trabajador`) no tendría acceso a esos fuentes |
| Cada trabajador procesa una imagen a la vez (`PROCESOS_MOTOR=1`) y tiene `cpus: 2` en Compose | Así una réplica es siempre la misma unidad de cómputo: el motor con `OMP_NUM_THREADS=2` sobre dos CPU. Si un trabajador corriera las 8 peticiones en vuelo a la vez, con 2 hilos cada una, una sola réplica ocuparía toda la máquina y la comparación entre 1 y 4 trabajadores no mediría el reparto |
| El trabajador usa `http.server` de la biblioteca estándar | Basta para el contrato, no agrega dependencias y cumple la regla de usar solo lo visto en clase |
| El despachador genera el lote si el volumen está vacío | Compose corre todo con una sola orden, sin pasos manuales, y el volumen sigue montado solo por el despachador |
