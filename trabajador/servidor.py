"""Trabajador: expone el motor de filtros en C++ por HTTP.

Rutas:
  POST /procesar?filtros=gris,gaussiano,sobel,otsu   cuerpo: PPM o PGM en crudo
  GET  /healthz                                      200 si el proceso está vivo
  GET  /readyz                                       200 si el motor está presente y responde

El cómputo lo hace el binario del motor; esta capa solo recibe la imagen, la
deja en un archivo temporal, corre el motor y devuelve la salida. Usa solo la
biblioteca estándar.
"""

import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

MOTOR = os.environ.get("MOTOR", "/app/motor")
PUERTO = int(os.environ.get("PUERTO", "8000"))
HILOS = os.environ.get("OMP_NUM_THREADS") or str(os.cpu_count() or 1)
MAX_BYTES = int(os.environ.get("MAX_BYTES", str(64 * 1024 * 1024)))
# Cuántas imágenes corre el motor a la vez dentro de este trabajador. Con 1,
# cada réplica procesa una imagen con OMP_NUM_THREADS hilos y las demás
# peticiones esperan su turno: así "un trabajador" significa una unidad de
# cómputo fija y el número de réplicas es lo único que cambia entre medidas.
PROCESOS = int(os.environ.get("PROCESOS_MOTOR", "1"))
CONOCIDOS = {"gris", "caja", "gaussiano", "sobel", "ecualizar", "otsu"}
NOMBRE = socket.gethostname()

turnos = threading.BoundedSemaphore(PROCESOS)


def motor_responde():
    if not os.access(MOTOR, os.X_OK):
        return False
    try:
        # Sin argumentos el motor imprime el uso y sale con 2.
        r = subprocess.run([MOTOR], capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return r.returncode == 2


class Manejador(BaseHTTPRequestHandler):
    server_version = "trabajador/1.0"
    protocol_version = "HTTP/1.1"

    def responder(self, codigo, cuerpo=b"", tipo="text/plain; charset=utf-8", extra=None):
        if isinstance(cuerpo, str):
            cuerpo = (cuerpo + "\n").encode()
        self.send_response(codigo)
        self.send_header("Content-Type", tipo)
        self.send_header("Content-Length", str(len(cuerpo)))
        self.send_header("X-Trabajador", NOMBRE)
        for clave, valor in (extra or {}).items():
            self.send_header(clave, valor)
        self.end_headers()
        self.wfile.write(cuerpo)

    def do_GET(self):
        ruta = urlparse(self.path).path
        if ruta == "/healthz":
            self.responder(200, "ok")
        elif ruta == "/readyz":
            if motor_responde():
                self.responder(200, "listo")
            else:
                self.responder(503, "el motor no está disponible en " + MOTOR)
        elif ruta == "/procesar":
            self.responder(405, "use POST", extra={"Allow": "POST"})
        else:
            self.responder(404, "ruta desconocida")

    def do_POST(self):
        url = urlparse(self.path)
        if url.path != "/procesar":
            self.responder(404, "ruta desconocida")
            return
        # El cuerpo se lee antes de cualquier rechazo para dejar la conexión
        # limpia; si no se puede leer, se cierra.
        try:
            largo = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self.close_connection = True
            self.responder(411, "falta Content-Length")
            return
        if largo <= 0:
            self.responder(400, "el cuerpo está vacío: envíe la imagen PPM o PGM")
            return
        if largo > MAX_BYTES:
            self.close_connection = True
            self.responder(413, f"la imagen supera {MAX_BYTES} bytes")
            return
        cuerpo = self.rfile.read(largo)

        tipo = self.headers.get("Content-Type", "").split(";")[0].strip()
        if tipo != "application/octet-stream":
            self.responder(415, "el cuerpo debe ser application/octet-stream")
            return
        cadena = parse_qs(url.query).get("filtros", [""])[0]
        filtros = [f for f in cadena.split(",") if f]
        if not filtros:
            self.responder(400, "falta la cadena: ?filtros=gris,gaussiano,sobel,otsu")
            return
        desconocidos = [f for f in filtros if f not in CONOCIDOS]
        if desconocidos:
            self.responder(400, "filtro desconocido: " + ",".join(desconocidos))
            return

        with tempfile.TemporaryDirectory() as tmp:
            entrada = os.path.join(tmp, "entrada")
            salida = os.path.join(tmp, "salida")
            with open(entrada, "wb") as f:
                f.write(cuerpo)
            with turnos:
                inicio = time.perf_counter()
                r = subprocess.run([MOTOR, ",".join(filtros), entrada, salida], capture_output=True)
                ms = (time.perf_counter() - inicio) * 1000.0
            motivo = r.stderr.decode(errors="replace").strip()
            if r.returncode == 1:
                # El motor sale con 1 cuando la imagen no se puede leer o la
                # cadena no se le puede aplicar: es un error de la petición.
                self.responder(400, motivo or "el motor rechazó la imagen")
                return
            if r.returncode != 0 or not os.path.exists(salida):
                self.responder(500, f"el motor falló (código {r.returncode}): {motivo}")
                return
            with open(salida, "rb") as f:
                datos = f.read()
        self.responder(
            200,
            datos,
            tipo="application/octet-stream",
            extra={"X-Tiempo-Ms": str(round(ms)), "X-Hilos": HILOS},
        )

    def log_message(self, formato, *args):
        sys.stderr.write(f"[{NOMBRE}] {self.address_string()} {formato % args}\n")


def main():
    servidor = ThreadingHTTPServer(("0.0.0.0", PUERTO), Manejador)
    servidor.daemon_threads = True
    print(f"trabajador {NOMBRE} en :{PUERTO}, motor {MOTOR}, {HILOS} hilos", flush=True)
    servidor.serve_forever()


if __name__ == "__main__":
    main()
