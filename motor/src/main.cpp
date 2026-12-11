#include "filtros.hpp"
#include "imagen.hpp"

#include <iostream>
#include <string>
#include <utility>
#include <vector>

namespace {

const char* USO =
    "uso: motor <filtros> <entrada> <salida> [--secuencial]\n"
    "  filtros: lista separada por comas de gris, caja, gaussiano, sobel, ecualizar, otsu\n"
    "  para comparar tiempos: gaussiano_directo (máscara 5x5) y otsu_compartido\n"
    "  (histograma compartido con atomic)\n"
    "  ejemplo: motor gris,gaussiano,sobel,otsu entrada.ppm salida.pgm\n";

}  // namespace

// Códigos de salida, de los que depende el trabajador: 0 si la imagen quedó
// escrita, 1 si la cadena no se puede aplicar o la imagen no se puede leer o
// escribir, y 2 si la orden está mal formada.
int main(int argc, char** argv) {
    if (argc < 4) {
        std::cerr << USO;
        return 2;
    }
    const std::vector<std::string> filtros = partir_cadena(argv[1]);
    const std::string entrada = argv[2];
    const std::string salida = argv[3];
    bool secuencial = false;
    for (int i = 4; i < argc; ++i) {
        if (std::string(argv[i]) == "--secuencial") secuencial = true;
    }
    if (filtros.empty()) {
        std::cerr << USO;
        return 2;
    }

    try {
        Imagen img = leer(entrada);
        const std::string motivo = cadena_invalida(filtros, img.canales);
        if (!motivo.empty()) {
            std::cerr << "motor: " << motivo << "\n";
            return 1;
        }
        escribir(salida, aplicar_cadena(filtros, std::move(img), secuencial));
    } catch (const std::exception& error) {
        std::cerr << "motor: " << error.what() << "\n";
        return 1;
    }
    return 0;
}
