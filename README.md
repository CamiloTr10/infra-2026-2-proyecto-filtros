# Procesamiento de imágenes por lotes

Motor de filtros en C++ con OpenMP, un trabajador que lo expone por HTTP y un
despachador que reparte el lote entre varios trabajadores.

## Integrantes

| Nombre completo | Código | Correo institucional |
|---|---|---|
| Gabriel Esteban Burbano Mora | 202459358 | burbano.gabriel@correounivalle.edu.co |
| Nicolás González Bolaños | 202459700 | nicolas.gonzalez.bolanos@correounivalle.edu.co |
| Camilo Andrés López Trejos | 202459691 | camilo.trejos@correounivalle.edu.co |
| David Santiago Peña Cotamo | 202459611 | pena.david@correounivalle.edu.co |

El informe está en [`docs/`](docs/), empezando por su [índice](docs/README.md).

## Requisitos

Todo se construye y se corre en Linux o en WSL2 con Ubuntu: el Makefile y los
scripts usan bash. Hace falta `g++` con C++17 y OpenMP, `make`, `python3` y
Docker con Compose v2. En Windows, el repositorio se clona dentro de WSL; el
`.gitattributes` fija los finales de línea en LF para que los scripts corran
aunque se clone desde Windows.

## Correr el servicio completo en local

Una sola orden levanta los trabajadores y el despachador, genera el lote de
64 imágenes de 1024x1024, lo procesa con la cadena `gris,gaussiano,sobel,otsu`
y reporta el throughput:

```console
$ cd deploy/local
$ TRABAJADORES=1 docker compose up --build --scale trabajador=1 --abort-on-container-exit --exit-code-from despachador
$ TRABAJADORES=4 docker compose up --build --scale trabajador=4 --abort-on-container-exit --exit-code-from despachador
$ docker compose down -v
```

`bash deploy/local/medir.sh` corre cada escenario una vez de calentamiento y
cinco veces más, y añade esas cinco filas a `mediciones/servicio.csv`. El contrato HTTP del trabajador se prueba
con `bash trabajador/prueba_contrato.sh` desde la raíz. La arquitectura y el
contrato están en [docs/01-arquitectura.md](docs/01-arquitectura.md).

## Qué trae el repositorio

```
motor/            el motor en C++ con OpenMP
  src/            lectura y escritura de PPM y PGM, y los filtros
  tests/          pruebas de corrección y el comparador byte a byte
  bench/          arnés de medición y generador de la imagen de medición
trabajador/       capa HTTP sobre el motor
despachador/      reparto del lote
mediciones/       las tablas que alimentan el informe
deploy/local/     el servicio completo con Docker Compose
deploy/nube/      los manifiestos de GKE y los scripts para crear, medir y apagar
deploy/sonar/     el análisis de SonarQube que corre en Actions
.github/workflows/ compilar, probar, analizar, publicar y desplegar
docs/             el informe, en cuatro archivos más el índice
```

Todos los filtros tienen versión secuencial y paralela: escala de grises,
desenfoque de caja de 3x3, gaussiano separable (y su forma directa de 5x5,
`gaussiano_directo`, para comparar), Sobel, ecualización del histograma y
Otsu (y `otsu_compartido`, con el histograma compartido, para comparar). La
cadena (partirla, validarla y aplicarla) vive en `filtros.cpp`, compartida por
el motor y el arnés. El detalle está en [docs/02-motor.md](docs/02-motor.md).

## Construir y correr el motor

```console
$ cd motor
$ make
g++ -std=c++17 -O2 -Wall -Wextra -fopenmp -Isrc -o motor src/main.cpp src/filtros.cpp src/imagen.cpp
g++ -std=c++17 -O2 -Wall -Wextra -fopenmp -Isrc -o comparar tests/comparar.cpp
g++ -std=c++17 -O2 -Wall -Wextra -fopenmp -Isrc -o generar bench/generar.cpp src/imagen.cpp
g++ -std=c++17 -O2 -Wall -Wextra -fopenmp -Isrc -o arnes bench/arnes.cpp src/filtros.cpp src/imagen.cpp
```

El motor recibe la cadena de filtros separados por comas, la imagen de entrada
y la de salida. Con `--secuencial` corre la versión de un hilo:

```console
$ ./motor gris tests/datos/entrada.ppm /tmp/salida.pgm
$ ./motor caja,caja tests/datos/entrada.ppm /tmp/suave.ppm --secuencial
```

La cadena del lote es `gris,gaussiano,sobel,otsu`: entra un PPM de color y
sale un PGM binario. Cada filtro necesita cierto número de canales y entrega
otro, así que el motor recorre la cadena llevando la cuenta y la rechaza antes
de aplicar nada cuando un filtro no va a recibir lo que necesita. `gris` pide
tres canales y devuelve uno; `sobel`, `ecualizar` y `otsu` piden uno; `caja`
y `gaussiano` trabajan con cualquiera de los dos. El motor sale con 0 si
escribió la imagen, con 1 si la cadena no se puede aplicar o la imagen no se
puede leer o escribir, y con 2 si la orden está mal formada.

## Las pruebas

`make test` (o `make pruebas`) compila y corre las pruebas de corrección. Este
es un extracto de su salida:

```console
$ make test
Salida esperada, calculada aparte:
  ok    gris sobre la imagen de prueba
  ok    caja sobre la imagen de prueba
Lectura y escritura:
  ok    gris rechaza una imagen de un canal
  ok    caja sobre un canal escribe P5
Paralelo contra secuencial, imagen de 512x512:
  ok    gris idéntico con uno y con varios hilos
  ok    caja idéntico con uno y con varios hilos
Filtro desconocido:
  ok    la cadena con un filtro inexistente se rechaza
Cadenas que no se pueden aplicar:
  ok    sobel se rechaza antes de aplicar nada
  ok    gris,gris se rechaza antes de aplicar nada
  ok    otsu se rechaza antes de aplicar nada

todas las pruebas pasaron
```

Las salidas esperadas de `tests/datos/` se calcularon con una implementación
aparte de las mismas definiciones, así que una prueba que pasa dice que las
dos coinciden. Un filtro nuevo se prueba igual: su salida paralela tiene que
ser idéntica byte a byte a la secuencial, y `comparar` es quien lo dice.

## Medir

La imagen de medición es de 4096x4096 y no se versiona: la escribe el
generador, que produce siempre el mismo archivo.

```console
$ ./generar /tmp/medicion.ppm 4096 4096
escrito /tmp/medicion.ppm: 4096x4096, 50331648 bytes de píxeles
```

El arnés cronometra solo la llamada al filtro, con la imagen ya en memoria, y
escribe una fila por repetición. El número de hilos sale de
`OMP_NUM_THREADS`; el resumen de la mediana descarta la primera corrida.

```console
$ OMP_NUM_THREADS=1 ./arnes gris /tmp/medicion.ppm 3 --encabezado
filtro,hilos,repeticion,milisegundos
gris,1,1,2.51226
gris,1,2,2.46808
gris,1,3,2.09325
gris con 1 hilo: mediana 2.28067 ms sobre 2 corridas
```

`bench/medir.sh` recorre 1, 2, 4 y 8 hilos para los filtros que se le pasen y
añade las filas a `mediciones/motor.csv` (el encabezado solo se escribe si el
archivo no existe). Una cadena con comas se cronometra completa y queda en el
CSV como `cadena`; `HILOS` cambia la lista de hilos. Sobel y Otsu necesitan la
imagen en grises. Desde la raíz del repositorio:

```console
$ ./motor/generar /tmp/medicion.ppm 4096 4096
$ ./motor/motor gris /tmp/medicion.ppm /tmp/medicion.pgm
$ bash motor/bench/medir.sh /tmp/medicion.ppm gaussiano gris,gaussiano,sobel,otsu
$ bash motor/bench/medir.sh /tmp/medicion.pgm sobel otsu otsu_compartido
$ HILOS=1 bash motor/bench/medir.sh /tmp/medicion.ppm gaussiano_directo
$ python3 motor/bench/tablas.py
```

`tablas.py` imprime por filtro la mediana, el speedup, la eficiencia y la
fracción de Karp-Flatt, y escribe la gráfica `mediciones/speedup.png`.

## Despliegue en la nube y automatización

El proyecto de Google Cloud y el clúster de GKE se crean con
`PROYECTO=<id> bash deploy/nube/crear-gcp.sh` (con `gcloud auth login` hecho),
el throughput se mide con `bash deploy/nube/medir.sh` y el clúster se apaga
con `PROYECTO=<id> bash deploy/nube/apagar-gcp.sh`.
Cada push a `main` corre el flujo de Actions: pruebas, contrato HTTP,
SonarQube, publicación de las dos imágenes con el SHA del commit y despliegue
con `kubectl rollout status`. La autenticación usa federación de identidades,
sin llaves en el repositorio. Todo está en
[docs/03-despliegue.md](docs/03-despliegue.md).

## Convenciones que no cambian

De ellas depende que la comparación byte a byte signifique algo.

1. **Bordes por repetición del píxel más cercano.** La vecindad que se sale de
   la imagen usa el píxel del borde: las coordenadas se recortan a
   `[0, ancho-1]` y `[0, alto-1]`. No se rellena con ceros ni se recorta la
   salida.
2. **Acumulación en `double` y redondeo al final**, al entero más cercano con
   los empates hacia arriba, saturando a `[0, 255]`. Están en `redondear()`.
3. **Las reducciones son sobre enteros.** El histograma acumula contadores
   enteros y Otsu trabaja sobre el histograma, así que el resultado no depende
   del orden en que los hilos acumulen.
