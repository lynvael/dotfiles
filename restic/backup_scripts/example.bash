#!/bin/bash
#
# Пример заполненного backup.bash для клиента: дамп postgres -> копирование
# файлов -> один снапшот restic. Запускается сервером бэкапов по SSH
# (forced command) от root, без TTY. Источники (/deploy) только читаются:
# контейнеры не трогаем, docker cp не используем.
#
set -euo pipefail

# Замок от двойного прогона: если предыдущий backup.bash ещё жив (например,
# оборвалась SSH-сессия), не стартуем второй — exit 75 (EX_TEMPFAIL),
# серверный runner увидит non-255 и не пойдёт по fallback.
LOCK_FILE=/run/lock/restic-backup.lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "backup already running, aborting" >&2
    exit 75
fi

# TODO: <user>:<password> — htpasswd-учётка клиента; имя подрепозитория
# (example/) = restic_repo клиента (он же htpasswd-пользователь).
export RESTIC_REPOSITORY="rest:http://<user>:<password>@127.0.0.1:18000/example/"
export RESTIC_PASSWORD_FILE=/home/restic/.resticpass

STAGE=/deploy/backup

# Очистка staging при любом выходе; HUP/INT/TERM переводим в exit,
# чтобы при обрыве SSH-сессии тоже сработал EXIT-trap.
trap 'rm -rf "$STAGE" && rm "$LOCK_FILE"' EXIT
trap 'exit 1' HUP INT TERM

# Идемпотентный старт: удаляем остатки упавшего прогона
rm -rf "$STAGE"
mkdir -p "$STAGE/deploy/example/postgres-dump"

# 1. Postgres: логический дамп (pg_dumpall: роли + все БД)
echo "[example] pg_dumpall..."
docker exec postgres pg_dumpall -U postgres | gzip > "$STAGE/deploy/example/postgres-dump/pg_dumpall.sql.gz"

# 2. Файлы: cp -a с сохранением chmod/chown/mtime; staging зеркален источникам
echo "[example] copy files..."
cp -a /deploy/example/web         "$STAGE/deploy/example/web"
cp -a /deploy/example/data        "$STAGE/deploy/example/data"
cp -a /deploy/example/compose.yml "$STAGE/deploy/example/compose.yml"

# 3. Один атомарный снапшот. set -e: при падении restic скрипт завершится
# его кодом автоматически, EXIT-trap очистит staging и lock.
echo "[example] restic backup..."

restic backup "$STAGE" --tag "plan:example_plan, created-by:Restic Backup Server" --verbose

echo "[example] done"

