#!/bin/bash

set -e

cmake llama.cpp -B llama.cpp/build -DLLAMA_BUILD_WEBUI=OFF \
    -DBUILD_SHARED_LIBS=OFF -DGGML_CUDA=ON -DLLAMA_CURL=ON -DCMAKE_CUDA_ARCHITECTURES="90"

cmake --build llama.cpp/build --config Release -j --clean-first
