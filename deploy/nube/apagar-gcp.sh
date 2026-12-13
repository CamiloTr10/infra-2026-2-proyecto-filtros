#!/usr/bin/env bash
# Baja lo que cuesta dinero cuando termina la medición. Primero borra el
# PersistentVolumeClaim, porque el disco que GKE creó para él no se borra
# solo al borrar el clúster; después borra el clúster y muestra la evidencia
# de que no queda ni clúster ni disco.
#
#   PROYECTO=mi-proyecto bash deploy/nube/apagar-gcp.sh
#
# El repositorio de Artifact Registry y la federación de identidades se
# quedan: no cuestan por hora, y el flujo sigue publicando imágenes.
set -euo pipefail

proyecto="${PROYECTO:?Falta PROYECTO, el ID del proyecto de Google Cloud}"
zona=us-central1-a
cluster=filtros

gcloud config set project "$proyecto"
if gcloud container clusters describe "$cluster" --zone "$zona" > /dev/null 2>&1; then
    gcloud container clusters get-credentials "$cluster" --zone "$zona"
    kubectl delete job despachador --ignore-not-found --wait=true
    kubectl delete pvc lote --ignore-not-found --wait=true
    gcloud container clusters delete "$cluster" --zone "$zona" --quiet
fi

echo "== Evidencia del apagado ($(date -u '+%Y-%m-%d %H:%M UTC'))"
echo "Clústeres:"
gcloud container clusters list
echo "Discos:"
gcloud compute disks list
echo "Máquinas virtuales:"
gcloud compute instances list
