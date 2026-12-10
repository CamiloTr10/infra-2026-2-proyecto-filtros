#!/usr/bin/env bash
# Corre el arnés para 1, 2, 4 y 8 hilos sobre la imagen de medición y añade
# las filas a mediciones/motor.csv. El encabezado se escribe solo si el
# archivo no existe, así que varias corridas se acumulan en la misma tabla.
#
#   bash bench/medir.sh imagen.ppm gaussiano sobel otsu gris,gaussiano,sobel,otsu
#   HILOS=1 bash bench/medir.sh imagen.ppm gaussiano_directo
#
# Una cadena con comas queda en el CSV con el nombre "cadena".
set -euo pipefail

if [ $# -lt 2 ]; then
    echo "uso: [HILOS=\"1 2 4 8\"] bash bench/medir.sh <imagen.ppm> <filtro|cadena> [...]" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
imagen="$1"
shift
salida="../mediciones/motor.csv"
repeticiones=5
hilos_lista="${HILOS:-1 2 4 8}"

mkdir -p "$(dirname "$salida")"
[ -s "$salida" ] || echo "filtro,hilos,repeticion,milisegundos" > "$salida"
for filtro in "$@"; do
    for hilos in $hilos_lista; do
        OMP_NUM_THREADS="$hilos" ./arnes "$filtro" "$imagen" "$repeticiones" >> "$salida"
    done
done

echo "escrito $salida con $(( $(wc -l < "$salida") - 1 )) filas"
