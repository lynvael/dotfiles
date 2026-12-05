# Память проекта restic backups

## Схема (детали в README.md)

- Сервер: rest-server :8000 (append-only, private-repos, htpasswd, данные `/deploy/restic`) +
  Backrest UI :9898 в Docker.
- Сервер сам идёт на клиент по SSH под `restic` с `-R 127.0.0.1:<tunnel_port>`;
  `authorized_keys` форсит `command="sudo /usr/local/bin/backup.bash"`. Клиент наружу не ходит.
- Зоны: `restic_internal` — только SSH :22, fallback нет; `restic_external` — alt SSH :21337 +
  TLS stunnel :8443.
- Порядок путей runner'а: direct :22 -> alt :21337 -> TLS (stunnel сервера `0.0.0.0:6101` ->
  клиент :8443; из контейнера — `host.docker.internal:6101`).

## Решения

- `command=` когда-то содержал `/user/local/...` — опечатка, исправлена на
  `/usr/local/bin/backup.bash` (`templates/authorized_keys.j2`).
- Скрипт идёт через sudo от root: внутри нужны docker-команды, а группа `docker` запрещена.
  Поэтому в sudoers drop-in ещё `Defaults:restic !requiretty`.
- Два РАЗНЫХ пароля: `restic_rest_password` (htpasswd, URL `RESTIC_REPOSITORY`) и
  `restic_repo_password` (шифрование, `/home/restic/.resticpass`). Не смешивать.
- `backup.bash` — шаблон `backup_scripts/template.bash` -> `templates/backup.bash.j2`; TODO
  заполняются под клиента вручную. Заполненный пример — `backup_scripts/example.bash`.
- В `authorized_keys` только ключ сервера: аварийных ключей нет, доступ к клиенту возможен
  только через бэкап-команду. `restic_tunnel_port` — группа `restic_clients`, тот же порт в
  `backup.bash.j2`.
- `backup.bash` ставится только при отсутствии файла (stat + `when`): существующий считается
  операторским. Повторный рендер — удалить `/usr/local/bin/backup.bash` и прогнать плейбук.

## Ansible

- `inventory.yml` обезличен: хостов нет, зоны `restic_internal` / `restic_external` пустые.
  Примеры — `host_vars/internal_example/`, `host_vars/external_example/` (`vars.example.yml`,
  `vault.example.yml`); `restic_repo` = имя хоста.
- Секреты в ansible-vault: `host_vars/<host>/vars.yml` (открытые) + `vault.yml`
  (`restic_rest_password`, `restic_repo_password`). Пароль vault — `~/.ansible/vault-pass-restic`
  (0600, вне репо), подключён через `vault_password_file`.
- Серверный плейбук создаёт пользователя `restic` (password_lock, `groups: ""`, home сверяется
  с `restic_server_ssh_home`, иначе падение), ключ `~/.ssh/id_ed25519` — при отсутствии, без
  passphrase; `authorized_keys` — список `restic_server_user_ssh_keys` (админский ключ, не
  клиентские). Первый прогон осознанно падает на сверке с `restic_server_public_key` и печатает
  ключ. Порядок: fallback -> server (падает) -> ключ в inventory -> client -> server.
- CA вынесен в `restic-ca.ansible.yml`: `ca.key` (0600) + `ca.crt` в `restic_tls_ca_dir`,
  идемпотентно, существующий не перезаписывается. Причина отдельного play: `--limit localhost`
  для fallback не работает, `--tags` не спасает из-за сбора фактов.
- htpasswd вынесен в `restic-htpasswd.ansible.yml`: rest-server не стартует без файла; пакеты
  passlib/bcrypt ставит он же. `state: present` — пользователи вне inventory не удаляются.
  Рестарт rest-server — только если юнит уже установлен.
- Транспорт вынесен в `tasks/restic-transport.yml` (не отдельный play): `ssh_config`
  монтируется файлом, handler рестарта Backrest должен сработать после старта контейнера.
  Standalone `restic-transport.ansible.yml` требует готового ключа `restic` и CA.
- Адрес клиента разрешается на контроллере через `ssh -G <ansible_host>` (как у Ansible):
  `HostName` и stunnel `connect` получают фактический адрес, `HostKeyAlias`/`known_hosts`
  остаются по `ansible_host`. `ssh -G` DNS не резолвит; при ProxyJump адрес — с точки зрения
  bastion; без алиаса `ansible_host` уходит как есть (тогда в inventory IP).
- `restrict` включает `no-pty`: runner и ssh_config используют `RequestTTY no` (блок
  `Host restic-*`), иначе ssh печатает `PTY allocation request failed` (не фатально).
- ansible-lint проходит чисто (production), принятых исключений нет. Открытый minor: tempfile в
  `/tmp` может осиротеть при обрыве прогона.

## Сервер

- rest-server 0.14.0: versioned-бинарь + симлинк, флаги `--path` (НЕ `--data`) `--listen`
  `--append-only --private-repos --htpasswd-file`.
- htpasswd: `community.general.htpasswd`, bcrypt, имя = `restic_repo`, пароль =
  `restic_rest_password`. В Backrest репозиторий `/userdata/<restic_repo>` добавляется с паролем
  РЕПОЗИТОРИЯ `restic_repo_password`.
- `--append-only`/`--private-repos` действуют только на REST: Backrest видит `/userdata` локально
  (rw), prune/forget/backup-планы в нём запрещены.
- CIFS: mount-опции без пробелов (assert); каталог data создаётся, только если `findmnt` rc != 0
  (иначе chown/chmod дают EPERM); owner/group не задаются.
- boot-recover: `restic-boot-recover.timer` (раз в минуту) + service: `mountpoint || timeout 10
  mount`, затем `systemctl start rest-server docker`; после успеха `ExecStartPost` гасит timer.
  Причина: CIFS-mount падает раньше сети, `RequiresMountsFor` валит start job, systemd не retry'ит.
- stunnel-клиент: конфиг в подкаталоге `/etc/stunnel/restic/` (дистрибутивный unit не подхватит);
  без клиентов `restic_external` unit не создаётся, остатки чистятся.
- `accept`/rest-server слушают `0.0.0.0` ради host.docker.internal; firewall обязан закрывать
  8000 и 6101+ наружу.
- Docker: drop-in `docker.service.d/10-restic-mount.conf` (`RequiresMountsFor` CIFS); preflight
  чужого compose-проекта — fail с инструкцией; project_name `backrest`. Docker плейбук не ставит.
- Handler рестарта Backrest — на file-маунты: restic, `restic-backup-run.sh`, `ssh_config`.
  `ssh-client` — directory mount: после копирования ключа/known_hosts лишние файлы удаляются.
- Гочи: `getent` с `fail_key: false` даёт null (проверка `| default(none) is not none`);
  `Config.Labels` может быть null (`default({}, true)`).

## Runner

- Только в контейнере Backrest от root; расписание — Command Hook в UI, cron/timer нет.
- `ssh -F /etc/ssh/ssh_config <alias>`: `~/.ssh/config` игнорируется, критичные опции — в
  командной строке. `HostKeyAlias` обязателен (одна запись known_hosts на все пути).
- `ssh-client`: копия приватного ключа root-owned 0600 (чужой uid ssh не примет) и `known_hosts`
  полной заменой; в контейнере `/root/.ssh:ro`.
- Lock: `$HOME/.cache/restic-backup` (0700, umask 077), не `/tmp`; override
  `RESTIC_BACKUP_LOCK_DIR`, конфиг — `RESTIC_BACKUP_CLIENTS_CONF`.
- Контейнер должен содержать ssh, flock, timeout, tee (желательно logger): `check_deps` падает с
  `missing: <tool>`.
- `clients.conf`: `name|direct_alias|alt_alias|tls_alias|tunnel_port|rest_target`; вне
  `restic_external` alt/tls = direct.
- `backup.bash` обязан брать свой flock на весь прогон, иначе после обрыва SSH runner запустит
  второй прогон по fallback.
- Fallback останавливается на `Permission denied`, `Host key verification failed`, `Too many
  authentication failures`, `No such identity`, `Load key`, `remote port forwarding failed`
  (не добивать fail2ban). Прочие rc=255 — следующий путь; rc не 0/255 — ошибка скрипта, стоп.
- stunnel: `client = yes` обязателен; свой accept-порт на клиента (6101, 6102, ...).

## Клиенты (примеры)

- `internal_example` (`restic_internal`): только SSH :22. Скрипт — `backup_scripts/example.bash`:
  `pg_dumpall` + `cp -a` каталогов приложения (`/deploy/example/...`). Из бэкапа исключаются
  неконсистентные каталоги БД (заменяются логическим дампом), пустые и служебные каталоги.
  Staging — `/deploy/backup` (не `/var/tmp`: мало места), структура снапшота зеркалит `/deploy`.
  На клиентах часть данных может быть читабельна только root, а у оператора нет passwordless sudo —
  учитывается при настройке `backup.bash`/sudoers.
- `external_example` (`restic_external`): alt + TLS, cert mode external, пути
  `/deploy/etc-nginx/certs/example.com/` (`restic_tls_server_name: example.com`); known_hosts по
  адресу клиента; stunnel-порт 6101.

## Логи

- stunnel -> journald (`syslog = no`, `foreground = yes`): клиент `restic-ssh-stunnel`, сервер
  `restic-clients-stunnel`. `debug = notice` даёт `accepted connection` и `Connection closed`;
  TLS-детали — `debug = info`; файловый `output` не использовать (`ProtectSystem=strict`).
- Runner логируется в контейнере (stdout/stderr, `logger -t restic-backup`); в journald хоста не
  попадает — UI Backrest или `docker logs backrest`. Путь виден по
  `<client>: WARN: using fallback path: tls`.

## TODOs

- htpasswd-учётка `internal_example` на сервере — проверить/создать
  (`restic-htpasswd.ansible.yml`).

## Конвенции

- Документация и комментарии — на русском.
- Ansible запускается с контроллера; старый IaC/ansible — отдельный легаси, не переиспользуем.
- Личные имена и имена машин не упоминаем — только роли: контроллер, оператор, сервер бэкапов,
  клиент `internal_example` / `external_example`.
