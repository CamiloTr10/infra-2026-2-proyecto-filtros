# Se construye desde la raíz del repositorio, porque el generador del lote
# vive en motor/:
#   docker build -f despachador/Dockerfile -t despachador .

# Etapa 1: compila el generador de imágenes del repositorio.
FROM python:3.12-slim AS compilar
RUN apt-get update \
 && apt-get install -y --no-install-recommends g++ make \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY motor/ motor/
RUN make -C motor generar

# Etapa 2: el despachador en Python y el generador.
FROM python:3.12-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=compilar /src/motor/generar /app/generar
COPY despachador/despachar.py /app/despachar.py
ENV DATOS=/datos \
    GENERADOR=/app/generar \
    PYTHONUNBUFFERED=1
# El volumen nace con el dueño de /datos en la imagen, así que el usuario sin
# privilegios puede escribir el lote. En Kubernetes lo asegura fsGroup.
RUN mkdir -p /datos && chown 65534:65534 /datos
VOLUME ["/datos"]
USER 65534
CMD ["python", "/app/despachar.py"]
