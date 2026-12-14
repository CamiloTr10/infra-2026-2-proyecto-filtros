# Conclusiones

## Motor

Después de optimizar, los filtros que mejor escalan con 4 hilos son el gaussiano
(2,61), la cadena completa (2,56) y Sobel (2,20). Otsu es el que menos escala
(1,53): dura muy poco y pesan la memoria y la creación de regiones paralelas. Usar
8 hilos en un procesador de 4 núcleos sin SMT no mejoró de forma apreciable.

La mayor ganancia vino de la localidad. Con la ventana de 5 filas por hilo, el
gaussiano con 4 hilos pasó de 604,4 a 204,7 ms (2,95 veces) y la cadena completa de
332,5 a 177,9 ms, sin cambiar ni un byte de la salida.

## Servicio

| Escenario | Mediana (s) | Imágenes/s |
|---|---|---|
| Local, 1 trabajador | 4,314 | 14,84 |
| Local, 4 trabajadores | 2,155 | 29,70 |
| Nube, 1 réplica | 2,406 | 26,60 |
| Nube, 3 réplicas | 1,304 | 49,08 |

En local, pasar de 1 a 4 trabajadores dio 2,00 veces más rendimiento. En la nube,
pasar de 1 a 3 réplicas dio 1,85 veces. Ninguno escala de forma lineal porque las
copias comparten la misma máquina: repartir no crea capacidad, solo aprovecha la
que estaba libre.

El servicio se midió en otro equipo y con la versión del motor anterior a la
optimización de localidad, así que sus tiempos no se comparan directamente con los
del motor.

## Más hilos o más réplicas

Más hilos reducen el tiempo de una imagen, con provecho hasta el número de núcleos
físicos. Más réplicas aumentan las imágenes por segundo cuando hay muchas en cola,
siempre que queden núcleos libres o se agreguen nodos.

## Limitaciones

- El motor se midió en WSL2 sobre un solo equipo de 4 núcleos.
- La nube se midió con un solo nodo de GKE.
- El lote del servicio repite la misma imagen.

## Qué se intentó y no funcionó

- **Más hilos que núcleos.** Con 8 hilos ningún filtro mejoró frente a 4 en la
  máquina del motor (4 núcleos sin SMT): la cadena pasó de 177,9 a 200,0 ms y el
  gaussiano de 204,7 a 212,6 ms. La sobresuscripción solo agrega cambios de
  contexto.
- **El histograma compartido con `atomic`.** Es correcto, pero fue más del doble
  de lento que el privado en todos los casos, incluso con 1 hilo (138,4 contra
  62,2 ms), por el costo de una operación atómica por píxel.
- **La primera medición del servicio local**, sin corrida de calentamiento,
  salió ruidosa: la primera corrida con 1 trabajador tardó 8,9 s y las
  siguientes entre 4 y 5 s. Se descartó y se repitió con una corrida de
  calentamiento y cinco corridas por escenario.
- **El primer despliegue automatizado falló** porque las políticas del proyecto
  de Google Cloud de la universidad no permiten IP externas en los nodos y el
  proyecto no traía la red por defecto. Se corrigió en `crear-gcp.sh`, como
  explica [03-despliegue.md](03-despliegue.md).

## Qué haríamos distinto

- Medir el servicio con el motor ya optimizado.
- Repetir las mediciones con más corridas para reportar también la dispersión.
- Probar con varios nodos para separar el efecto de las réplicas del de compartir máquina.

## Evidencias

- [El motor](02-motor.md) y [sus mediciones](../mediciones/motor.csv)
- [Despliegue](03-despliegue.md) y [mediciones del servicio](../mediciones/servicio.csv)
