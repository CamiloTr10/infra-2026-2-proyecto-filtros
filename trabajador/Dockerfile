# Se construye desde la raíz del repositorio, porque el motor vive en motor/:
#   docker build -f trabajador/Dockerfile -t trabajador .

# Etapa 1: compila el motor con las mismas banderas del Makefile.
FROM python:3.12-slim AS compilar
RUN apt-get update \
 && apt-get install -y --no-install-recommends g++ make \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY motor/ motor/
RUN make -C motor motor

# Etapa 2: solo el binario, la capa HTTP y la biblioteca de OpenMP.
FROM python:3.12-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libgomp1 \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=compilar /src/motor/motor /app/motor
COPY trabajador/servidor.py /app/servidor.py
ENV MOTOR=/app/motor \
    OMP_NUM_THREADS=2 \
    PUERTO=8000 \
    PYTHONUNBUFFERED=1
EXPOSE 8000
USER 65534
CMD ["python", "/app/servidor.py"]
