#!/usr/bin/env bash
# Pruebas de corrección del motor. Cada filtro se compara contra la salida
# que el repositorio trae calculada, o contra casos pequeños calculados a mano,
# y después la versión paralela contra la secuencial sobre imágenes donde el
# reparto entre hilos sí tiene efecto.
set -uo pipefail

cd "$(dirname "$0")/.."
fallos=0
trabajo=$(mktemp -d)
trap 'rm -rf "$trabajo"' EXIT

revisar() {
    local nombre="$1"
    shift
    if "$@" > "$trabajo/salida.txt" 2>&1; then
        echo "  ok    $nombre"
    else
        echo "  FALLA $nombre"
        sed 's/^/        /' "$trabajo/salida.txt"
        fallos=$((fallos + 1))
    fi
}

# Escribe una imagen binaria a partir de sus píxeles en decimal:
#   imagen <ruta> <P5|P6> <ancho> <alto> v1 v2 ...
imagen() {
    local ruta="$1" magia="$2" ancho="$3" alto="$4"
    shift 4
    {
        printf '%s\n%s %s\n255\n' "$magia" "$ancho" "$alto"
        local v
        for v in "$@"; do
            # shellcheck disable=SC2059
            printf "\\$(printf '%03o' "$v")"
        done
    } > "$ruta"
}

# La versión secuencial y la paralela con 1 y con 8 hilos tienen que dar,
# las tres, exactamente la imagen esperada.
tres_versiones_dan() {
    local filtro="$1" entrada="$2" esperada="$3"
    ./motor "$filtro" "$entrada" "$trabajo/sec" --secuencial &&
        OMP_NUM_THREADS=1 ./motor "$filtro" "$entrada" "$trabajo/p1" &&
        OMP_NUM_THREADS=8 ./motor "$filtro" "$entrada" "$trabajo/p8" &&
        ./comparar "$trabajo/sec" "$esperada" &&
        ./comparar "$trabajo/p1" "$esperada" &&
        ./comparar "$trabajo/p8" "$esperada"
}

# Un caso pequeño: la entrada y la salida esperada, del mismo tipo y tamaño.
#   caso <descripción> <filtro> <P5|P6> <ancho> <alto> "<entrada>" "<esperada>"
caso() {
    local descripcion="$1" filtro="$2" magia="$3" ancho="$4" alto="$5"
    # La lista de píxeles se parte en palabras a propósito.
    # shellcheck disable=SC2086
    imagen "$trabajo/caso-entrada" "$magia" "$ancho" "$alto" $6
    # shellcheck disable=SC2086
    imagen "$trabajo/caso-esperada" "$magia" "$ancho" "$alto" $7
    revisar "$descripcion" tres_versiones_dan "$filtro" \
        "$trabajo/caso-entrada" "$trabajo/caso-esperada"
}

# La salida paralela con 1 y con 8 hilos es idéntica byte a byte a la
# secuencial.
igual_con_1_y_8_hilos() {
    local filtro="$1" entrada="$2" h
    ./motor "$filtro" "$entrada" "$trabajo/ref" --secuencial || return 1
    for h in 1 8; do
        OMP_NUM_THREADS="$h" ./motor "$filtro" "$entrada" "$trabajo/h$h" || return 1
        ./comparar "$trabajo/h$h" "$trabajo/ref" || return 1
    done
}

echo "Salida esperada, calculada aparte:"
./motor gris tests/datos/entrada.ppm "$trabajo/gris.pgm"
revisar "gris sobre la imagen de prueba" ./comparar "$trabajo/gris.pgm" tests/datos/gris.pgm
./motor caja tests/datos/entrada.ppm "$trabajo/caja.ppm"
revisar "caja sobre la imagen de prueba" ./comparar "$trabajo/caja.ppm" tests/datos/caja.ppm

echo "Gaussiano sobre casos calculados a mano (secuencial, 1 y 8 hilos):"
# Un impulso de 160 en el centro: cada salida es 160 * k_i * k_j, con
# k = [1 4 6 4 1]/16. En el centro 160 * 36/256 = 22.5, que sube a 23 por la
# regla del empate; 160 * 4/256 = 2.5 sube a 3.
caso "impulso en 7x7, empates hacia arriba" gaussiano P5 7 7 \
    "0 0 0 0 0 0 0  0 0 0 0 0 0 0  0 0 0 0 0 0 0  0 0 0 160 0 0 0
     0 0 0 0 0 0 0  0 0 0 0 0 0 0  0 0 0 0 0 0 0" \
    "0 0 0 0 0 0 0  0 1 3 4 3 1 0  0 3 10 15 10 3 0  0 4 15 23 15 4 0
     0 3 10 15 10 3 0  0 1 3 4 3 1 0  0 0 0 0 0 0 0"
# Un impulso de 128 en la esquina: con bordes por repetición, las posiciones
# -2, -1 y 0 caen sobre la columna 0, así que pesa (1+4+6)/16 en cada eje y
# O(0,0) = 128 * 121/256 = 60.5, que sube a 61.
caso "impulso en la esquina, bordes por repetición" gaussiano P5 5 5 \
    "128 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 0 0 0" \
    "61 28 6 0 0  28 13 3 0 0  6 3 1 0 0  0 0 0 0 0  0 0 0 0 0"
caso "imagen de color de 2x2, cada canal por separado" gaussiano P6 2 2 \
    "255 0 0  0 255 0  0 0 255  255 255 255" \
    "145 80 80  110 175 80  110 80 175  145 175 175"
caso "imagen de 1x1 queda igual" gaussiano P5 1 1 "99" "99"

echo "Sobel sobre casos calculados a mano (secuencial, 1 y 8 hilos):"
# Un escalón vertical de 0 a 10: gx = 4 * 10 en las dos columnas del borde,
# gy = 0. En los extremos la columna repetida anula la diferencia.
caso "escalón vertical" sobel P5 4 3 \
    "0 0 10 10  0 0 10 10  0 0 10 10" \
    "0 40 40 0  0 40 40 0  0 40 40 0"
# Con un escalón de 255, gx = 1020: la magnitud se satura a 255.
caso "magnitud saturada a 255" sobel P5 4 1 "0 0 255 255" "0 255 255 0"
# Un solo píxel de 10 en la esquina: en (1,1) gx = gy = 10 y la magnitud es
# 14.14, que baja a 14; en (2,2) la fila y la columna repetidas dan
# gx = gy = 30 y la magnitud es 42.43, que baja a 42.
caso "gradiente diagonal y raíz redondeada" sobel P5 3 3 \
    "0 0 0  0 0 0  0 0 10" \
    "0 0 0  0 14 32  0 32 42"
caso "imagen de 1x1 da gradiente cero" sobel P5 1 1 "99" "0"

echo "Ecualización y Otsu sobre casos calculados a mano (secuencial, 1 y 8 hilos):"
# h(50)=2, h(100)=1, h(200)=1; c_min = 2 y N = 4. El nivel 100 va a
# (3-2)/(4-2) * 255 = 127.5, que sube a 128.
caso "ecualización de 2x2" ecualizar P5 2 2 "50 50 100 200" "0 0 128 255"
caso "ecualización de un solo nivel deja la imagen igual" ecualizar P5 3 1 \
    "77 77 77" "77 77 77"
# Dos grupos, {10, 20} y {200, 210}: cualquier umbral entre 20 y 199 separa
# igual, y el empate se resuelve con el más bajo, t* = 20.
caso "Otsu con dos grupos de niveles" otsu P5 4 1 "10 20 200 210" "0 0 255 255"
caso "Otsu con el histograma compartido da lo mismo" otsu_compartido P5 4 1 \
    "10 20 200 210" "0 0 255 255"
# Sin dos clases no hay varianza entre clases: t* = 0 y todo lo que esté por
# encima de 0 queda en 255.
caso "Otsu sobre un solo nivel" otsu P5 3 1 "77 77 77" "255 255 255"

echo "Gaussiano separable contra la forma directa de 5x5:"
./generar "$trabajo/grande.ppm" 512 512 > /dev/null
./motor gris "$trabajo/grande.ppm" "$trabajo/grande.pgm"
for entrada in grande.ppm grande.pgm; do
    ./motor gaussiano "$trabajo/$entrada" "$trabajo/sep-$entrada" --secuencial
    ./motor gaussiano_directo "$trabajo/$entrada" "$trabajo/dir-$entrada" --secuencial
    revisar "separable idéntico a directo sobre $entrada" \
        ./comparar "$trabajo/sep-$entrada" "$trabajo/dir-$entrada"
done

echo "Paralelo con 1 y 8 hilos contra secuencial, imagen de 512x512:"
for filtro in gris caja gaussiano gaussiano_directo gris,gaussiano,sobel,otsu; do
    revisar "$filtro idéntico" igual_con_1_y_8_hilos "$filtro" "$trabajo/grande.ppm"
done
for filtro in caja gaussiano sobel ecualizar otsu otsu_compartido; do
    revisar "$filtro idéntico sobre grises" igual_con_1_y_8_hilos "$filtro" "$trabajo/grande.pgm"
done

echo "Paralelo contra secuencial con tamaños que no se reparten parejo:"
# 1x1, una sola fila, una sola columna, menos filas que hilos y un tamaño
# impar: los bloques de filas quedan desparejos o hay hilos sin trabajo.
for tam in "1 1" "9 1" "1 9" "2 2" "5 3" "33 17" "513 257"; do
    read -r ancho alto <<< "$tam"
    ./generar "$trabajo/borde.ppm" "$ancho" "$alto" > /dev/null
    ./motor gris "$trabajo/borde.ppm" "$trabajo/borde.pgm"
    revisar "cadena completa idéntica en ${ancho}x${alto}" \
        igual_con_1_y_8_hilos gris,gaussiano,sobel,otsu "$trabajo/borde.ppm"
    for filtro in gaussiano sobel ecualizar otsu; do
        revisar "$filtro idéntico en ${ancho}x${alto}" \
            igual_con_1_y_8_hilos "$filtro" "$trabajo/borde.pgm"
    done
done

echo "Lectura y escritura:"
./motor gris tests/datos/gris.pgm "$trabajo/vuelta.pgm" 2> "$trabajo/err.txt"
if grep -q "tres canales" "$trabajo/err.txt"; then
    echo "  ok    gris rechaza una imagen de un canal"
else
    echo "  FALLA gris debería rechazar una imagen de un canal"
    fallos=$((fallos + 1))
fi
./motor caja tests/datos/gris.pgm "$trabajo/caja1.pgm"
revisar "caja sobre un canal escribe P5" bash -c \
    "head -c 2 '$trabajo/caja1.pgm' | grep -q P5"
./motor gaussiano tests/datos/entrada.ppm "$trabajo/gauss3.ppm"
revisar "gaussiano sobre color escribe P6" bash -c \
    "head -c 2 '$trabajo/gauss3.ppm' | grep -q P6"

echo "Filtro desconocido:"
# El motor sale con código 1 al rechazar la cadena, así que su salida se
# recoge antes de buscar en ella: con pipefail, la tubería heredaría ese
# código y la prueba fallaría por el motivo contrario al que busca.
queja=$(./motor nosexiste tests/datos/entrada.ppm "$trabajo/x" 2>&1 || true)
if printf '%s' "$queja" | grep -q "desconocido"; then
    echo "  ok    la cadena con un filtro inexistente se rechaza"
else
    echo "  FALLA una cadena con un filtro inexistente debería rechazarse"
    fallos=$((fallos + 1))
fi

echo "Cadenas que no se pueden aplicar:"
for regla in "sobel:un canal" "gris,gris:tres canales" "otsu:un canal" \
    "otsu_compartido:un canal" "gaussiano,sobel:un canal"; do
    cadena="${regla%%:*}"
    espera="${regla##*:}"
    queja=$(./motor "$cadena" tests/datos/entrada.ppm "$trabajo/x" 2>&1 || true)
    if printf '%s' "$queja" | grep -q "$espera"; then
        echo "  ok    $cadena se rechaza antes de aplicar nada"
    else
        echo "  FALLA $cadena debería rechazarse: $queja"
        fallos=$((fallos + 1))
    fi
done
queja=$(./motor ecualizar tests/datos/entrada.ppm "$trabajo/x" 2>&1 || true)
if printf '%s' "$queja" | grep -q "un canal"; then
    echo "  ok    ecualizar se rechaza antes de aplicar nada"
else
    echo "  FALLA ecualizar debería rechazarse: $queja"
    fallos=$((fallos + 1))
fi

echo "Cadena completa en el motor y en el arnés:"
./motor gris,caja tests/datos/entrada.ppm "$trabajo/cadena-motor.pgm"
./motor gris tests/datos/entrada.ppm "$trabajo/paso1.pgm"
./motor caja "$trabajo/paso1.pgm" "$trabajo/paso2.pgm"
revisar "gris,caja en una orden es igual a aplicarlos uno por uno" \
    ./comparar "$trabajo/cadena-motor.pgm" "$trabajo/paso2.pgm"
./motor gris,gaussiano,sobel,otsu tests/datos/entrada.ppm "$trabajo/cadena4.pgm"
./motor gaussiano "$trabajo/paso1.pgm" "$trabajo/paso2g.pgm"
./motor sobel "$trabajo/paso2g.pgm" "$trabajo/paso3.pgm"
./motor otsu "$trabajo/paso3.pgm" "$trabajo/paso4.pgm"
revisar "gris,gaussiano,sobel,otsu en una orden es igual a uno por uno" \
    ./comparar "$trabajo/cadena4.pgm" "$trabajo/paso4.pgm"
revisar "la salida de la cadena completa es binaria" bash -c \
    "tail -c +\$(( \$(head -3 '$trabajo/cadena4.pgm' | wc -c) + 1 )) '$trabajo/cadena4.pgm' \
     | od -An -tu1 -v | tr -s ' ' '\n' | grep -v '^\$' | grep -qvE '^(0|255)\$' && exit 1 || exit 0"
revisar "el arnés acepta la cadena y la registra como \"cadena\"" bash -c \
    "./arnes gris,caja tests/datos/entrada.ppm 2 2>/dev/null | grep -q '^cadena,'"
revisar "el arnés mide la cadena completa del lote" bash -c \
    "./arnes gris,gaussiano,sobel,otsu tests/datos/entrada.ppm 2 2>/dev/null | grep -q '^cadena,'"

echo
if [ "$fallos" -eq 0 ]; then
    echo "todas las pruebas pasaron"
else
    echo "$fallos prueba(s) fallaron"
fi
exit "$fallos"
