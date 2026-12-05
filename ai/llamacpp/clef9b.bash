#!/bin/bash

set -e

./llama.cpp/build/bin/llama-server \
    --model /path/to/models/ggml-org/Clef-Flash-GGUF/Clef-Flash-Q4_K_M.gguf \
    --mmproj /path/to/models/ggml-org/Clef-Flash-GGUF/mmproj-Clef-Flash-Q8_0.gguf \
    --api-key changeme \
    --alias clef-flash \
    --n-gpu-layers 99 \
    --jinja \
    --top-p 0.8 \
    --top-k 20 \
    --temp 0.7 \
    --min-p 0.0 \
    --flash-attn on \
    --presence-penalty 1.5 \
    --repeat-penalty 1.0 \
    --ctx-size 131072 \
    --parallel 3 \
    --host 0.0.0.0 \
    --port 14080 \
    --threads 30 \
    --metrics \
    -ctv q8_0 \
    -ctk q8_0
