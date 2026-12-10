#!/usr/bin/env bash
# Prueba el contrato HTTP del trabajador contra su imagen de Docker: rutas,
# códigos de estado y cabeceras. Se corre desde la raíz del repositorio:
#
#   bash trabajador/prueba_contrato.sh
#
# CADENA elige la cadena que debe responder 200 (por defecto la del lote).
set -uo pipefail

cd "$(dirname "$0")/.."
cadena="${CADENA:-gris,gaussiano,sobel,otsu}"
imagen="${IMAGEN_TRABAJADOR:-trabajador:prueba}"
entrada="motor/tests/datos/entrada.ppm"
fallos=0
trabajo=$(mktemp -d)
contenedor=""

limpiar() {
    [ -n "$contenedor" ] && docker rm -f "$contenedor" > /dev/null 2>&1
    rm -rf "$trabajo"
}
trap limpiar EXIT

revisar() {
    local nombre="$1" esperado="$2" obtenido="$3"
    if [ "$esperado" = "$obtenido" ]; then
        echo "  ok    $nombre"
    else
        echo "  FALLA $nombre: se esperaba $esperado y llegó $obtenido"
        fallos=$((fallos + 1))
    fi
}

codigo() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

if [ -z "${IMAGEN_TRABAJADOR:-}" ]; then
    docker build -q -f trabajador/Dockerfile -t "$imagen" . > /dev/null || exit 1
fi
contenedor=$(docker run -d -p 127.0.0.1::8000 -e OMP_NUM_THREADS=2 "$imagen")
puerto=$(docker port "$contenedor" 8000/tcp | head -1 | sed 's/.*://')
url="http://127.0.0.1:$puerto"
for _ in $(seq 1 50); do
    [ "$(codigo "$url/healthz")" = 200 ] && break
    sleep 0.2
done

echo "Sondas:"
revisar "GET /healthz responde 200" 200 "$(codigo "$url/healthz")"
revisar "GET /readyz responde 200 con el motor presente" 200 "$(codigo "$url/readyz")"

echo "POST /procesar con $cadena:"
curl -s -D "$trabajo/cabeceras" -o "$trabajo/salida" -w '%{http_code}' \
    -H 'Content-Type: application/octet-stream' --data-binary "@$entrada" \
    "$url/procesar?filtros=$cadena" > "$trabajo/codigo"
revisar "responde 200" 200 "$(cat "$trabajo/codigo")"
revisar "trae X-Tiempo-Ms" 1 "$(grep -ci '^X-Tiempo-Ms: [0-9]' "$trabajo/cabeceras")"
revisar "trae X-Hilos igual a OMP_NUM_THREADS" 1 "$(grep -ci '^X-Hilos: 2' "$trabajo/cabeceras")"
revisar "devuelve application/octet-stream" 1 \
    "$(grep -ci '^Content-Type: application/octet-stream' "$trabajo/cabeceras")"
# La salida tiene que ser la misma que produce el motor fuera del contenedor.
if [ -x motor/motor ]; then
    motor/motor "$cadena" "$entrada" "$trabajo/esperada"
    revisar "la imagen devuelta es idéntica a la del motor local" 0 \
        "$(cmp -s "$trabajo/salida" "$trabajo/esperada"; echo $?)"
fi

echo "Rechazos:"
post() { codigo -H 'Content-Type: application/octet-stream' --data-binary "@$entrada" "$@"; }
revisar "un filtro desconocido se rechaza con 400" 400 "$(post "$url/procesar?filtros=gris,nosexiste")"
revisar "sin cadena de filtros se rechaza con 400" 400 "$(post "$url/procesar")"
revisar "una cadena incompatible (otsu sobre color) se rechaza con 400" 400 \
    "$(post "$url/procesar?filtros=otsu")"
revisar "un cuerpo que no es imagen se rechaza con 400" 400 \
    "$(codigo -H 'Content-Type: application/octet-stream' --data-binary 'hola' "$url/procesar?filtros=gris")"
revisar "otro Content-Type se rechaza con 415" 415 \
    "$(codigo -H 'Content-Type: application/json' --data-binary "@$entrada" "$url/procesar?filtros=gris")"
revisar "GET /procesar responde 405" 405 "$(codigo "$url/procesar")"
revisar "una ruta desconocida responde 404" 404 "$(codigo "$url/nada")"

echo
if [ "$fallos" -eq 0 ]; then
    echo "el contrato se cumple"
else
    echo "$fallos prueba(s) del contrato fallaron"
fi
exit "$fallos"
