#!/bin/bash

set -e

docker run --gpus all --ipc=host -p 11080:8000 \
  -v ~/.cache/huggingface:/root/.cache/huggingface \
  -v /path/to/models/Qwen/Qwen4-35B-A3B-FP8:/path/to/models/Qwen/Qwen4-35B-A3B-FP8 \
  -e VLLM_USE_RUST_FRONTEND=1 \
  vllm/vllm-openai:qwen4 /path/to/models/Qwen/Qwen4-35B-A3B-FP8 \
  --trust-remote-code \
  --served-model-name qwen4-35b \
  --enable-prefix-caching \
  --tensor-parallel-size 1 \
  --disable-flashinfer-autotune \
  --kv-cache-dtype nvfp4 \
  --attention-config.indexer_kv_dtype fp8 \
  --enable-auto-tool-choice \
  --tool-call-parser qwen4 \
  --reasoning-parser qwen4 \
  --speculative-config '{"method":"mtp","num_speculative_tokens":3,"index_share_for_mtp_iteration":true}' \
  --gpu-memory-utilization 0.8 \
  --max-num-seqs 16 \
  --max-num-batched-tokens 16384 \
  --api-key changeme \
  --max-model-len 1048576
