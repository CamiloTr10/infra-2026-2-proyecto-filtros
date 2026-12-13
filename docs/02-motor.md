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

**Memoria.** La versión secuencial guarda $T$ completa. En `double` ocupa 8 bytes
por componente: con la imagen de medición de 4096×4096 en color son
$4096 \cdot 4096 \cdot 3 \cdot 8 \approx 403$ MB, mucho más de lo que cabe en caché.
La versión paralela ya no la guarda completa: cada hilo mantiene un anillo con las
5 filas de $T$ que necesita (ver [Optimización de localidad](#11-optimización-de-localidad)).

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
| Gaussiano separable | stencil en dos pasadas fusionadas | Una región `omp parallel` con un `omp for schedule(static)` sobre las filas y un anillo de 5 filas por hilo |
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

**El gaussiano sin barrera.** Cada hilo calcula en su propio anillo las filas de
$T$ que lee su pasada vertical, incluidas las 2 de arriba y las 2 de abajo de su
bloque. Como ningún hilo lee datos escritos por otro, no hace falta una barrera
entre las dos pasadas. El costo es recalcular esas filas de borde.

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

| Componente | Detalle |
|---|---|
| Procesador | AMD Ryzen 3 2200G, 4 núcleos físicos, 1 hilo por núcleo (sin SMT) |
| Memoria visible en WSL | 7,2 GiB de RAM y 2 GiB de swap |
| Sistema | Ubuntu sobre WSL2 en Windows, kernel 6.6.87.2-microsoft-standard-WSL2 |
| Compilador | g++ 15.2.0, con `-std=c++17 -O2 -fopenmp` |

Las mediciones se tomaron con las demás aplicaciones cerradas. Como el procesador
tiene 4 núcleos y 4 hilos, las corridas con 8 hilos ponen dos hilos de OpenMP por
núcleo (sobresuscripción).

## 6. Mediciones: tiempo, speedup y eficiencia

Imagen de 4096×4096, con 1, 2, 4 y 8 hilos. Cada caso se corre 5 veces: la primera
es de calentamiento y se reporta la mediana de las otras 4. No se mide la lectura
ni la escritura de la imagen. Gaussiano y cadena usan la imagen en color; Sobel y
Otsu, la imagen en grises. Los datos están en [motor.csv](../mediciones/motor.csv).

$$
S_p = \frac{T_1}{T_p} \qquad E_p = \frac{S_p}{p}
$$

| Filtro | Hilos | Mediana (ms) | Speedup | Eficiencia |
|---|---|---|---|---|
| Gaussiano | 1 | 534,0 | 1,00 | 1,00 |
| Gaussiano | 2 | 318,6 | 1,68 | 0,84 |
| Gaussiano | 4 | 204,7 | 2,61 | 0,65 |
| Gaussiano | 8 | 212,6 | 2,51 | 0,31 |
| Sobel | 1 | 108,4 | 1,00 | 1,00 |
| Sobel | 2 | 68,6 | 1,58 | 0,79 |
| Sobel | 4 | 49,4 | 2,20 | 0,55 |
| Sobel | 8 | 55,8 | 1,94 | 0,24 |
| Otsu | 1 | 62,2 | 1,00 | 1,00 |
| Otsu | 2 | 52,8 | 1,18 | 0,59 |
| Otsu | 4 | 40,6 | 1,53 | 0,38 |
| Otsu | 8 | 41,9 | 1,48 | 0,19 |
| Cadena completa | 1 | 455,4 | 1,00 | 1,00 |
| Cadena completa | 2 | 271,8 | 1,68 | 0,84 |
| Cadena completa | 4 | 177,9 | 2,56 | 0,64 |
| Cadena completa | 8 | 200,0 | 2,28 | 0,28 |

![Speedup](../mediciones/speedup.png)

Las series `_antes` de la gráfica son las mediciones previas a la optimización de
la sección 11.

Ningún filtro escala de forma lineal. Son filtros que hacen poco cálculo por byte
leído, así que los hilos compiten por el acceso a memoria, y crear y sincronizar
el equipo de hilos pesa más cuanto más corto es el filtro. El mejor resultado se
alcanza casi siempre con 4 hilos, uno por núcleo. Con 8 no hay más núcleos que
usar y el cambio entre hilos agrega costo.

## 7. Gaussiano separable contra directo

Con 1 hilo, la forma directa de 5×5 tardó 1503,5 ms y la separable 534,0 ms: la
separable es **2,82 veces** más rápida. En multiplicaciones por píxel la relación
teórica es 25 / 10 = 2,5, pero el tiempo real también depende de las sumas, del
recorte de bordes y de los accesos a memoria. Antes de la optimización de
localidad la separable tardaba 953,4 ms y la ventaja era de solo 1,58 veces: la
imagen intermedia completa desperdiciaba buena parte del ahorro de operaciones.
Las dos formas dan la misma imagen byte a byte (lo comprueban las pruebas).

## 8. Histograma compartido contra privado

| Hilos | Otsu privado (ms) | Otsu compartido (ms) | Compartido / privado |
|---|---|---|---|
| 1 | 62,2 | 138,4 | 2,23 |
| 2 | 52,8 | 94,3 | 1,79 |
| 4 | 40,6 | 83,2 | 2,05 |
| 8 | 41,9 | 86,5 | 2,06 |

El histograma privado es más rápido en todos los casos. Ya con 1 hilo la versión
compartida tarda más del doble, que es el costo de hacer una operación atómica por
píxel. Con varios hilos, además, todos compiten por los mismos 256 contadores y
sus líneas de caché. El speedup de la versión compartida parece parecido o mejor,
pero parte de un tiempo base mucho peor. La privada solo sincroniza al final, con
256 sumas por hilo.

## 9. Fracción secuencial de Otsu (Ley de Amdahl)

La fracción secuencial experimental de Karp-Flatt es

$$
f = \frac{1/S_p - 1/p}{1 - 1/p}
$$

| Hilos | Speedup de Otsu | f |
|---|---|---|
| 2 | 1,18 | 0,698 |
| 4 | 1,53 | 0,536 |
| 8 | 1,48 | 0,627 |

Con $f = 0{,}536$ (4 hilos), la Ley de Amdahl $S_p = 1 / (f + (1 - f)/p)$ da un
techo de $S_{max} = 1/f \approx 1{,}87$.

Esa $f$ no corresponde solo al código secuencial. El barrido de los 255 umbrales
es un trabajo muy pequeño frente a los millones de píxeles. La métrica también
absorbe el costo de crear las regiones paralelas y la competencia por memoria,
que pesan mucho en un filtro de apenas 62 ms. Que $f$ cambie con el número de
hilos es señal de esa sobrecarga.

## 10. Perfilado

Se usó `callgrind` sobre la cadena completa, en secuencial, con una imagen de
1024×1024, antes de optimizar:

```bash
valgrind --tool=callgrind --callgrind-out-file=/tmp/callgrind.out ./motor/motor gris,gaussiano,sobel,otsu /tmp/perfil.ppm /tmp/perfil.pgm --secuencial
```

| Función | Instrucciones ejecutadas |
|---|---|
| `gaussiano_horizontal_fila` | 40,35 % |
| `gaussiano_vertical_fila` | 21,35 % |
| `sobel_fila` | 17,14 % |
| `gris_secuencial` | 14,46 % |
| `otsu_secuencial` | 2,29 % |

El gaussiano suma 61,7 % de las instrucciones, por eso fue el filtro elegido para
optimizar. Perfiles completos: [antes](../mediciones/perfil-callgrind.txt) y
[después](../mediciones/perfil-callgrind-despues.txt).

## 11. Optimización de localidad

El gaussiano era el filtro más costoso y escalaba poco: con 4 hilos llegaba a un
speedup de 1,58 y con 8 no mejoraba. La versión original escribía una imagen
intermedia en `double` de unos 403 MB y después la volvía a leer desde RAM en la
pasada vertical.

Ahora cada hilo guarda solo las 5 filas horizontales que necesita, en un anillo de
unos 480 KB (imagen en color), y hace la pasada vertical apenas las tiene. A
cambio recalcula las filas de borde de su bloque.

| Caso | Hilos | Antes (ms) | Después (ms) | Mejora |
|---|---|---|---|---|
| Gaussiano | 1 | 953,4 | 534,0 | 1,79× |
| Gaussiano | 2 | 723,6 | 318,6 | 2,27× |
| Gaussiano | 4 | 604,4 | 204,7 | 2,95× |
| Gaussiano | 8 | 610,6 | 212,6 | 2,87× |
| Cadena completa | 1 | 597,9 | 455,4 | 1,31× |
| Cadena completa | 2 | 410,5 | 271,8 | 1,51× |
| Cadena completa | 4 | 332,5 | 177,9 | 1,87× |
| Cadena completa | 8 | 343,6 | 200,0 | 1,72× |

El total de instrucciones casi no cambió (de 275,6 a 268,2 millones en el perfil),
pero el tiempo bajó mucho: la ganancia viene del uso de la memoria y no de hacer
menos cálculo. El speedup del gaussiano con 4 hilos subió de 1,58 a 2,61. La salida
sigue siendo idéntica byte a byte (`make -C motor test`).
