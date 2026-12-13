#!/usr/bin/env bash
# Crea con gcloud, una sola vez, lo que el flujo de Actions necesita en el
# proyecto de Google Cloud: las APIs, el repositorio de Artifact Registry, la
# cuenta de servicio "desplegador", la federación de identidades con GitHub
# (Workload Identity Federation) y el clúster de GKE. Al final escribe el
# proyecto y su número en .github/workflows/desplegar.yml. Nada de esto se
# hace desde la consola web, y no se crea ni se guarda ninguna llave.
#
# Se corre desde la raíz del repositorio, con la sesión de gcloud abierta
# (gcloud auth login) por un integrante con permisos de dueño del proyecto:
#
#   PROYECTO=mi-proyecto bash deploy/nube/crear-gcp.sh
#
# Se puede volver a correr: lo que ya existe no se crea de nuevo.
set -euo pipefail

cd "$(dirname "$0")/../.."
proyecto="${PROYECTO:?Falta PROYECTO, el ID del proyecto de Google Cloud}"
repo_github="${REPO_GITHUB:-CamiloTr10/infra-2026-2-proyecto-filtros}"
region=us-central1
zona=us-central1-a
cluster=filtros
sa="desplegador@${proyecto}.iam.gserviceaccount.com"

gcloud config set project "$proyecto"
numero=$(gcloud projects describe "$proyecto" --format='value(projectNumber)')

echo "== APIs"
gcloud services enable compute.googleapis.com container.googleapis.com artifactregistry.googleapis.com \
    iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com

echo "== Artifact Registry: repositorio filtros con etiquetas inmutables"
gcloud artifacts repositories describe filtros --location "$region" > /dev/null 2>&1 ||
    gcloud artifacts repositories create filtros --location "$region" \
        --repository-format docker --immutable-tags \
        --description "Imágenes del trabajador y del despachador"

echo "== Cuenta de servicio del flujo y sus permisos mínimos"
gcloud iam service-accounts describe "$sa" > /dev/null 2>&1 ||
    gcloud iam service-accounts create desplegador --display-name "Despliegue desde GitHub Actions"
# Publicar imágenes solo en este repositorio de Artifact Registry.
gcloud artifacts repositories add-iam-policy-binding filtros --location "$region" \
    --member "serviceAccount:$sa" --role roles/artifactregistry.writer > /dev/null
# Leer el clúster y aplicar objetos de Kubernetes, sin poder crearlo ni borrarlo.
gcloud projects add-iam-policy-binding "$proyecto" --condition None \
    --member "serviceAccount:$sa" --role roles/container.developer > /dev/null

# El nodo descarga las imágenes con la cuenta de servicio por defecto de
# Compute. En organizaciones que no le dan permisos automáticos (como la de la
# universidad), hay que darle lectura del repositorio y el rol de nodo de GKE.
nodo="${numero}-compute@developer.gserviceaccount.com"
gcloud artifacts repositories add-iam-policy-binding filtros --location "$region" \
    --member "serviceAccount:$nodo" --role roles/artifactregistry.reader > /dev/null
gcloud projects add-iam-policy-binding "$proyecto" --condition None \
    --member "serviceAccount:$nodo" --role roles/container.defaultNodeServiceAccount > /dev/null

echo "== Federación de identidades: GitHub -> Google"
gcloud iam workload-identity-pools describe github --location global > /dev/null 2>&1 ||
    gcloud iam workload-identity-pools create github --location global \
        --display-name "GitHub Actions"
# Solo se aceptan los tokens de este repositorio y de su rama main.
gcloud iam workload-identity-pools providers describe github --location global \
    --workload-identity-pool github > /dev/null 2>&1 ||
    gcloud iam workload-identity-pools providers create-oidc github --location global \
        --workload-identity-pool github --display-name "GitHub" \
        --issuer-uri "https://token.actions.githubusercontent.com" \
        --attribute-mapping "google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
        --attribute-condition "assertion.repository == '${repo_github}' && assertion.ref == 'refs/heads/main'"
gcloud iam service-accounts add-iam-policy-binding "$sa" --role roles/iam.workloadIdentityUser \
    --member "principalSet://iam.googleapis.com/projects/${numero}/locations/global/workloadIdentityPools/github/attribute.repository/${repo_github}" > /dev/null

echo "== Red VPC"
# Algunos proyectos (los de organizaciones educativas, por ejemplo) nacen sin
# la red "default". La creamos en modo automático: una subred por región.
gcloud compute networks describe default > /dev/null 2>&1 ||
    gcloud compute networks create default --subnet-mode auto
# La organización prohíbe IP externas en las VM (compute.vmExternalIpAccess),
# así que el nodo es privado. Con Private Google Access llega igual a
# Artifact Registry y a las imágenes del sistema de GKE, sin Cloud NAT.
gcloud compute networks subnets update default --region "$region" --enable-private-ip-google-access

echo "== Clúster de GKE (zonal, un nodo e2-standard-8 privado; tarda unos 5 minutos)"
# Un intento fallido deja el clúster en estado ERROR: se borra y se crea de nuevo.
if [ "$(gcloud container clusters describe "$cluster" --zone "$zona" --format='value(status)' 2>/dev/null)" = "ERROR" ]; then
    gcloud container clusters delete "$cluster" --zone "$zona" --quiet
fi
# Un nodo de 8 vCPU alcanza para 3 réplicas de 2 CPU más el despachador. Un
# clúster zonal no paga la tarifa de gestión dentro del nivel gratuito de GKE.
gcloud container clusters describe "$cluster" --zone "$zona" > /dev/null 2>&1 ||
    gcloud container clusters create "$cluster" --zone "$zona" \
        --num-nodes 1 --machine-type e2-standard-8 \
        --disk-type pd-balanced --disk-size 30 \
        --release-channel regular \
        --enable-ip-alias --enable-private-nodes \
        --no-enable-master-authorized-networks
# Un clúster con nodos privados limita por defecto qué IP llegan al plano de
# control, y los ejecutores de GitHub Actions cambian de IP en cada corrida.
# Se abre a cualquier IP; entrar sigue exigiendo credenciales de IAM.
gcloud container clusters update "$cluster" --zone "$zona" --no-enable-master-authorized-networks --quiet > /dev/null

echo "== Escribiendo el proyecto en el flujo de Actions"
sed -i -e "s/@PROYECTO@/${proyecto}/g" -e "s/@NUMERO_PROYECTO@/${numero}/g" .github/workflows/desplegar.yml
grep -nE "PROYECTO:|REGISTRO:" .github/workflows/desplegar.yml
echo "listo: haga commit de .github/workflows/desplegar.yml (no lleva credenciales)"
