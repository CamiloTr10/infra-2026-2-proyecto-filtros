#!/usr/bin/env bash
# Mide el throughput en GKE con 1 y 3 réplicas del trabajador y añade las
# filas a mediciones/servicio.csv, con la misma metodología del despliegue
# local: por escenario, una corrida de calentamiento que no se registra y
# REPETICIONES corridas del mismo lote de 64 imágenes de 1024x1024.
#
# Supone que el flujo de Actions ya desplegó el servicio (kubectl apunta al
# clúster). Usa las imágenes que estén desplegadas en ese momento.
#
#   bash deploy/nube/medir.sh
#   ESCENARIOS="3" REPETICIONES=1 bash deploy/nube/medir.sh
set -euo pipefail

cd "$(dirname "$0")"
escenarios="${ESCENARIOS:-1 3}"
repeticiones="${REPETICIONES:-5}"
reporte="../../mediciones/servicio.csv"

imagen=$(kubectl get deployment trabajador -o jsonpath='{.spec.template.spec.containers[0].image}')
registro="${imagen%/trabajador:*}"
etiqueta="${imagen##*:}"
echo "imágenes desplegadas: $registro/{trabajador,despachador}:$etiqueta"

correr() {
    kubectl delete job despachador --ignore-not-found --wait=true > /dev/null
    sed -e "s|@REGISTRO@|${registro}|g" -e "s|@ETIQUETA@|${etiqueta}|g" 30-despachador.yaml |
        kubectl apply -f - > /dev/null
    while true; do
        hechos=$(kubectl get job despachador -o jsonpath='{.status.succeeded}')
        fallidos=$(kubectl get job despachador -o jsonpath='{.status.failed}')
        [ "${hechos:-0}" = "1" ] && break
        if [ "${fallidos:-0}" != "0" ]; then
            kubectl logs job/despachador
            exit 1
        fi
        sleep 2
    done
    kubectl logs job/despachador > registro.txt
    grep -E "procesadas|mediana|imágenes$" registro.txt
}

for n in $escenarios; do
    kubectl scale deployment trabajador --replicas="$n"
    kubectl rollout status deployment trabajador --timeout=300s
    kubectl patch configmap parametros --type merge -p "{\"data\":{\"TRABAJADORES\":\"$n\"}}" > /dev/null
    kubectl get pods -o wide
    echo "== $n réplica(s), calentamiento (no se registra)"
    correr
    for r in $(seq 1 "$repeticiones"); do
        echo "== $n réplica(s), corrida $r"
        correr
        sed -n 's/.*CSV: //p' registro.txt >> "$reporte"
    done
done

# Deja el servicio como lo declaran los manifiestos: tres réplicas.
kubectl scale deployment trabajador --replicas=3
kubectl patch configmap parametros --type merge -p '{"data":{"TRABAJADORES":"3"}}' > /dev/null
rm -f registro.txt
echo "filas añadidas a mediciones/servicio.csv"
