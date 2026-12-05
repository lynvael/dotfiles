#!/bin/bash
set -uo pipefail

# Замок от двойного прогона: если предыдущий backup.bash ещё жив (например,
# оборвалась SSH-сессия), не стартуем второй — exit 75 (EX_TEMPFAIL),
# серверный runner увидит non-255 и не пойдёт по fallback.
LOCK_FILE=/run/lock/restic-backup.lock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "backup already running, aborting" >&2
    exit 75
fi

export RESTIC_REPOSITORY="rest:http://<repo>:<password>@127.0.0.1:18000/<repo>/"
export RESTIC_PASSWORD_FILE=/home/restic/.resticpass

STAGE=/deploy/backup

# Очистка staging при любом выходе; HUP/INT/TERM переводим в exit,
# чтобы при обрыве SSH-сессии тоже сработал EXIT-trap.
trap 'rm -rf "$STAGE" && rm "$LOCK_FILE"' EXIT
trap 'exit 1' HUP INT TERM

# Идемпотентный старт: удаляем остатки упавшего прогона
rm -rf "$STAGE/*"

# TODO: впишите сюда свой скрипт бэкапа.
# Не используйте `| tail -n 1`: tail копит stdout restic до конца, и в
# Backrest логи будут молчать весь бэкап.
# restic backup /home/restic/data --verbose --exclude-caches --tag "plan:example_plan, created-by:Restic Backup Server"
# exit ниже берёт статус последней выполненной команды (set -e здесь нет):
# свою backup-команду ставьте прямо перед ним.
exit ${PIPESTATUS[0]}