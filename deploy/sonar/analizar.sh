#!/usr/bin/env bash
# Corre el análisis de SonarQube con todo en contenedores: levanta el servidor
# oficial (sonarqube:community), le pide un token, corre el escáner oficial
# (sonarsource/sonar-scanner-cli) con sonar-project.properties y deja los
# hallazgos en sonar-hallazgos.txt. Se corre desde la raíz del repositorio,
# en la máquina local o en el flujo de Actions:
#
#   bash deploy/sonar/analizar.sh
#
# Con CONSERVAR=1 el servidor queda arriba para ver el tablero en
# http://localhost:9000 (usuario admin, contraseña admin; es un servidor
# efímero y local). Se baja con: docker rm -f sonarqube
#
# Ningún token queda escrito: el script crea uno en el servidor recién
# levantado y se lo pasa al escáner por la variable de entorno SONAR_TOKEN.
set -euo pipefail

cd "$(dirname "$0")/../.."
url="http://localhost:9000"
proyecto=$(sed -n 's/^sonar.projectKey=//p' sonar-project.properties)
reporte="sonar-hallazgos.txt"

api() { curl -sf -u admin:admin "$@"; }

if ! curl -sf "$url/api/system/status" > /dev/null 2>&1; then
    echo "== levantando el servidor de SonarQube"
    docker rm -f sonarqube > /dev/null 2>&1 || true
    docker run -d --name sonarqube -p 9000:9000 sonarqube:community > /dev/null
fi
for _ in $(seq 1 90); do
    estado=$(curl -sf "$url/api/system/status" | sed -n 's/.*"status":"\([A-Z_]*\)".*/\1/p' || true)
    [ "$estado" = "UP" ] && break
    sleep 5
done
[ "${estado:-}" = "UP" ] || { echo "SonarQube no arrancó"; docker logs --tail 50 sonarqube; exit 1; }

# Perfil de calidad del proyecto: el "Sonar way" de Python más la regla S5713
# (una excepción que ya está cubierta por su clase base en el mismo except).
# Se activa porque en el despachador el manejo de errores decide los
# reintentos, y un except redundante esconde qué errores se esperan.
echo "== configurando el proyecto y su perfil de calidad"
api -X POST "$url/api/projects/create?project=$proyecto&name=$proyecto" > /dev/null 2>&1 || true
if ! api "$url/api/qualityprofiles/search?language=py&qualityProfile=filtros" | grep -q '"key"'; then
    base=$(api "$url/api/qualityprofiles/search?language=py&defaults=true" | jq -r '.profiles[0].key // empty')
    api -X POST "$url/api/qualityprofiles/copy?fromKey=$base&toName=filtros" > /dev/null
fi
perfil=$(api "$url/api/qualityprofiles/search?language=py&qualityProfile=filtros" | jq -r '.profiles[0].key // empty')
api -X POST "$url/api/qualityprofiles/activate_rule?key=$perfil&rule=python:S5713" > /dev/null
api -X POST "$url/api/qualityprofiles/add_project?language=py&qualityProfile=filtros&project=$proyecto" > /dev/null

echo "== generando un token de análisis"
nombre="analisis-$(date +%s)"
token=$(api -X POST "$url/api/user_tokens/generate?name=$nombre" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
[ -n "$token" ] || { echo "no se pudo generar el token"; exit 1; }

echo "== corriendo el escáner"
docker run --rm --network host \
    -e SONAR_HOST_URL="$url" -e SONAR_TOKEN="$token" \
    -v "$PWD:/usr/src" sonarsource/sonar-scanner-cli:latest \
    -Dsonar.qualitygate.wait=false

echo "== esperando a que el servidor procese el análisis"
for _ in $(seq 1 60); do
    pendientes=$(api "$url/api/ce/component?component=$proyecto" | grep -c '"queue":\[{' || true)
    [ "$pendientes" = "0" ] && break
    sleep 3
done

{
    echo "Hallazgos de SonarQube $(api "$url/api/server/version") en $(git rev-parse --short HEAD 2>/dev/null || echo '?')"
    echo
    api "$url/api/measures/component?component=$proyecto&metricKeys=bugs,vulnerabilities,code_smells,security_hotspots,ncloc" \
        | jq -r '.component.measures[] | "  \(.metric): \(.value)"'
    echo
    echo "Abiertos (severidad, regla, archivo:línea, mensaje):"
    api "$url/api/issues/search?componentKeys=$proyecto&resolved=false&ps=500" \
        | jq -r '.issues[] | "  \(.severity)  \(.rule)  \(.component | sub("^[^:]*:"; "")):\(.line // "-")  \(.message)"'
    echo
    echo "Puntos sensibles de seguridad (hotspots):"
    api "$url/api/hotspots/search?project=$proyecto&ps=500" \
        | jq -r '.hotspots[] | "  \(.vulnerabilityProbability)  \(.ruleKey)  \(.component | sub("^[^:]*:"; "")):\(.line // "-")  \(.message)"'
} | tee "$reporte"

api -X POST "$url/api/user_tokens/revoke?name=$nombre" > /dev/null || true
if [ "${CONSERVAR:-0}" != "1" ]; then
    docker rm -f sonarqube > /dev/null
fi
echo "hallazgos en $reporte"
