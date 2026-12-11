# El motor

El motor está en [`motor/src/filtros.cpp`](../motor/src/filtros.cpp). Cada filtro
tiene una versión secuencial y una paralela con OpenMP, y la cadena del lote es
`gris,gaussiano,sobel,otsu`. Este archivo explica cómo quedó cada filtro, las
convenciones que lo hacen comparable byte a byte, cómo se repartió cada uno entre
hilos y cómo se prueba la corrección. Las mediciones, el perfilado y la
optimización de localidad están en las secciones del final.

## 1. Convenciones comunes

Las tres convenciones del enunciado (sección 2.8) se cumplen en todos los filtros
con dos funciones de [`imagen.hpp`](../motor/src/imagen.hpp) que ya traía el
repositorio:

| Convención | Cómo queda en el código |
|---|---|
| Bordes por repetición del píxel más cercano | `recortar(v, limite)` lleva cada coordenada de la vecindad a $[0, W-1]$ o $[0, H-1]$. La salida tiene siempre el mismo tamaño que la entrada. |
| Suma en `double` y redondeo al final | Las sumas ponderadas se acumulan en `double` y el byte sale de `redondear(v)`, que calcula $\lfloor v + 0{,}5 \rfloor$ (empates hacia arriba) y satura a $[0, 255]$. |
| Reducciones sobre enteros | El histograma cuenta en `unsigned long long` y Otsu acumula $n_0$ y $\sum v\,h(v)$ en `long long`: el resultado no depende del orden en que sumen los hilos. |

**Una fila por función.** Cada filtro nuevo está escrito como una función que
calcula *una fila* de la salida (`gaussiano_horizontal_fila`,
`gaussiano_vertical_fila`, `gaussiano_directo_fila`, `sobel_fila`,
`aplicar_tabla_fila`). La versión secuencial la llama en un ciclo simple y la
paralela en un `#pragma omp parallel for`. Las dos hacen las mismas operaciones
en el mismo orden para cada píxel, y por eso la salida paralela es idéntica a la
secuencial para cualquier número de hilos, sin depender de que el compilador
haga lo mismo con dos copias del código.

## 2. Los filtros nuevos

### 2.1 Desenfoque gaussiano separable

Núcleo binomial $k = \frac{1}{16}[1\ 4\ 6\ 4\ 1]$, primero en horizontal sobre la
entrada y después en vertical sobre el resultado:

$$
T(x,y) = \sum_{i=-2}^{2} k_i\, I(x+i,\,y)
\qquad
O(x,y) = \operatorname{redondeo}\!\left(\sum_{j=-2}^{2} k_j\, T(x,\,y+j)\right)
$$

- La imagen intermedia $T$ es un `std::vector<double>` del tamaño de la imagen y
  **no se redondea**: solo se redondea la salida final.
- Funciona igual con uno o tres canales: en una imagen de color cada canal se
  filtra por separado. En la cadena del lote recibe la imagen en grises.
- **Exactitud.** Los pesos $1/16$, $4/16$ y $6/16$ son fracciones diádicas y se
  representan sin error en `double`. $T$ queda con denominador 16 y $O$ con
  denominador 256, así que todas las sumas son exactas. Por eso la forma
  separable y la directa de 5×5 dan **exactamente** el mismo resultado, y las
  pruebas lo comprueban byte a byte.

**La forma directa de 5×5** (`gaussiano_directo`) aplica la máscara completa
$k_j k_i$: 25 multiplicaciones por píxel contra las 10 de la separable. Está en
la cadena con el nombre `gaussiano_directo` para que el arnés la mida igual que a
la separable:

```bash
HILOS=1 bash motor/bench/medir.sh /tmp/medicion.ppm gaussiano gaussiano_directo
```

**Memoria.** $T$ en `double` ocupa 8 bytes por componente. Con la imagen de
medición de 4096×4096 en color son $4096 \cdot 4096 \cdot 3 \cdot 8 \approx 403$ MB,
mucho más de lo que cabe en cualquier caché. Esa es la razón de que la pasada
vertical sea la que castiga la localidad: cada fila de salida lee cinco filas de
$T$ que ya salieron de la caché cuando la pasada horizontal terminó. Fusionar
las dos pasadas para que el intermedio quepa en caché es una de las
optimizaciones de localidad que permite el enunciado.

### 2.2 Sobel y magnitud del gradiente

$$
O(x,y) = \min\!\left(255,\ \operatorname{redondeo}\sqrt{g_x^2 + g_y^2}\right)
$$

- $g_x$ y $g_y$ se calculan **en el mismo recorrido** de la vecindad de 3×3: la
  función toma tres punteros a las filas $y-1$, $y$ y $y+1$ (recortadas al
  borde) y lee cada vecino una sola vez para las dos máscaras.
- $g_x$ y $g_y$ son enteros (a lo sumo $4 \cdot 255 = 1020$ en valor absoluto), así
  que la única operación en coma flotante es la raíz cuadrada. El
  $\min(255, \cdot)$ lo hace la saturación de `redondear()`.
- Exige una imagen de un canal.

### 2.3 Histograma

Hay tres versiones, declaradas en [`filtros.hpp`](../motor/src/filtros.hpp) para
poder medirlas por separado:

| Función | Cómo cuenta |
|---|---|
| `histograma_secuencial` | Un recorrido de la imagen sobre un arreglo de 256 contadores. |
| `histograma_compartido` | `omp parallel for` por filas sobre **un solo** arreglo, con `#pragma omp atomic` en cada incremento. |
| `histograma_privado` | Cada hilo cuenta en su propio arreglo, declarado dentro de la región paralela, y al final suma sus 256 contadores al global dentro de un `critical`. |

La versión compartida es correcta pero no escala: todos los hilos escriben en los
mismos 256 contadores (2 KB, 32 líneas de caché), así que cada `atomic` compite
por una línea que otro núcleo acaba de modificar y el recorrido queda
prácticamente serializado. En la privada cada hilo solo escribe en su arreglo
mientras recorre la imagen.

**False sharing.** Los histogramas privados son variables locales de la región
paralela, así que cada uno vive en la pila de su hilo: están en zonas de memoria
distintas y no comparten líneas de caché, de modo que no hay false sharing
mientras se cuenta. La única escritura compartida es la suma final, que son 256
sumas por hilo dentro del `critical`, nada frente a los millones de píxeles.

Para comparar las dos versiones con el mismo arnés está el filtro
`otsu_compartido`: es Otsu con el histograma compartido. La binarización es la
misma en los dos, así que la diferencia de tiempo entre `otsu` y
`otsu_compartido` es la del histograma.

### 2.4 Ecualización

Con $c(v) = \sum_{u \le v} h(u)$, $c_{\min}$ el primer acumulado distinto de cero y
$N = W \cdot H$:

$$
O(x,y) = \operatorname{redondeo}\!\left(\frac{c(I(x,y)) - c_{\min}}{N - c_{\min}} \cdot 255\right)
$$

- La fórmula se evalúa una sola vez por nivel, en una **tabla de 256 entradas**
  armada en secuencial a partir del histograma; después la imagen se recorre
  aplicando la tabla, que es un map.
- **Imagen de un solo nivel.** Si todos los píxeles son iguales, $N = c_{\min}$ y la
  fórmula queda $0/0$. En ese caso no hay contraste que redistribuir y la imagen
  sale igual a la entrada. Es una decisión nuestra, porque el enunciado no fija
  este caso.

### 2.5 Umbral de Otsu

$$
\sigma_B^2(t) = \omega_0(t)\,\omega_1(t)\,\bigl(\mu_0(t) - \mu_1(t)\bigr)^2
\qquad
t^* = \arg\max_{0 \le t < 255} \sigma_B^2(t)
$$

- Se calcula el histograma (privado en la versión paralela) y después
  `umbral_otsu` barre los 255 umbrales **en secuencial**, llevando $n_0(t)$ y
  $\sum_{v \le t} v\,h(v)$ en enteros. $\omega_1 = 1 - \omega_0$ como en el enunciado.
- Si una de las dos clases está vacía, $\sigma_B^2 = 0$.
- **Empates:** con la comparación estricta `>` se queda el umbral más bajo. Por
  ejemplo, con los niveles $\{10, 20, 200, 210\}$ todos los umbrales entre 20 y 199
  separan igual, y $t^* = 20$.
- La salida es $0$ si $I(x,y) \le t^*$ y $255$ si no, aplicada con una tabla como
  la ecualización.
- **Imagen de un solo nivel:** ningún umbral separa dos clases, todas las
  varianzas son 0 y queda $t^* = 0$.

## 3. Paralelización con OpenMP

| Filtro | Patrón | Directiva |
|---|---|---|
| Gaussiano separable | stencil en dos pasadas | Una región `omp parallel` con dos `omp for schedule(static)` sobre las filas, uno por pasada |
| Gaussiano directo 5×5 | stencil | `omp parallel for schedule(static)` sobre las filas |
| Sobel | stencil | `omp parallel for schedule(static)` sobre las filas |
| Histograma | reducción | Histograma privado por hilo (`omp for nowait`) y suma final en `omp critical` |
| Ecualización | reducción + map | Histograma privado; tabla en secuencial; aplicación de la tabla con `omp parallel for` |
| Otsu | reducción + barrido + map | Histograma privado; barrido de umbrales **secuencial**; binarización con `omp parallel for` |

**Por qué se reparten las filas y no las columnas.** La imagen está guardada por
filas: los píxeles de una fila son contiguos en memoria. Si cada hilo recibe un
bloque de filas, recorre memoria contigua, aprovecha cada línea de caché de 64
bytes completa y el prefetcher adivina lo que sigue. Además dos hilos escriben en
zonas de la salida separadas por bloques enteros de filas, así que solo pueden
compartir una línea de caché en la frontera entre bloques. Repartir por columnas
haría lo contrario: cada hilo saltaría $W$ bytes de una fila a la siguiente, usaría
un pedazo de cada línea que trae, y hilos vecinos escribirían píxeles contiguos
de la misma línea de salida (false sharing en la escritura).

**Por qué `schedule(static)`.** Todas las filas cuestan lo mismo (el mismo número
de operaciones por píxel, y los bordes solo cambian qué índice se lee), así que no
hay desbalance que corregir con `dynamic` o `guided`, que además pagan una
sincronización por cada bloque que reparten. `static` da a cada hilo un solo
bloque contiguo de $H/p$ filas, que es lo mejor para la localidad.

**La barrera del gaussiano.** La fila $y$ de la pasada vertical lee las filas
$y-2 \dots y+2$ de $T$, que pueden haber sido escritas por otro hilo. La barrera
implícita al final del primer `omp for` garantiza que toda $T$ está escrita
antes de empezar la pasada vertical. Las dos pasadas comparten una sola región
paralela para no crear el equipo de hilos dos veces. Comprobamos que la barrera
hace falta: al quitarla con `nowait`, la prueba byte a byte falló
(`difieren en el byte 49167: 30 y 18`) en una de tres corridas con 8 hilos.

**Lo que queda secuencial.** El barrido de los 255 umbrales de Otsu y el armado de
la tabla de ecualización: son 256 pasos de aritmética frente a $W \cdot H$ píxeles.
La fracción que representa en el tiempo total se estima con la Ley de Amdahl en
la sección de mediciones.

## 4. Corrección: salida paralela idéntica a la secuencial

Las pruebas están en [`motor/tests/pruebas.sh`](../motor/tests/pruebas.sh) y corren
con `make -C motor test` (el mismo comando del flujo de Actions). Cubren:

1. **Salida correcta en casos calculados a mano**, con la versión secuencial y la
   paralela con 1 y con 8 hilos:
   - Gaussiano: impulso de 160 en el centro de 7×7 ($160 \cdot 36/256 = 22{,}5 \to 23$,
     empate hacia arriba), impulso de 128 en la esquina ($128 \cdot 121/256 = 60{,}5 \to 61$,
     bordes por repetición), imagen de color 2×2 e imagen de 1×1.
   - Sobel: escalón vertical ($g_x = 40$), saturación a 255, gradiente diagonal
     con la raíz redondeada ($\sqrt{200} = 14{,}14 \to 14$) e imagen de 1×1.
   - Ecualización de 2×2 con el empate $127{,}5 \to 128$ y de una imagen de un
     solo nivel.
   - Otsu con dos grupos de niveles (empate resuelto en $t^* = 20$), Otsu con el
     histograma compartido y Otsu sobre un solo nivel.
2. **Separable igual a la forma directa de 5×5** sobre una imagen de 512×512 en
   color y en grises.
3. **Paralelo con 1 y con 8 hilos idéntico byte a byte al secuencial** en cada
   filtro (gaussiano, gaussiano directo, Sobel, ecualización, Otsu con
   histograma privado y compartido) y en la cadena completa
   `gris,gaussiano,sobel,otsu`, sobre 512×512.
4. **Tamaños que no se reparten parejo**: 1×1, 9×1, 1×9, 2×2, 5×3, 33×17 y
   513×257, donde hay menos filas que hilos o los bloques quedan desparejos.
5. **La cadena en una orden es igual a aplicar los filtros uno por uno**, y la
   salida de la cadena completa solo tiene los valores 0 y 255.

Además, durante el desarrollo comparamos la salida del motor contra una
implementación aparte en Python con aritmética exacta (`fractions.Fraction`)
sobre imágenes de 97×61 y 513×257: los cuatro filtros coincidieron byte a byte.

## 5. Máquina de las mediciones

## 6. Mediciones: tiempo, speedup y eficiencia

## 7. Gaussiano separable contra directo

## 8. Histograma compartido contra privado

## 9. Fracción secuencial de Otsu (Ley de Amdahl)

## 10. Perfilado

## 11. Optimización de localidad
