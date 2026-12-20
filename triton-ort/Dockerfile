# Triton's onnxruntime backend, built from its r26.11 source against onnxruntime 1.32.0,
# the release newt links. Triton 26.11 ships onnxruntime 1.31.1, which rebuilds its cuDNN
# convolution plans whenever the batch size changes. The output is a backend directory to
# mount over /opt/tritonserver/backends/onnxruntime in the stock 26.11 image.
#   docker build -f triton-ort/Dockerfile -o type=local,dest=out triton-ort
ARG TRITON_IMAGE=nvcr.io/nvidia/tritonserver:26.11-py3

# The same wheel, hash pinned, as newt's ort-cuda image.
FROM python:3.13-slim-trixie AS onnxruntime
RUN echo "onnxruntime-gpu==1.32.0 --hash=sha256:d3cec70e7a7dcfb085e0e6458210211541a33ffbf89c6a6e4e3d6adf7262cd6d" > /req.txt \
    && pip download --no-deps --require-hashes --only-binary=:all: -d /dl -r /req.txt \
    && python -c "import glob, zipfile; zipfile.ZipFile(glob.glob('/dl/*.whl')[0]).extractall('/whl')" \
    && mkdir -p /ort/lib \
    && cp /whl/onnxruntime/capi/libonnxruntime.so.1.32.0 \
          /whl/onnxruntime/capi/libonnxruntime_providers_shared.so \
          /whl/onnxruntime/capi/libonnxruntime_providers_cuda.so \
          /ort/lib/ \
    && ln -s libonnxruntime.so.1.32.0 /ort/lib/libonnxruntime.so.1 \
    && ln -s libonnxruntime.so.1.32.0 /ort/lib/libonnxruntime.so

FROM ${TRITON_IMAGE} AS build
ARG ORT_COMMIT=fab30a46491a40f5e4c968b80e8a59acbbb91b53
ARG BACKEND_COMMIT=600a43d981feb3e41a7cb2f08901547c59b56858
RUN apt-get update \
    && apt-get install -y --no-install-recommends rapidjson-dev python3-venv \
    && rm -rf /var/lib/apt/lists/* \
    && python3 -m venv /cmake && /cmake/bin/pip install -q cmake==3.31.10
# onnxruntime v1.32.0: the backend only needs the C API header.
RUN git init -q /ort-src && cd /ort-src \
    && git fetch -q --depth 1 https://github.com/microsoft/onnxruntime "$ORT_COMMIT" \
    && git checkout -q FETCH_HEAD -- include/onnxruntime/core/session
RUN git init -q /backend && cd /backend \
    && git fetch -q --depth 1 https://github.com/triton-inference-server/onnxruntime_backend "$BACKEND_COMMIT" \
    && git checkout -q FETCH_HEAD
COPY --from=onnxruntime /ort/lib /ort/lib
RUN /cmake/bin/cmake -S /backend -B /build -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/install \
        -DTRITON_ENABLE_GPU=ON \
        -DTRITON_ENABLE_ONNXRUNTIME_TENSORRT=OFF \
        -DTRITON_ENABLE_ONNXRUNTIME_OPENVINO=OFF \
        -DTRITON_ONNXRUNTIME_INCLUDE_PATHS=/ort-src/include/onnxruntime/core/session \
        -DTRITON_ONNXRUNTIME_LIB_PATHS=/ort/lib \
        -DTRITON_BACKEND_REPO_TAG=r26.11 \
        -DTRITON_CORE_REPO_TAG=r26.11 \
        -DTRITON_COMMON_REPO_TAG=r26.11 \
    && /cmake/bin/cmake --build /build -j "$(nproc)" --target install

FROM scratch
COPY --from=build /install/backends/onnxruntime/ /
COPY --from=onnxruntime /ort/lib/ /
