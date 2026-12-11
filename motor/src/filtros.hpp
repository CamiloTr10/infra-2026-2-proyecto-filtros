#ifndef FILTROS_HPP
#define FILTROS_HPP

#include "imagen.hpp"

#include <array>
#include <string>
#include <vector>

// Escala de grises con la ponderación BT.601. Entra un PPM de color y sale
// un PGM de un canal. Cada píxel de salida depende solo del píxel de entrada
// en la misma posición.
Imagen gris_secuencial(const Imagen& e);
Imagen gris_paralelo(const Imagen& e);

// Desenfoque de caja: cada píxel pasa a ser el promedio de los nueve de su
// vecindad de 3x3. Trabaja igual sobre uno o tres canales.
Imagen caja_secuencial(const Imagen& e);
Imagen caja_paralelo(const Imagen& e);

// Desenfoque gaussiano separable con el núcleo binomial [1 4 6 4 1]/16, en
// una pasada horizontal y otra vertical sobre el resultado intermedio, que
// se guarda en double. Trabaja igual sobre uno o tres canales.
Imagen gaussiano_secuencial(const Imagen& e);
Imagen gaussiano_paralelo(const Imagen& e);

// La forma directa del mismo gaussiano, con la máscara de 5x5 completa. Se
// usa para comparar tiempos: el resultado es idéntico al de la separable.
// En la cadena se llama "gaussiano_directo".
Imagen gaussiano_directo_secuencial(const Imagen& e);
Imagen gaussiano_directo_paralelo(const Imagen& e);

// Magnitud del gradiente de Sobel sobre una imagen de un canal.
Imagen sobel_secuencial(const Imagen& e);
Imagen sobel_paralelo(const Imagen& e);

// Histograma de una imagen de un canal: cuántos píxeles tiene cada nivel.
// La versión compartida usa un solo arreglo protegido con atomic; la privada,
// un histograma por hilo que se suma al final. Las tres dan el mismo
// resultado, porque los contadores son enteros.
using Histograma = std::array<unsigned long long, 256>;
Histograma histograma_secuencial(const Imagen& e);
Histograma histograma_compartido(const Imagen& e);
Histograma histograma_privado(const Imagen& e);

// El umbral t* de Otsu, en [0, 254], que maximiza la varianza entre clases.
// Ante un empate se queda con el umbral más bajo.
int umbral_otsu(const Histograma& h);

// Umbral de Otsu: busca el umbral que maximiza la varianza entre clases del
// histograma y binariza con él. La paralela usa el histograma privado; la
// variante "otsu_compartido" usa el compartido, para medir la diferencia.
Imagen otsu_secuencial(const Imagen& e);
Imagen otsu_paralelo(const Imagen& e);
Imagen otsu_compartido_paralelo(const Imagen& e);

// Ecualización del histograma sobre una imagen de un canal: redistribuye
// las intensidades con el histograma acumulado.
Imagen ecualizar_secuencial(const Imagen& e);
Imagen ecualizar_paralelo(const Imagen& e);

// La cadena de filtros. La comparten el motor y el arnés para que lo que se
// mide sea exactamente lo que el trabajador ejecuta.

// Parte "gris,gaussiano,sobel,otsu" en sus filtros; ignora piezas vacías.
std::vector<std::string> partir_cadena(const std::string& lista);

// El motivo por el que la cadena no se puede aplicar a una imagen con esos
// canales, o una cadena vacía si se puede.
std::string cadena_invalida(const std::vector<std::string>& filtros, int canales);

// Aplica un filtro, o todos los de la cadena en orden.
Imagen aplicar(const std::string& filtro, const Imagen& entrada, bool secuencial);
Imagen aplicar_cadena(const std::vector<std::string>& filtros, Imagen img, bool secuencial);

#endif
