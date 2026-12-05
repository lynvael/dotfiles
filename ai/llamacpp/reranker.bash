#!/bin/bash

set -e

llama.cpp/build/bin/llama-server \
  -m /path/to/models/Qwen3-Reranker-4B-Q8_0-GGUF.gguf \
  --alias reranking \
  --reranking \
  -c 65536 \
  -ngl 99 \
  -ub 2048 -b 2048 \
  --parallel 4 \
  --host 0.0.0.0 \
  --port 8084
