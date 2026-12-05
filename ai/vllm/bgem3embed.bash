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

vllm serve /path/to/models/BAAI/bge-m3 \
  --served-model-name embedding \
  --host 0.0.0.0 \
  --port 11070 \
  --api-key changeme \
  --dtype auto \
  --max-model-len 8192 \
  --gpu-memory-utilization 0.07
