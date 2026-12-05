#!/bin/bash

set -e

export CUDACXX=/usr/local/cuda/bin/nvcc
rm -rf /deploy/example/llama.cpp/build/*

echo "Конфигурация CMake..."
cmake -B /deploy/example/llama.cpp/build \
  -DCMAKE_BUILD_TYPE=Release \
  -DGGML_CUDA=ON \
  -DGGML_SCHED_MAX_COPIES=1 \
  -DGGML_CUDA_F16=ON \
  -DGGML_CUDA_IQK_FORCE_BF16=ON \
  -DGGML_CUDA_FORCE_MMQ=ON \
  /deploy/example/llama.cpp

echo "Сборка..."
cmake --build /deploy/example/llama.cpp/build --config Release -j --clean-first
