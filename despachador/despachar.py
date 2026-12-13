"""Despachador: reparte el lote de imágenes entre los trabajadores.

Lee las imágenes de DATOS/entrada, las envía a URL_TRABAJADOR con varias
peticiones en vuelo, escribe las salidas en DATOS/salida y reporta el
throughput. No sabe cuántos trabajadores hay ni dónde están: siempre pide al
mismo nombre, y la red (el DNS de Compose o el Service de Kubernetes) escoge
la réplica. TRABAJADORES solo sirve para etiquetar la fila del reporte.

Si la entrada tiene menos de IMAGENES imágenes, el despachador genera el lote
con el generador del repositorio. Así el lote queda listo con una sola orden
y el volumen lo sigue montando solo el despachador.

Usa solo la biblioteca estándar.
"""

import collections
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

URL = os.environ.get("URL_TRABAJADOR", "http://trabajador:8000").rstrip("/")
CONCURRENCIA = int(os.environ.get("CONCURRENCIA", "8"))
FILTROS = os.environ.get("FILTROS", "gris,gaussiano,sobel,otsu")
DATOS = os.environ.get("DATOS", "/datos")
IMAGENES = int(os.environ.get("IMAGENES", "64"))
LADO = int(os.environ.get("LADO", "1024"))
ENTORNO = os.environ.get("ENTORNO", "local")
TRABAJADORES = os.environ.get("TRABAJADORES", "1")
GENERADOR = os.environ.get("GENERADOR", "/app/generar")
ESPERA_LISTO = float(os.environ.get("ESPERA_LISTO", "180"))
REINTENTOS = int(os.environ.get("REINTENTOS", "3"))
TIEMPO_PETICION = float(os.environ.get("TIEMPO_PETICION", "300"))

ENTRADA = os.path.join(DATOS, "entrada")
SALIDA = os.path.join(DATOS, "salida")
COLUMNAS = "entorno,trabajadores,concurrencia,imagenes,segundos"


def preparar_lote():
    """Deja IMAGENES imágenes de LADO x LADO en la entrada si no las hay."""
    os.makedirs(ENTRADA, exist_ok=True)
    os.makedirs(SALIDA, exist_ok=True)
    existentes = sorted(f for f in os.listdir(ENTRADA) if f.endswith((".ppm", ".pgm")))
    if len(existentes) >= IMAGENES:
        return existentes[:IMAGENES]
    base = os.path.join(ENTRADA, "img_000.ppm")
    subprocess.run([GENERADOR, base, str(LADO), str(LADO)], check=True, stdout=subprocess.DEVNULL)
    # El generador es determinista: las 64 imágenes son copias del mismo
    # patrón, lo que basta para medir throughput porque todas cuestan igual.
    nombres = [f"img_{i:03d}.ppm" for i in range(IMAGENES)]
    for nombre in nombres[1:]:
        shutil.copyfile(base, os.path.join(ENTRADA, nombre))
    print(f"lote generado: {IMAGENES} imágenes de {LADO}x{LADO} en {ENTRADA}", flush=True)
    return nombres


def esperar_trabajadores():
    limite = time.monotonic() + ESPERA_LISTO
    while True:
        try:
            with urllib.request.urlopen(URL + "/readyz", timeout=5) as r:
                if r.status == 200:
                    return
        except OSError:  # URLError y los tiempos agotados heredan de OSError
            pass
        if time.monotonic() > limite:
            sys.exit(f"despachador: {URL} no está listo tras {ESPERA_LISTO:.0f} s")
        time.sleep(1)


def procesar(nombre):
    """Envía una imagen y guarda la salida. Devuelve (trabajador, ms del motor)."""
    with open(os.path.join(ENTRADA, nombre), "rb") as f:
        cuerpo = f.read()
    for intento in range(1, REINTENTOS + 1):
        # Una conexión nueva por petición: cada una vuelve a resolver el
        # nombre del servicio, y así el reparto entre réplicas no queda
        # pegado a una sola conexión persistente.
        peticion = urllib.request.Request(
            f"{URL}/procesar?filtros={FILTROS}",
            data=cuerpo,
            method="POST",
            headers={"Content-Type": "application/octet-stream", "Connection": "close"},
        )
        try:
            with urllib.request.urlopen(peticion, timeout=TIEMPO_PETICION) as r:
                datos = r.read()
                trabajador = r.headers.get("X-Trabajador", "?")
                ms = float(r.headers.get("X-Tiempo-Ms", "0"))
            break
        except urllib.error.HTTPError as e:
            # Un 4xx no mejora reintentando: la imagen o la cadena están mal.
            if e.code < 500 or intento == REINTENTOS:
                raise RuntimeError(f"{nombre}: HTTP {e.code}: {e.read().decode(errors='replace').strip()}")
        except OSError as e:  # URLError, conexión rechazada o tiempo agotado
            if intento == REINTENTOS:
                raise RuntimeError(f"{nombre}: {e}")
        time.sleep(intento)
    salida = os.path.splitext(nombre)[0] + ".pgm"
    with open(os.path.join(SALIDA, salida), "wb") as f:
        f.write(datos)
    return trabajador, ms


def main():
    nombres = preparar_lote()
    esperar_trabajadores()
    print(
        f"despachando {len(nombres)} imágenes a {URL} con {CONCURRENCIA} en vuelo, "
        f"filtros={FILTROS}, trabajadores={TRABAJADORES}, entorno={ENTORNO}",
        flush=True,
    )

    por_trabajador = collections.Counter()
    tiempos_motor = []
    errores = []
    inicio = time.perf_counter()
    with ThreadPoolExecutor(max_workers=CONCURRENCIA) as grupo:
        futuros = {grupo.submit(procesar, n): n for n in nombres}
        for futuro in as_completed(futuros):
            try:
                trabajador, ms = futuro.result()
            except RuntimeError as e:
                errores.append(str(e))
                continue
            por_trabajador[trabajador] += 1
            tiempos_motor.append(ms)
    segundos = time.perf_counter() - inicio

    for e in errores:
        print("error:", e, file=sys.stderr)
    hechas = len(tiempos_motor)
    print(f"procesadas {hechas}/{len(nombres)} en {segundos:.3f} s "
          f"-> {hechas / segundos:.2f} imágenes/s", flush=True)
    if tiempos_motor:
        tiempos_motor.sort()
        print(f"tiempo del motor por imagen: mediana {tiempos_motor[hechas // 2]:.0f} ms", flush=True)
    for trabajador, cuenta in sorted(por_trabajador.items()):
        print(f"  {trabajador}: {cuenta} imágenes", flush=True)
    if errores:
        sys.exit(1)

    fila = f"{ENTORNO},{TRABAJADORES},{CONCURRENCIA},{hechas},{segundos:.3f}"
    reporte = os.path.join(SALIDA, "servicio.csv")
    nuevo = not os.path.exists(reporte)
    with open(reporte, "a") as f:
        if nuevo:
            f.write(COLUMNAS + "\n")
        f.write(fila + "\n")
    # Esta línea es la que se copia a mediciones/servicio.csv.
    print("CSV:", fila, flush=True)


if __name__ == "__main__":
    main()
