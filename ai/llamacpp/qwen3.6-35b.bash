#!/bin/bash

set -e

./llama.cpp/build/bin/llama-server \
    --model /path/to/models/unsloth/Qwen3.6-35B-A3B-MTP-GGUF/Qwen3.6-35B-A3B-UD-Q8_K_XL.gguf \
    --mmproj /path/to/models/unsloth/Qwen3.6-35B-A3B-MTP-GGUF/mmproj-F16.gguf \
    --api-key changeme \
    --alias qwen3.6-35b \
    --n-gpu-layers 99 \
    --jinja \
    --top-p 0.8 \
    --top-k 20 \
    --temp 0.7 \
    --min-p 0.0 \
    --flash-attn on \
    --presence-penalty 1.5 \
    --repeat-penalty 1.0 \
    --ctx-size 786432 \
    --parallel 3 \
    --host 0.0.0.0 \
    --port 8080 \
    --threads 30 \
    --metrics \
    -ctv q8_0 \
    -ctk q8_0 \
    -b 4096 \
    -ub 4096 \
    --spec-type draft-mtp \
    --spec-draft-n-max 3 \
    --chat-template-kwargs '{"preserve_thinking":true}'
