#!/usr/bin/env python3
"""Tablas y gráfica de speedup a partir de mediciones/motor.csv.

Por cada (filtro, hilos) toma la mediana de las corridas 2 a 5 (la 1 es de
calentamiento), y calcula speedup S = T1/Tp, eficiencia E = S/p y la fracción
secuencial experimental de Karp-Flatt f = (1/S - 1/p) / (1 - 1/p).

    python3 motor/bench/tablas.py            # imprime las tablas en Markdown
Escribe además mediciones/speedup.png.
"""
import csv
import statistics
import sys
from collections import defaultdict
from pathlib import Path

raiz = Path(__file__).resolve().parents[2]
archivo = raiz / "mediciones" / "motor.csv"
grafica = raiz / "mediciones" / "speedup.png"

tiempos = defaultdict(list)
with open(archivo, newline="") as f:
    for fila in csv.DictReader(f):
        if int(fila["repeticion"]) >= 2:
            tiempos[(fila["filtro"], int(fila["hilos"]))].append(float(fila["milisegundos"]))
if not tiempos:
    sys.exit(f"{archivo} no tiene corridas")

mediana = {clave: statistics.median(v) for clave, v in tiempos.items()}
filtros = sorted({f for f, _ in mediana}, key=lambda f: list(dict.fromkeys(k[0] for k in tiempos)).index(f))


def coma(x, d=2):
    return f"{x:.{d}f}".replace(".", ",")


series = {}
for filtro in filtros:
    hilos = sorted(h for f, h in mediana if f == filtro)
    print(f"\n**{filtro}**\n")
    if 1 not in hilos:
        print("| Hilos | Mediana (ms) |\n|---|---|")
        for p in hilos:
            print(f"| {p} | {coma(mediana[(filtro, p)], 1)} |")
        continue
    t1 = mediana[(filtro, 1)]
    print("| Hilos | Mediana (ms) | Speedup | Eficiencia | Karp-Flatt f |\n|---|---|---|---|---|")
    for p in hilos:
        s = t1 / mediana[(filtro, p)]
        f_kf = "—" if p == 1 else coma((1 / s - 1 / p) / (1 - 1 / p), 3)
        print(f"| {p} | {coma(mediana[(filtro, p)], 1)} | {coma(s)} | {coma(s / p)} | {f_kf} |")
    if len(hilos) > 1:
        series[filtro] = (hilos, [t1 / mediana[(filtro, p)] for p in hilos])

try:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
except ImportError:
    sys.exit("falta matplotlib: sudo apt install -y python3-matplotlib")

fig, ax = plt.subplots(figsize=(7, 4.5))
tope = max(max(h) for h, _ in series.values())
ax.plot([1, tope], [1, tope], "--", color="gray", label="ideal")
for filtro, (hilos, s) in series.items():
    ax.plot(hilos, s, "o-", label=filtro)
ax.set_xlabel("Hilos")
ax.set_ylabel("Speedup (T1 / Tp)")
ax.set_title("Speedup del motor, imagen de 4096x4096")
ax.set_xticks(sorted({h for hs, _ in series.values() for h in hs}))
ax.grid(alpha=0.3)
ax.legend()
fig.tight_layout()
fig.savefig(grafica, dpi=150)
print(f"\ngráfica: {grafica.relative_to(raiz)}")
