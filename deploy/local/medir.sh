#!/usr/bin/env bash
# Mide el throughput local con 1 y 4 trabajadores y añade las filas a
# mediciones/servicio.csv. Por escenario hace una corrida de calentamiento que
# no se registra (la primera paga los contenedores recién creados y la caché
# fría) y después REPETICIONES corridas sobre el mismo lote de 64 imágenes de
# 1024x1024, igual que la metodología del motor: se reporta la mediana.
#
#   bash deploy/local/medir.sh            # escenarios 1 y 4, 5 corridas cada uno
#   ESCENARIOS="2" REPETICIONES=1 bash deploy/local/medir.sh
set -euo pipefail

cd "$(dirname "$0")"
escenarios="${ESCENARIOS:-1 4}"
repeticiones="${REPETICIONES:-5}"
reporte="../../mediciones/servicio.csv"

mkdir -p "$(dirname "$reporte")"
[ -s "$reporte" ] || echo "entorno,trabajadores,concurrencia,imagenes,segundos" > "$reporte"

correr() {
    local n="$1"
    TRABAJADORES="$n" docker compose up --scale trabajador="$n" \
        --abort-on-container-exit --exit-code-from despachador > registro.txt 2>&1 || {
        cat registro.txt
        exit 1
    }
    grep -E "despachador.*(procesadas|mediana|imágenes$)" registro.txt | sed 's/^[^|]*| //'
}

docker compose build -q
for n in $escenarios; do
    echo "== $n trabajador(es), calentamiento (no se registra)"
    correr "$n"
    for r in $(seq 1 "$repeticiones"); do
        echo "== $n trabajador(es), corrida $r"
        correr "$n"
        sed -n 's/.*CSV: //p' registro.txt >> "$reporte"
    done
done
docker compose down -v > /dev/null 2>&1
rm -f registro.txt
echo "filas añadidas a mediciones/servicio.csv"
