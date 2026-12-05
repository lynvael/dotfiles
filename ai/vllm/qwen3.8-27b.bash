#!/bin/bash

set -e

VENV_PATH="${1:-.venv}"  # Путь к виртуальному окружению (по умолчанию .venv)

# Проверяем, неактивно ли окружение
if [ -z "$VIRTUAL_ENV" ] && [ -z "$CONDA_PREFIX" ]; then
    if [ -f "$VENV_PATH/bin/activate" ]; then
        echo "Активация виртуального окружения: $VENV_PATH"
        source "$VENV_PATH/bin/activate"
        echo "Виртуальное окружение активно: $(which python)"
    else
        echo "Ошибка: файл '$VENV_PATH/bin/activate' не найден."
        exit 1
    fi
else
    CURRENT_ENV="${VIRTUAL_ENV:-$CONDA_PREFIX}"
    echo "Виртуальное окружение уже активно: $CURRENT_ENV"
fi


export FLASHINFER_DISABLE_VERSION_CHECK=1

vllm serve /path/to/models/Qwen/Qwen3.8-27B-FP8 \
  --served-model-name qwen3.8-27b \
  --host 0.0.0.0 \
  --port 11080 \
  --api-key changeme \
  --tensor-parallel-size 1 \
  --enable-prefix-caching \
  --kv-cache-dtype fp8 \
  --max-model-len 262144 \
  --gpu-memory-utilization 0.655 \
  --max-num-seqs 16 \
  --max-num-batched-tokens 16384 \
  --reasoning-parser qwen3 \
  --reasoning-config '{"reasoning_start_str": "<think>", "reasoning_end_str": "\nI have to give the solution based on the reasoning directly now.</think>"}' \
  --enable-auto-tool-choice \
  --tool-call-parser qwen3_coder \
  --mm-encoder-tp-mode data \
  --default-chat-template-kwargs '{"enable_thinking": true, "preserve_thinking": true}' \
  --override-generation-config '{"temperature": 0.6, "top_p": 0.95, "top_k": 20, "min_p": 0.0, "repetition_penalty": 1.0}' \
  --speculative-config '{"method":"dflash","model":"incoai/Qwen3.8-27B-DFlash2","num_speculative_tokens":5}'
