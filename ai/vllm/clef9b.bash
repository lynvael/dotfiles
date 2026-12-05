#!/bin/bash

set -e

SOURCE_PATH="/deploy/vllm/vllm-jev"
VENV_PATH="$SOURCE_PATH/.venv"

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


cd "$SOURCE_PATH"
export FLASHINFER_DISABLE_VERSION_CHECK=1

vllm-jev serve Cloudflare/clef-flash \
  --served-model-name clef-flash \
  --host 0.0.0.0 \
  --port 14080 \
  --api-key changeme \
  --tensor-parallel-size 1 \
  --enable-prefix-caching \
  --kv-cache-dtype fp8 \
  --max-model-len 131072 \
  --gpu-memory-utilization 0.15 \
  --max-num-seqs 8 \
  --max-num-batched-tokens 16384
