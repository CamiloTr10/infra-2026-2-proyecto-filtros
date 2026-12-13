#include "filtros.hpp"

#include <cmath>
#include <sstream>
#include <stdexcept>

Imagen gris_secuencial(const Imagen& e) {
    if (e.canales != 3) throw std::runtime_error("gris espera una imagen de tres canales");
    Imagen s;
    s.ancho = e.ancho;
    s.alto = e.alto;
    s.canales = 1;
    s.datos.resize(static_cast<std::size_t>(e.ancho) * e.alto);
    for (int y = 0; y < e.alto; ++y) {
        for (int x = 0; x < e.ancho; ++x) {
            const double v = 0.299 * e.en(x, y, 0) + 0.587 * e.en(x, y, 1) + 0.114 * e.en(x, y, 2);
            s.poner(x, y, 0, redondear(v));
        }
    }
    return s;
}

Imagen gris_paralelo(const Imagen& e) {
    if (e.canales != 3) throw std::runtime_error("gris espera una imagen de tres canales");
    Imagen s;
    s.ancho = e.ancho;
    s.alto = e.alto;
    s.canales = 1;
    s.datos.resize(static_cast<std::size_t>(e.ancho) * e.alto);
    // Cada fila es independiente de las demás: no hay nada que compartir
    // entre hilos ni dependencias entre iteraciones.
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) {
        for (int x = 0; x < e.ancho; ++x) {
            const double v = 0.299 * e.en(x, y, 0) + 0.587 * e.en(x, y, 1) + 0.114 * e.en(x, y, 2);
            s.poner(x, y, 0, redondear(v));
        }
    }
    return s;
}

namespace {

// El promedio de la vecindad de 3x3 de un canal, con las coordenadas
// recortadas al rectángulo de la imagen.
double promedio_vecindad(const Imagen& e, int x, int y, int c) {
    double suma = 0.0;
    for (int j = -1; j <= 1; ++j) {
        const int fila = recortar(y + j, e.alto);
        for (int i = -1; i <= 1; ++i) {
            suma += e.en(recortar(x + i, e.ancho), fila, c);
        }
    }
    return suma / 9.0;
}

}  // namespace

Imagen caja_secuencial(const Imagen& e) {
    Imagen s = e;
    for (int y = 0; y < e.alto; ++y) {
        for (int x = 0; x < e.ancho; ++x) {
            for (int c = 0; c < e.canales; ++c) {
                s.poner(x, y, c, redondear(promedio_vecindad(e, x, y, c)));
            }
        }
    }
    return s;
}

Imagen caja_paralelo(const Imagen& e) {
    Imagen s = e;
    // El ciclo externo recorre filas y el interno columnas, que es el orden
    // en que la imagen está en memoria. Repartir por filas deja a cada hilo
    // con una banda contigua.
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) {
        for (int x = 0; x < e.ancho; ++x) {
            for (int c = 0; c < e.canales; ++c) {
                s.poner(x, y, c, redondear(promedio_vecindad(e, x, y, c)));
            }
        }
    }
    return s;
}

// ---------------------------------------------------------------------------
// Herramientas comunes de los filtros nuevos.
//
// Cada filtro nuevo está escrito como una función que procesa UNA fila de la
// salida. La versión secuencial y la paralela llaman exactamente a la misma
// función y solo difieren en quién recorre las filas: un ciclo simple o un
// "omp parallel for". Así las dos hacen las mismas operaciones en el mismo
// orden para cada píxel, que es lo que garantiza la igualdad byte a byte.
// ---------------------------------------------------------------------------

namespace {

// Una imagen del mismo tamaño que la entrada, con los canales pedidos y los
// píxeles en cero.
Imagen vacia_como(const Imagen& e, int canales) {
    Imagen s;
    s.ancho = e.ancho;
    s.alto = e.alto;
    s.canales = canales;
    s.datos.resize(static_cast<std::size_t>(e.ancho) * e.alto * canales);
    return s;
}

void exigir_un_canal(const Imagen& e, const char* filtro) {
    if (e.canales != 1) {
        throw std::runtime_error(std::string(filtro) + " espera una imagen de un canal");
    }
}

std::size_t paso_fila(const Imagen& e) {
    return static_cast<std::size_t>(e.ancho) * e.canales;
}

const unsigned char* fila_de(const Imagen& e, int y) {
    return e.datos.data() + static_cast<std::size_t>(y) * paso_fila(e);
}

unsigned char* fila_de(Imagen& e, int y) {
    return e.datos.data() + static_cast<std::size_t>(y) * paso_fila(e);
}

// --- Gaussiano ---------------------------------------------------------------

// El núcleo binomial [1 4 6 4 1]/16. Los cinco pesos son fracciones con
// denominador 16, que se representan exactas en double: ninguna suma
// ponderada de bytes con estos pesos pierde precisión, ni en la forma
// separable ni en la directa.
constexpr int RADIO = 2;
constexpr int TAPS = 2 * RADIO + 1;
constexpr double K[TAPS] = {1.0 / 16.0, 4.0 / 16.0, 6.0 / 16.0, 4.0 / 16.0, 1.0 / 16.0};

// Pasada horizontal sobre la fila y: T(x, y) = sum_i k_i I(x + i, y). La
// imagen intermedia T se guarda en double, sin redondear, como pide el
// enunciado; así el resultado separable no arrastra un redondeo intermedio.
void gaussiano_horizontal_fila(const Imagen& e, double* destino, int y) {
    const int w = e.ancho;
    const int c_total = e.canales;
    const unsigned char* fila = fila_de(e, y);
    for (int x = 0; x < w; ++x) {
        // Las cinco columnas de la vecindad, ya recortadas al borde.
        int col[TAPS];
        for (int i = 0; i < TAPS; ++i) col[i] = recortar(x + i - RADIO, w) * c_total;
        for (int c = 0; c < c_total; ++c) {
            double suma = 0.0;
            for (int i = 0; i < TAPS; ++i) suma += K[i] * fila[col[i] + c];
            destino[static_cast<std::size_t>(x) * c_total + c] = suma;
        }
    }
}

// Pasada vertical para la fila y de la salida: O(x, y) = redondeo(sum_j k_j
// T(x, y + j)). Lee cinco filas completas de T, cada una de corrido en x,
// así que el ciclo interno avanza por memoria contigua.
void gaussiano_vertical_fila(const double* const filas[TAPS], Imagen& s, int y) {
    const std::size_t paso = paso_fila(s);
    unsigned char* destino = fila_de(s, y);
    for (std::size_t k = 0; k < paso; ++k) {
        double suma = 0.0;
        for (int j = 0; j < TAPS; ++j) suma += K[j] * filas[j][k];
        destino[k] = redondear(suma);
    }
}

// La forma directa de 5x5, que sirve de referencia: 25 multiplicaciones por
// píxel contra las 10 de la separable.
void gaussiano_directo_fila(const Imagen& e, Imagen& s, int y) {
    const int w = e.ancho;
    const int c_total = e.canales;
    const unsigned char* filas[TAPS];
    for (int j = 0; j < TAPS; ++j) filas[j] = fila_de(e, recortar(y + j - RADIO, e.alto));
    unsigned char* destino = fila_de(s, y);
    for (int x = 0; x < w; ++x) {
        int col[TAPS];
        for (int i = 0; i < TAPS; ++i) col[i] = recortar(x + i - RADIO, w) * c_total;
        for (int c = 0; c < c_total; ++c) {
            double suma = 0.0;
            for (int j = 0; j < TAPS; ++j) {
                for (int i = 0; i < TAPS; ++i) suma += K[j] * K[i] * filas[j][col[i] + c];
            }
            destino[static_cast<std::size_t>(x) * c_total + c] = redondear(suma);
        }
    }
}

// --- Sobel -------------------------------------------------------------------

// gx y gy se calculan en el mismo recorrido de la vecindad de 3x3: las tres
// filas se leen una sola vez para las dos máscaras. Las dos derivadas son
// enteras (a lo sumo 4 * 255 en valor absoluto), así que la única operación
// en coma flotante es la raíz, y redondear() satura a 255, que es el
// mín(255, ...) del enunciado.
void sobel_fila(const Imagen& e, Imagen& s, int y) {
    const int w = e.ancho;
    const unsigned char* arriba = fila_de(e, recortar(y - 1, e.alto));
    const unsigned char* medio = fila_de(e, y);
    const unsigned char* abajo = fila_de(e, recortar(y + 1, e.alto));
    unsigned char* destino = fila_de(s, y);
    for (int x = 0; x < w; ++x) {
        const int izq = recortar(x - 1, w);
        const int der = recortar(x + 1, w);
        const int gx = (arriba[der] + 2 * medio[der] + abajo[der]) -
                       (arriba[izq] + 2 * medio[izq] + abajo[izq]);
        const int gy = (abajo[izq] + 2 * abajo[x] + abajo[der]) -
                       (arriba[izq] + 2 * arriba[x] + arriba[der]);
        destino[x] = redondear(std::sqrt(static_cast<double>(gx * gx + gy * gy)));
    }
}

// --- Histograma, ecualización y Otsu -------------------------------------------

using Tabla = unsigned char[256];

// Aplica una tabla de 256 entradas a la fila y: es un map, cada píxel de
// salida depende solo del de entrada.
void aplicar_tabla_fila(const Imagen& e, Imagen& s, const Tabla& tabla, int y) {
    const unsigned char* origen = fila_de(e, y);
    unsigned char* destino = fila_de(s, y);
    for (int x = 0; x < e.ancho; ++x) destino[x] = tabla[origen[x]];
}

// O = redondeo((c(I) - c_min) / (N - c_min) * 255). La tabla se arma una vez,
// en secuencial, a partir del histograma: son 256 entradas frente a millones
// de píxeles. Si la imagen tiene un solo nivel, N == c_min y la fórmula
// queda 0/0; en ese caso no hay contraste que redistribuir y la imagen sale
// igual a la entrada.
void tabla_ecualizacion(const Histograma& h, Tabla& tabla) {
    long long n = 0;
    for (int v = 0; v < 256; ++v) n += static_cast<long long>(h[v]);
    long long c_min = 0;
    for (int v = 0; v < 256; ++v) {
        if (h[v] != 0) {
            c_min = static_cast<long long>(h[v]);
            break;
        }
    }
    if (n == c_min) {
        for (int v = 0; v < 256; ++v) tabla[v] = static_cast<unsigned char>(v);
        return;
    }
    long long c = 0;
    for (int v = 0; v < 256; ++v) {
        c += static_cast<long long>(h[v]);
        // Los niveles por debajo del primero presente dan un valor negativo,
        // que redondear() lleva a 0; esos niveles no aparecen en la imagen.
        const double v_salida =
            static_cast<double>(c - c_min) / static_cast<double>(n - c_min) * 255.0;
        tabla[v] = redondear(v_salida);
    }
}

// La tabla de Otsu: 0 hasta el umbral, inclusive, y 255 por encima.
void tabla_umbral(int t, Tabla& tabla) {
    for (int v = 0; v < 256; ++v) tabla[v] = v <= t ? 0 : 255;
}

}  // namespace

// --- Gaussiano: versiones públicas ------------------------------------------

Imagen gaussiano_secuencial(const Imagen& e) {
    Imagen s = vacia_como(e, e.canales);
    const std::size_t paso = paso_fila(e);
    std::vector<double> t(e.datos.size());
    for (int y = 0; y < e.alto; ++y) {
        gaussiano_horizontal_fila(e, t.data() + static_cast<std::size_t>(y) * paso, y);
    }
    for (int y = 0; y < e.alto; ++y) {
        const double* filas[TAPS];
        for (int j = 0; j < TAPS; ++j) {
            filas[j] = t.data() + static_cast<std::size_t>(recortar(y + j - RADIO, e.alto)) * paso;
        }
        gaussiano_vertical_fila(filas, s, y);
    }
    return s;
}

Imagen gaussiano_paralelo(const Imagen& e) {
    Imagen s = vacia_como(e, e.canales);
    const std::size_t paso = paso_fila(e);
    // Optimización de localidad: en vez de una imagen intermedia completa en
    // double (8 veces la imagen, cientos de MB que la pasada vertical vuelve a
    // leer desde RAM), cada hilo guarda solo las 5 filas horizontales que
    // necesita, en un anillo que cabe en caché. Las sumas son las mismas y en
    // el mismo orden, así que la salida es idéntica byte a byte; a cambio, cada
    // hilo recalcula las 4 filas de borde de su bloque. Ya no hace falta la
    // barrera entre pasadas: ningún hilo lee filas escritas por otro.
    #pragma omp parallel
    {
        std::vector<double> anillo(static_cast<std::size_t>(TAPS) * paso);
        int fila_en_ranura[TAPS] = {-1, -1, -1, -1, -1};
        #pragma omp for schedule(static)
        for (int y = 0; y < e.alto; ++y) {
            const double* filas[TAPS];
            for (int j = 0; j < TAPS; ++j) {
                // Cinco filas consecutivas caen en cinco ranuras distintas.
                const int fy = recortar(y + j - RADIO, e.alto);
                const int ranura = fy % TAPS;
                double* destino = anillo.data() + static_cast<std::size_t>(ranura) * paso;
                if (fila_en_ranura[ranura] != fy) {
                    gaussiano_horizontal_fila(e, destino, fy);
                    fila_en_ranura[ranura] = fy;
                }
                filas[j] = destino;
            }
            gaussiano_vertical_fila(filas, s, y);
        }
    }
    return s;
}

Imagen gaussiano_directo_secuencial(const Imagen& e) {
    Imagen s = vacia_como(e, e.canales);
    for (int y = 0; y < e.alto; ++y) gaussiano_directo_fila(e, s, y);
    return s;
}

Imagen gaussiano_directo_paralelo(const Imagen& e) {
    Imagen s = vacia_como(e, e.canales);
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) gaussiano_directo_fila(e, s, y);
    return s;
}

// --- Sobel: versiones públicas ------------------------------------------------

Imagen sobel_secuencial(const Imagen& e) {
    exigir_un_canal(e, "sobel");
    Imagen s = vacia_como(e, 1);
    for (int y = 0; y < e.alto; ++y) sobel_fila(e, s, y);
    return s;
}

Imagen sobel_paralelo(const Imagen& e) {
    exigir_un_canal(e, "sobel");
    Imagen s = vacia_como(e, 1);
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) sobel_fila(e, s, y);
    return s;
}

// --- Histograma ---------------------------------------------------------------

Histograma histograma_secuencial(const Imagen& e) {
    exigir_un_canal(e, "histograma");
    Histograma h{};
    for (int y = 0; y < e.alto; ++y) {
        const unsigned char* fila = fila_de(e, y);
        for (int x = 0; x < e.ancho; ++x) ++h[fila[x]];
    }
    return h;
}

Histograma histograma_compartido(const Imagen& e) {
    exigir_un_canal(e, "histograma");
    Histograma h{};
    // La versión ingenua: un solo arreglo de 256 contadores para todos los
    // hilos, protegido con atomic. Es correcta, pero cada incremento compite
    // por la misma línea de caché que los demás hilos están escribiendo; se
    // deja para medir la diferencia contra la versión privada.
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) {
        const unsigned char* fila = fila_de(e, y);
        for (int x = 0; x < e.ancho; ++x) {
            #pragma omp atomic
            ++h[fila[x]];
        }
    }
    return h;
}

Histograma histograma_privado(const Imagen& e) {
    exigir_un_canal(e, "histograma");
    Histograma h{};
    #pragma omp parallel
    {
        // Cada hilo cuenta en su propio histograma, declarado dentro de la
        // región paralela: vive en la pila de ese hilo, lejos de los de los
        // demás, así que no hay contención ni false sharing mientras se
        // recorre la imagen.
        Histograma local{};
        #pragma omp for schedule(static) nowait
        for (int y = 0; y < e.alto; ++y) {
            const unsigned char* fila = fila_de(e, y);
            for (int x = 0; x < e.ancho; ++x) ++local[fila[x]];
        }
        // La suma final: 256 sumas por hilo. Los contadores son enteros, así
        // que el orden en que los hilos entren aquí no cambia el resultado.
        #pragma omp critical(suma_histograma)
        for (int v = 0; v < 256; ++v) h[v] += local[v];
    }
    return h;
}

// --- Ecualización -------------------------------------------------------------

Imagen ecualizar_secuencial(const Imagen& e) {
    const Histograma h = histograma_secuencial(e);
    Tabla tabla;
    tabla_ecualizacion(h, tabla);
    Imagen s = vacia_como(e, 1);
    for (int y = 0; y < e.alto; ++y) aplicar_tabla_fila(e, s, tabla, y);
    return s;
}

Imagen ecualizar_paralelo(const Imagen& e) {
    const Histograma h = histograma_privado(e);
    Tabla tabla;
    tabla_ecualizacion(h, tabla);
    Imagen s = vacia_como(e, 1);
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) aplicar_tabla_fila(e, s, tabla, y);
    return s;
}

// --- Otsu ---------------------------------------------------------------------

int umbral_otsu(const Histograma& h) {
    // El barrido de los umbrales es secuencial a propósito: son 255 pasos de
    // aritmética sobre el histograma, nada frente al recorrido de la imagen.
    // Los acumulados de la primera clase (número de píxeles y suma de
    // intensidades) se llevan en enteros, así que son exactos.
    long long n = 0;
    long long suma_total = 0;
    for (int v = 0; v < 256; ++v) {
        n += static_cast<long long>(h[v]);
        suma_total += static_cast<long long>(v) * static_cast<long long>(h[v]);
    }
    long long n0 = 0;
    long long suma0 = 0;
    double mejor = -1.0;
    int t_mejor = 0;
    for (int t = 0; t < 255; ++t) {
        n0 += static_cast<long long>(h[t]);
        suma0 += static_cast<long long>(t) * static_cast<long long>(h[t]);
        const long long n1 = n - n0;
        double sigma = 0.0;  // con una clase vacía no hay varianza entre clases
        if (n0 > 0 && n1 > 0) {
            const double w0 = static_cast<double>(n0) / static_cast<double>(n);
            const double w1 = 1.0 - w0;
            const double mu0 = static_cast<double>(suma0) / static_cast<double>(n0);
            const double mu1 = static_cast<double>(suma_total - suma0) / static_cast<double>(n1);
            const double d = mu0 - mu1;
            sigma = w0 * w1 * d * d;
        }
        // Con ">" estricto, un empate se queda con el umbral más bajo.
        if (sigma > mejor) {
            mejor = sigma;
            t_mejor = t;
        }
    }
    return t_mejor;
}

namespace {

Imagen binarizar_secuencial(const Imagen& e, int t) {
    Tabla tabla;
    tabla_umbral(t, tabla);
    Imagen s = vacia_como(e, 1);
    for (int y = 0; y < e.alto; ++y) aplicar_tabla_fila(e, s, tabla, y);
    return s;
}

Imagen binarizar_paralelo(const Imagen& e, int t) {
    Tabla tabla;
    tabla_umbral(t, tabla);
    Imagen s = vacia_como(e, 1);
    #pragma omp parallel for schedule(static)
    for (int y = 0; y < e.alto; ++y) aplicar_tabla_fila(e, s, tabla, y);
    return s;
}

}  // namespace

Imagen otsu_secuencial(const Imagen& e) {
    return binarizar_secuencial(e, umbral_otsu(histograma_secuencial(e)));
}

Imagen otsu_paralelo(const Imagen& e) {
    return binarizar_paralelo(e, umbral_otsu(histograma_privado(e)));
}

Imagen otsu_compartido_paralelo(const Imagen& e) {
    return binarizar_paralelo(e, umbral_otsu(histograma_compartido(e)));
}

// --- La cadena ----------------------------------------------------------------

std::vector<std::string> partir_cadena(const std::string& lista) {
    std::vector<std::string> salida;
    std::istringstream flujo(lista);
    std::string pieza;
    while (std::getline(flujo, pieza, ',')) {
        if (!pieza.empty()) salida.push_back(pieza);
    }
    return salida;
}

namespace {

bool conocido(const std::string& filtro) {
    return filtro == "gris" || filtro == "caja" || filtro == "gaussiano" ||
           filtro == "gaussiano_directo" || filtro == "sobel" || filtro == "otsu" ||
           filtro == "otsu_compartido" || filtro == "ecualizar";
}

bool necesita_un_canal(const std::string& filtro) {
    return filtro == "sobel" || filtro == "otsu" || filtro == "otsu_compartido" ||
           filtro == "ecualizar";
}

}  // namespace

std::string cadena_invalida(const std::vector<std::string>& filtros, int canales) {
    if (filtros.empty()) return "la cadena de filtros está vacía";
    for (const std::string& f : filtros) {
        if (!conocido(f)) return "filtro desconocido: " + f;
    }
    // Cada filtro necesita cierto número de canales y entrega otro, así que
    // la cadena se recorre llevando la cuenta: el primero que no reciba lo
    // que necesita es el que se nombra en el rechazo. Un error aquí cuesta
    // una petición; el mismo error a mitad de la cadena cuesta el tiempo de
    // los filtros que ya corrieron.
    int actuales = canales;
    for (const std::string& f : filtros) {
        if (f == "gris") {
            if (actuales != 3) return "gris necesita una imagen de tres canales";
            actuales = 1;
        } else if (necesita_un_canal(f)) {
            if (actuales != 1) return f + " necesita una imagen de un canal";
        }
    }
    return "";
}

Imagen aplicar(const std::string& filtro, const Imagen& entrada, bool secuencial) {
    if (filtro == "gris") return secuencial ? gris_secuencial(entrada) : gris_paralelo(entrada);
    if (filtro == "caja") return secuencial ? caja_secuencial(entrada) : caja_paralelo(entrada);
    if (filtro == "gaussiano") {
        return secuencial ? gaussiano_secuencial(entrada) : gaussiano_paralelo(entrada);
    }
    if (filtro == "gaussiano_directo") {
        return secuencial ? gaussiano_directo_secuencial(entrada)
                          : gaussiano_directo_paralelo(entrada);
    }
    if (filtro == "sobel") return secuencial ? sobel_secuencial(entrada) : sobel_paralelo(entrada);
    if (filtro == "otsu") return secuencial ? otsu_secuencial(entrada) : otsu_paralelo(entrada);
    if (filtro == "otsu_compartido") {
        return secuencial ? otsu_secuencial(entrada) : otsu_compartido_paralelo(entrada);
    }
    if (filtro == "ecualizar") {
        return secuencial ? ecualizar_secuencial(entrada) : ecualizar_paralelo(entrada);
    }
    throw std::runtime_error("filtro desconocido: " + filtro);
}

Imagen aplicar_cadena(const std::vector<std::string>& filtros, Imagen img, bool secuencial) {
    for (const std::string& filtro : filtros) img = aplicar(filtro, img, secuencial);
    return img;
}
