# restic-backup-run.sh — runner бэкапа клиентов с fallback-путями

## Назначение

Сервер бэкапов сам ходит на клиентов по SSH под пользователем `restic`; `authorized_keys`
на клиенте форсит `command="sudo /usr/local/bin/backup.bash"`: он собирает снапшот и грузит
его в rest-server через reverse-туннель скрипта
`ssh -R 127.0.0.1:<tunnel_port>:<rest_target> <alias>`.

Runner запускает бэкап одного клиента или всех (`--all`) и пробует пути по порядку:

1. **direct** — SSH :22 (алиас из clients.conf, в примере `restic-external-direct`);
2. **alt** — SSH :21337 (в примере `restic-external-alt`);
3. **tls** — SSH через TLS: stunnel client сервера слушает `0.0.0.0:6101` (наружу закрыт
   firewall'ом — см. «Сеть»), ходит на `client:8443`, клиентский stunnel форвардит на
   sshd :22 (в примере `restic-external-tls`).

## SSH, прозвон путей и правила fallback

Runner вызывает `ssh -F /etc/ssh/ssh_config <alias>`, поэтому пользовательский
`~/.ssh/config` намеренно НЕ читается. SSH-параметры (`HostName`, `Port`, `HostKeyAlias`,
`IdentityFile`) берутся только из `/etc/ssh/ssh_config`; критичные опции
(`StrictHostKeyChecking`, `BatchMode`, `ConnectTimeout`, `ServerAliveInterval`/`ServerAliveCountMax`,
`ExitOnForwardFailure`, `RequestTTY=no`) зафиксированы на командной строке; `-p` и
`-o HostKeyAlias` скрипт не передаёт. В контейнере Backrest это смонтированный **файлом**
`/etc/restic-backup/ssh/ssh_config` (ro): алиасы `restic-<client>-{direct,alt,tls}` + общий
блок `Host restic-*` (`User restic`, `RequestTTY no`, `IdentitiesOnly yes`, `IdentityFile`).
`IdentitiesOnly` — только явный ключ, без перебора ключей из ssh-agent (защита от
`Too many authentication failures`). `HostKeyAlias` — `ansible_host` клиента (например, IP
`192.0.2.10`): одна запись `known_hosts` работает для всех трёх портов. `RequestTTY=no`:
на клиенте `authorized_keys` содержит `restrict` (включает `no-pty`), иначе ssh из терминала
напечатает `PTY allocation request failed on channel 0` (не фатально).

Перед каждой попыткой путь «прозванивается»: эффективные `hostname`/`port` — из
`ssh -F /etc/ssh/ssh_config -G <alias>`, затем через `/dev/tcp` с таймаутом читается
SSH-баннер (15 с на всё, до 10 с на баннер). Это просто TCP-соединение: forced command не
запускается, снапшот не создаётся. Баннер не `SSH-*` — путь мёртв, пробуют следующий.

Если SSH вернул rc=255, а в stderr есть `Permission denied`, `Host key verification
failed`, `Too many authentication failures`, `No such identity`, `Load key` или `remote
port forwarding failed` — fallback останавливается (чтобы повторными попытками не «добить»
fail2ban). При прочих rc=255 пробуют следующий путь. rc не 0 и не 255 — ошибка
`backup.bash` на клиенте: остальные пути не пробуют.

## Использование

    restic-backup-run.sh <client>   # бэкап одного клиента
    restic-backup-run.sh --all      # бэкап всех клиентов из clients.conf
    restic-backup-run.sh --list     # список имён клиентов из clients.conf
    restic-backup-run.sh --help     # справка

## Установка (серверный плейбук)

Развёртывание — `ansible/restic-server.ansible.yml` (группа `restic_servers`). Runner
работает **только в контейнере Backrest от root**; расписание — в UI Backrest (Command Hook
`/usr/local/bin/restic-backup-run.sh --all`); prune/forget/backup-планы в Backrest
запускать запрещено (`--append-only` действует только на REST-сервере), детали — в
корневом README.

1. Скрипт: `/usr/local/bin/restic-backup-run.sh` — `root:root 0750`.
2. Конфиг клиентов: каталог `/etc/restic-backup` — `root:root 0750`, файл `clients.conf` —
   `root:root 0640` (шаблон — `clients.conf.example`). Переопределения:
   `RESTIC_BACKUP_CLIENTS_CONF` (путь к конфигу), `RESTIC_BACKUP_LOCK_DIR` (каталог
   lock-файлов, по умолчанию `$HOME/.cache/restic-backup`; в контейнере `HOME=/root`).
3. SSH-конфиг: файл `/etc/restic-backup/ssh/ssh_config` — `root:root 0644`; в контейнер
   монтируется **файлом** в `/etc/ssh/ssh_config` (ro).
4. ssh-клиент runner'а: каталог `/etc/restic-backup/ssh-client` — `root:root 0700`: копия
   приватного ключа сервера бэкапов (root-owned `0600` — иначе ssh от root отвергнет ключ
   чужого uid) и known_hosts (полной заменой из `restic_server_known_hosts`). Монтируется
   в контейнер как `/root/.ssh` (ro), поэтому `IdentityFile /root/.ssh/<имя_ключа>`.
5. Контейнер Backrest должен содержать `ssh`, `flock`, `timeout`, `tee` (и желательно
   `logger`): `check_deps` падает с `missing: <tool>` при отсутствии.
6. Автовосстановление после ребута: `restic-boot-recover.timer` + `restic-boot-recover.service`
   — раз в минуту пробуют CIFS-mount и стартуют `rest-server`/`docker`, если те упали из-за
   ещё не поднятой сети; после успеха timer гаснет до следующего ребута.

## clients.conf

Формат строки: `name|direct_alias|alt_alias|tls_alias|tunnel_port|rest_target` (пример —
`clients.conf.example`):

    internal_example|restic-internal-direct|restic-internal-direct|restic-internal-direct|18000|host.docker.internal:8000
    external_example|restic-external-direct|restic-external-alt|restic-external-tls|18000|host.docker.internal:8000

- `name` — имя клиента; используется в логах и в именах lock-файлов;
- алиасы — Host-алиасы из ssh_config; вне зоны `restic_external` alt/tls = direct
  (fallback не настраивается);
- `tunnel_port` — порт reverse-туннеля на стороне клиента (в примере — 18000);
- `rest_target` — куда смотрит туннель (в примере — `host.docker.internal:8000`,
  rest-server): туннель устанавливается из контейнера Backrest, где rest-server на хосте
  доступен через host-gateway, а не `127.0.0.1`.

## known_hosts

В known_hosts runner'а (на хосте `/etc/restic-backup/ssh-client/known_hosts`, в контейнере
`/root/.ssh/known_hosts`) — запись **по HostKeyAlias**, то есть по `ansible_host` (например,
`192.0.2.10`): одна запись на клиента, а не на порт. Плейбук пишет файл **полной заменой**
из `restic_server_known_hosts` (stale-записи исключены) и проверяет каждую запись
`ssh-keygen -F <ansible_host>`:

    192.0.2.10 ssh-ed25519 AAAA...

`StrictHostKeyChecking yes`: TOFU (автопринятие нового хост-ключа) нет. Запись добавляйте
только после сверки fingerprint клиента по независимому каналу (консоль, иной сервис):
`ssh-keyscan` сам по себе TOFU — снимает fingerprint с ответившего на порту.

## Требование к backup.bash на клиенте

`backup.bash` обязан брать собственный `flock` на весь прогон (например,
`/run/lock/restic-backup.lock`): rc=255 не отличает «не соединились» от «соединение умерло
посреди бэкапа», и при обрыве SSH runner может запустить второй прогон по fallback-пути над
тем же staging. Клиентский шаблон уже содержит этот `flock` (занят — exit 75, runner увидит
rc не 0/255 и не пойдёт по fallback); при добавлении клиента проверяйте, что lock остался.

## stunnel client на сервере

TLS-путь — локальный stunnel client на сервере бэкапов: конфиг
`/etc/stunnel/restic/restic-clients.conf` (`0640 root:stunnel4`), unit
`restic-clients-stunnel.service` (`User=stunnel4`, в конфиге `foreground = yes`). Одна
секция на клиента (пример — `stunnel-clients.conf.example`):

    [external_example-ssh]
    client = yes
    accept = 0.0.0.0:6101
    connect = 203.0.113.10:8443
    sni = example.com
    verifyChain = yes
    CAfile = /etc/stunnel/restic/ca-bundle.crt
    checkHost = example.com

- `client = yes` обязателен (stunnel 5): без него секция с `accept` поднимется в
  server-режиме и TLS-путь не заработает.
- `accept` — локальный порт на сервере бэкапов; должен совпадать с `Port` блока
  `Host restic-<client>-tls` в ssh_config (в примере — 6101). `tunnel_port` в
  `clients.conf` — другое: reverse-туннель на стороне клиента (18000), с `accept` не
  связан. `connect` — адрес stunnel-сервера клиента (`<клиент>:8443`).
- N клиентов — N секций и N локальных портов: 6101 — первому, следующий — 6102 и т.д.
  Один общий 6101 на всех не годится: второй клиент молча уедет на первого.
- `sni`/`checkHost` = `restic_tls_server_name` клиента (CN/SAN сертификата), иначе
  `verifyChain`/`checkHost` не сойдутся; это DNS-имя из сертификата, не IP: для
  `external_example` — `example.com`, хотя `connect = 203.0.113.10:8443`.
- CA bundle `/etc/stunnel/restic/ca-bundle.crt`: internal-сертификаты (наша CA) требуют
  системные CA + `~/.ansible/restic-tls/ca.crt`, external с сертификатом доверенной
  публичной CA — только системные. Сборка — плейбуком (`/etc/stunnel/restic/ca.d/` →
  `assemble`). `verifyChain = no` не использовать: TLS-плечо обязано проверять сертификат
  клиента.
- Клиентский TLS-сертификат: `restic_tls_client_days: 1825`, автообновления нет;
  перевыпуск — `restic_tls_force_reissue: true` (internal).

Конфиг в подкаталоге `/etc/stunnel/restic/` — дистрибутивный `stunnel4.service`
(`FILES="/etc/stunnel/*.conf"`) его не подхватывает, выключать не нужно.

## Сеть

Клиентский плейбук и runner firewall не меняют. На сервере бэкапов rest-server слушает
`0.0.0.0:8000`, stunnel client — `0.0.0.0:<порт>` (6101, 6102, ...): `0.0.0.0` нужен для
доступа из контейнера Backrest через host-gateway (`host.docker.internal`). **Firewall
должен ограничивать эти порты**: 8000 и 6101+ не должны быть доступны снаружи (только
внутренняя сеть и host-gateway). TLS-плечо — исходящее соединение на `<клиент>:8443`.

## Коды возврата и логи

- `0` — успех;
- `1` — все пути/бэкап упали (или клиент уже запущен параллельно);
- `2` — ошибка конфига/использования (в т.ч. пустой clients.conf в `--all`).

Лог — в stderr с timestamp-ми (stdout остаётся за выводом удалённого `backup.bash`);
дублируется в syslog: `logger -t restic-backup` (если `logger` доступен). stderr
удалённого `backup.bash` (restic, `docker compose`, ssh) runner выводит живьём и сохраняет
во временный файл — по нему выбирается fallback. Поэтому `restic ... | tail -n 1` в
клиентском скрипте прячет весь вывод restic до завершения бэкапа; в шаблоне не рекомендуется.
Путь виден по строке `<client>: WARN: using fallback path: tls` (или `alt`).

Пер-клиент lock через `flock -n` в `RESTIC_BACKUP_LOCK_DIR` (по умолчанию
`$HOME/.cache/restic-backup`, создаётся 0700, `umask 077`) защищает от параллельных запусков;
не `/tmp` — там возможны symlink-атаки и доступ других пользователей. Lock эффективен
только если все запуски от одного пользователя (в контейнере Backrest — root). Логи
stunnel — в journald: `restic-ssh-stunnel` (клиент), `restic-clients-stunnel` (сервер).

В `--all` ошибка конфига клиента — failure именно этого клиента (exit 1), остальные идут дальше.
