#!/bin/bash
#
# Запуск бэкапа restic-клиента с fallback-путями.
# Пути (по порядку): direct SSH :22, alt SSH :21337, TLS через локальный stunnel :6101.
# SSH-параметры (HostName/Port/HostKeyAlias/IdentityFile) берутся ТОЛЬКО из
# ssh-конфига /etc/ssh/ssh_config: в контейнере Backrest это смонтированный
# /etc/restic-backup/ssh/ssh_config (алиасы restic-*); пользовательский
# ~/.ssh/config намеренно не читается (ssh -F), критичные опции зафиксированы
# на командной строке.
# Скрипт вызывает ssh с фиксированным набором -o (включая RequestTTY=no)
# и не передаёт -p и -o HostKeyAlias.
# Скрипт не запускает restic локально: на клиенте работает forced command backup.bash,
# а reverse-туннель -R даёт ему доступ к rest-server.
#
# Конфиг: /etc/restic-backup/clients.conf (override: RESTIC_BACKUP_CLIENTS_CONF).
# Формат: name|direct_alias|alt_alias|tls_alias|tunnel_port|rest_target
# Lock-файлы: $HOME/.cache/restic-backup (override: RESTIC_BACKUP_LOCK_DIR).
#
# Коды возврата: 0 — успех, 1 — все пути/бэкап упали, 2 — ошибка конфига/использования.
#
set -euo pipefail

# Все создаваемые файлы (lock, tmp) — только для владельца.
umask 077

CONF="${RESTIC_BACKUP_CLIENTS_CONF:-/etc/restic-backup/clients.conf}"
# Не /tmp: там возможны symlink-атаки и доступ других пользователей.
LOCK_DIR="${RESTIC_BACKUP_LOCK_DIR:-${HOME:-}/.cache/restic-backup}"
# ssh -F читает только этот файл (и его Include), ~/.ssh/config игнорируется.
SSH_SYSTEM_CONFIG="/etc/ssh/ssh_config"

TMP_ERR_FILE=""

# Чистим временный файл со stderr ssh при любом выходе, в т.ч. SIGINT/SIGTERM.
cleanup() {
    if [ -n "$TMP_ERR_FILE" ]; then
        rm -f "$TMP_ERR_FILE"
        TMP_ERR_FILE=""
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

log() {
    local msg
    msg="[$(date -Is)] $*"
    # В stderr: stdout оставляем за выводом удалённого backup.bash.
    printf '%s\n' "$msg" >&2
    if command -v logger >/dev/null 2>&1; then
        logger -t restic-backup "$*" || true
    fi
}

usage() {
    cat <<'EOF'
Usage: restic-backup-run.sh <client>
       restic-backup-run.sh --all
       restic-backup-run.sh --list
       restic-backup-run.sh --help

Config: /etc/restic-backup/clients.conf
Format: name|direct_alias|alt_alias|tls_alias|tunnel_port|rest_target
EOF
}

die() {
    log "ERROR: $*"
    exit 2
}

check_deps() {
    local c mode
    for c in ssh awk flock timeout tee grep mktemp date; do
        command -v "$c" >/dev/null 2>&1 || die "missing: $c"
    done
    # Иначе ssh -F на отсутствующий файл даёт rc=255 и маскируется под
    # transport failure (3 probe + 3 попытки, exit 1) вместо exit 2.
    [ -r "$SSH_SYSTEM_CONFIG" ] || die "ssh config not readable: $SSH_SYSTEM_CONFIG"
    if [ -z "${RESTIC_BACKUP_LOCK_DIR:-}" ] && [ -z "${HOME:-}" ]; then
        die "HOME is not set and RESTIC_BACKUP_LOCK_DIR is not set: cannot resolve lock dir"
    fi
    # Переопределённый lock-каталог с правами != 700 — риск symlink-атаки.
    if [ -n "${RESTIC_BACKUP_LOCK_DIR:-}" ] && [ -e "$LOCK_DIR" ]; then
        mode="$(stat -c '%a' "$LOCK_DIR" 2>/dev/null || true)"
        if [ -n "$mode" ] && [ "$mode" != "700" ]; then
            log "WARN: lock dir $LOCK_DIR has mode $mode (expected 700): symlink risk"
        fi
    fi
}

# Эффективное значение параметра для alias: ssh -G разворачивает системный
# конфиг; пользовательский ~/.ssh/config не читается (ssh -F).
ssh_param() {
    local alias="$1" key="$2"
    ssh -F "$SSH_SYSTEM_CONFIG" -G "$alias" 2>/dev/null | awk -v k="$key" '$1 == k { print $2; exit }' || true
}

# Проверка живости пути: читать SSH-баннер через /dev/tcp с таймаутом.
# Не запускает forced command и не создаёт снапшот (просто TCP-соединение).
# Баннер не SSH-* -> путь считается мёртвым.
probe_ssh_banner() {
    local host="$1" port="$2"
    [ -n "$host" ] && [ -n "$port" ] || return 1
    # 15 с на всё: медленный connect (интернет-канал) + до 10 с на баннер,
    # чтобы живой путь с задержкой не объявить «мёртвым».
    timeout 15 bash -c '
        exec 3<>"/dev/tcp/$1/$2" || exit 1
        IFS= read -r -t 10 line <&3 || exit 1
        [[ $line == SSH-* ]]
    ' _ "$host" "$port" 2>/dev/null
}

# Без логов: сообщение о мёртвом пути печатает run_client (одной строкой).
probe_alias() {
    local alias="$1" host port
    host="$(ssh_param "$alias" hostname)"
    port="$(ssh_param "$alias" port)"
    if [ -z "$host" ] || [ -z "$port" ]; then
        return 1
    fi
    probe_ssh_banner "$host" "$port"
}

config_line() {
    local wanted="$1"
    [ -r "$CONF" ] || return 1
    awk -F'|' -v wanted="$wanted" '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        $1 == wanted { print; found=1; exit }
        END { exit !found }
    ' "$CONF"
}

list_clients() {
    [ -r "$CONF" ] || die "config not readable: $CONF"
    # Пустое имя НЕ фильтруем: такая строка доходит до parse_line
    # и становится failure клиента, а не исчезает тихо.
    awk -F'|' '
        { sub(/\r$/, "") }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        !seen[$1]++ { print $1 }
    ' "$CONF"
}

parse_line() {
    local line="$1"
    # Обрезаем хвостовые пробелы и лишние «|» (артефакты ручной правки).
    while [ -n "$line" ]; do
        case "$line" in
            *[[:space:]]|*\|) line="${line%?}" ;;
            *) break ;;
        esac
    done
    # NAME/DIRECT_ALIAS/... намеренно глобальные: их использует try_alias().
    local EXTRA=""
    IFS='|' read -r NAME DIRECT_ALIAS ALT_ALIAS TLS_ALIAS TUNNEL_PORT REST_TARGET EXTRA <<< "$line"
    [ -z "$EXTRA" ] || die "too many fields in config line: $line"
    local pipes="${line//[!|]/}"
    local nf=$(( ${#pipes} + 1 ))
    local v
    for v in NAME DIRECT_ALIAS ALT_ALIAS TLS_ALIAS TUNNEL_PORT REST_TARGET; do
        if [ -z "${!v}" ]; then
            if [ "$nf" -lt 6 ]; then
                die "missing field $v in config line: $line"
            fi
            die "empty field $v in config line: $line"
        fi
    done
    # NAME уходит в имя lock-файла и в syslog — ограничиваем безопасным набором.
    [[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid client name (letters, digits, . _ -): $NAME"
    [[ "$TUNNEL_PORT" =~ ^[0-9]{1,5}$ ]] || die "invalid tunnel port: $TUNNEL_PORT"
    (( 10#$TUNNEL_PORT >= 1 && 10#$TUNNEL_PORT <= 65535 )) || die "tunnel port out of range 1..65535: $TUNNEL_PORT"
}

# Запуск бэкапа по alias: ssh -R "127.0.0.1:<tunnel_port>:<rest_target>" <alias>.
# Возврат: 0   — успех;
#          1   — transport failure (rc=255, пробовать следующий путь);
#          100 — auth/host-key/forwarding error (fallback остановлен,
#                чтобы повторными попытками не добить fail2ban);
#          101 — ошибка backup.bash на клиенте (rc не 0 и не 255, fallback не пробуют).
try_alias() {
    local label="$1" alias="$2"
    local err rc
    err="$(mktemp)"
    TMP_ERR_FILE="$err"
    log "$NAME: trying $label ($alias)"
    rc=0
    # -F: только системный конфиг; критичные опции не зависят от чужих конфигов
    # и фиксируются на командной строке.
    # TTY не нужен: на клиенте forced command и restrict (no-pty) в
    # authorized_keys. Без RequestTTY=no ssh из терминала печатает
    # "PTY allocation request failed on channel 0".
    # stderr ssh (диагностика ssh + stderr удалённого backup.bash/restic)
    # выводим живьём и одновременно сохраняем в $err: по нему решается,
    # можно ли идти по fallback. Process substitution, а не 2>&1: stdout
    # остаётся за выводом backup.bash, grep ниже не ловит текст из stdout.
    ssh -F "$SSH_SYSTEM_CONFIG" \
        -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=10 \
        -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
        -o ExitOnForwardFailure=yes -o RequestTTY=no \
        -R "127.0.0.1:${TUNNEL_PORT}:${REST_TARGET}" "$alias" \
        2> >(tee "$err" >&2) || rc=$?
    # tee пишет асинхронно: без wait grep может прочитать недописанный $err.
    wait || true
    if [ "$rc" -eq 0 ]; then
        rm -f "$err"
        TMP_ERR_FILE=""
        log "$NAME: $label: success"
        return 0
    fi
    # stderr уже показан живьём; повторно не печатаем.
    if grep -Eq 'Permission denied|Host key verification failed|Too many authentication failures|No such identity|Load key|remote port forwarding failed' "$err"; then
        rm -f "$err"
        TMP_ERR_FILE=""
        log "$NAME: $label: auth/host-key/tunnel error, fallback stopped"
        return 100
    fi
    rm -f "$err"
    TMP_ERR_FILE=""
    if [ "$rc" -eq 255 ]; then
        log "$NAME: $label: transport failure (rc=255)"
        return 1
    fi
    log "$NAME: $label: backup command failed (rc=$rc)"
    return 101
}

run_client() {
    local name="$1" line
    # EXIT-trap не наследуется subshell-ом --all: TMP_ERR_FILE ребёнка
    # иначе утекает. cleanup идемпотентен, повторная постановка безвредна.
    trap cleanup EXIT
    if ! line="$(config_line "$name")"; then
        [ -r "$CONF" ] || die "config not readable: $CONF"
        die "client not found in $CONF: $name"
    fi
    parse_line "$line"

    local lock_file="${LOCK_DIR}/restic-backup-${NAME}.lock"
    if [ ! -d "$LOCK_DIR" ]; then
        mkdir -p "$LOCK_DIR" 2>/dev/null || die "cannot create lock dir: $LOCK_DIR"
    fi
    exec 9>"$lock_file" || die "cannot open lock file: $lock_file"
    if ! flock -n 9; then
        log "$NAME: another run is already in progress ($lock_file)"
        return 1
    fi

    log "$NAME: start"
    local rc

    # Путь 1: direct SSH :22
    if probe_alias "$DIRECT_ALIAS"; then
        try_alias "direct" "$DIRECT_ALIAS" && return 0
        rc=$?
        if [ "$rc" -eq 100 ] || [ "$rc" -eq 101 ]; then return 1; fi
    else
        log "$NAME: direct: dead (no SSH banner or alias not resolvable)"
    fi

    # Путь 2: alt SSH :21337 (fallback)
    if probe_alias "$ALT_ALIAS"; then
        log "$NAME: WARN: using fallback path: alt"
        try_alias "alt" "$ALT_ALIAS" && return 0
        rc=$?
        if [ "$rc" -eq 100 ] || [ "$rc" -eq 101 ]; then return 1; fi
    else
        log "$NAME: alt: dead (no SSH banner or alias not resolvable)"
    fi

    # Путь 3: TLS через локальный stunnel (fallback)
    if probe_alias "$TLS_ALIAS"; then
        log "$NAME: WARN: using fallback path: tls"
        try_alias "tls" "$TLS_ALIAS" && return 0
        rc=$?
        if [ "$rc" -eq 100 ] || [ "$rc" -eq 101 ]; then return 1; fi
    else
        log "$NAME: tls: dead (stunnel down, cert error, or no SSH banner)"
    fi

    log "$NAME: all paths failed"
    return 1
}

main() {
    case "${1:-}" in
        --help|-h)
            [ "$#" -le 1 ] || die "unexpected arguments: $*"
            usage
            exit 0
            ;;
        --list)
            [ "$#" -le 1 ] || die "unexpected arguments: $*"
            list_clients
            exit 0
            ;;
        --all)
            [ "$#" -le 1 ] || die "unexpected arguments: $*"
            check_deps
            local failures=0 name client_count=0
            # Проверяем конфиг в основном процессе: в subshell die только
            # бы «потерялся», и пустой список сошёлся бы за успех.
            [ -r "$CONF" ] || die "config not readable: $CONF"
            while IFS= read -r name; do
                client_count=$((client_count + 1))
                # Subshell на клиента: fd lock (9) закрывается после каждого
                # клиента и не накапливается в цикле.
                if ! ( run_client "$name" ); then
                    failures=$((failures + 1))
                fi
            done < <(list_clients)
            if [ "$client_count" -eq 0 ]; then
                log "WARN: no clients in $CONF"
                exit 2
            fi
            if [ "$failures" -ne 0 ]; then
                log "completed with $failures failure(s)"
                exit 1
            fi
            log "all clients completed successfully"
            exit 0
            ;;
        ""|-*) usage >&2; exit 2 ;;
        *)
            [ "$#" -le 1 ] || die "unexpected arguments: $*"
            check_deps
            run_client "$1"
            ;;
    esac
}
main "$@"
