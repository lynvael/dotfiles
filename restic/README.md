# Бэкапы на restic

Репозиторий restic живёт на сервере бэкапов в режиме append-only: клиент только добавляет
снапшоты, у каждого свой подрепозиторий (`--private-repos`), доступ закрыт htpasswd.
Клиент наружу не ходит: сервер сам идёт к нему по SSH под `restic`, поднимает reverse-туннель
до rest-server, forced command запускает `backup.bash`.

## Схема работы

```
Сервер бэкапов (restic-backup)             Клиент
--------------------------------------     ----------------------------------------------
rest-server :8000 (0.0.0.0)                sshd :22, пользователь restic
  /deploy/restic (CIFS)                    authorized_keys (одна строка):
  --append-only --private-repos              restrict, port-forwarding,
  --htpasswd-file                            permitlisten="127.0.0.1:18000",
Backrest :9898 (UI, Docker)                  command="sudo /usr/local/bin/backup.bash"
  /deploy/restic -> /userdata              restic-sshd-alt.service :21337
  runner restic-backup-run.sh              restic-ssh-stunnel.service :8443
stunnel client (restic_external):            -> 127.0.0.1:22 (только fallback)
  0.0.0.0:6101+ -> клиент :8443            backup.bash (0750), flock /run/lock

        ▲
        │ reverse-туннель 127.0.0.1:18000 на клиенте -> rest-server:8000
        │ пути по порядку: direct :22 -> alt :21337 (restic_external) -> tls
        │   stunnel 0.0.0.0:6101+ -> клиент :8443 -> sshd :22
        │ ssh -R 127.0.0.1:18000:host.docker.internal:8000 <alias>
```

Command Hook Backrest запускает `restic-backup-run.sh --all` в контейнере от root. Runner
прозванивает путь SSH-баннером (не `SSH-*` — мёртв), идёт под `restic`, поднимает туннель до
`host.docker.internal:8000`, затем forced command запускает `sudo /usr/local/bin/backup.bash`:
скрипт берёт flock, пишет снапшот (REST, append-only) и закрывает сессию. Restore — в Backrest.
Sudo нужен ради docker-команд, группа `docker` дала бы root-доступ к хосту.

## Состав репозитория

| Путь | Назначение |
| --- | --- |
| `ansible/` | Плейбуки, `inventory.yml`, `host_vars/`, `templates/`, `tasks/` |
| `server/restic-backup-run.sh` | Runner бэкапов с fallback (только в контейнере Backrest) |
| `server/clients.conf.example`, `server/stunnel-clients.conf.example` | Образцы конфигов runner'а и stunnel-клиента сервера |
| `backup_scripts/template.bash` | Шаблон клиентского `backup.bash` (TODO) |
| `backup_scripts/example.bash` | Заполненный `backup.bash` — пример |

## Зоны клиентов и fallback

| Зона | Доступ | Хосты |
| --- | --- | --- |
| `restic_internal` | только SSH :22, fallback не настраивается | `internal_example` |
| `restic_external` | SSH :22 + alt :21337 + TLS :8443 | `external_example` |
| `restic_servers` | сам сервер бэкапов | `restic-server` (`ansible_host: restic-backup`) |

- **direct** — SSH :22, доступен всем клиентам.
- **alt** — SSH :21337, отдельный sshd `restic-sshd-alt.service` (`sshd -D -p 21337`,
  `PidFile=/run/restic-sshd-alt.pid`); основной sshd :22 не трогается. Только `restic_external`.
- **tls** — stunnel сервера (`0.0.0.0:6101+` -> клиент :8443) -> stunnel клиента
  `restic-ssh-stunnel.service` (`0.0.0.0:8443` -> `127.0.0.1:22`). Только `restic_external`.
- Клиентам вне `restic_external` fallback не настраивается: alt/tls-алиасы в `clients.conf`
  равны direct-алиасу.

## Быстрый старт

Из папки `ansible/`:

```bash
ansible-playbook restic-client.ansible.yml
ansible-playbook restic-fallback.ansible.yml   # только restic_external
ansible-playbook restic-client.ansible.yml --limit internal_example
```

- Секреты `restic_repo_password`, `restic_rest_password` — в `host_vars/<host>/vault.yml`
  (ansible-vault), пароль vault — в `~/.ansible/vault-pass-restic` (`ansible.cfg`).
- Первый запуск сервера идёт другим порядком: fallback -> server (осознанно падает на сверке
  ключа) -> ключ в inventory -> client -> server до конца. См. «Серверная часть».

## Переменные

| Переменная | Где | Значение | Смысл |
| --- | --- | --- | --- |
| `restic_version` | `all.vars` | `0.19.1` | Версия бинаря, общая для клиентов и сервера; GitHub-релизы |
| `restic_arch` | `all.vars` | `linux_amd64` | Архитектура бинаря |
| `restic_sha256` | `all.vars` | в `inventory.yml` | SHA256 архива `.bz2`, сверяется при загрузке |
| `restic_server_public_key` | `all.vars` | вписывается вручную | Публичный ключ сервера для `authorized_keys` клиентов |
| `restic_tunnel_port` | `restic_clients` | `18000` | Reverse-туннель `127.0.0.1:<port>`; зашит в `permitlisten` |
| `restic_repo` | `host_vars/<host>/vars.yml` | имя хоста | Подрепозиторий на сервере = htpasswd-пользователь, не секрет |
| `restic_repo_password` | `host_vars` (vault) | обязателен | Пароль шифрования репозитория; кладётся в `/home/restic/.resticpass` (0600) |
| `restic_rest_password` | `host_vars` (vault) | обязателен | REST-пароль (htpasswd) в URL репозитория в `backup.bash` |
| `restic_ssh_alt_port` | `restic_external` | `21337` | Порт `restic-sshd-alt.service` |
| `restic_tls_port` | `restic_external` | `8443` | Порт stunnel-обёртки (`0.0.0.0:<port>` -> `127.0.0.1:22`) |
| `restic_tls_cert_mode` | `restic_external` | `internal` / `external` | `internal` — сертификат от CA контроллера; `external` — готовый cert/key на клиенте |
| `restic_tls_server_name` | `restic_external` | `{{ inventory_hostname }}` | CN и SAN; для external — домен из сертификата, не IP |
| `restic_tls_client_days` | `restic_external` | `1825` | Срок жизни internal-сертификата |
| `restic_tls_force_reissue` | `restic_external` | `false` | Перевыпустить internal-сертификат на следующем прогоне |

Примеры host_vars — `host_vars/internal_example/`, `host_vars/external_example/`.

CA (`all.vars`): `restic_tls_ca_dir` (`~/.ansible/restic-tls`: `ca.key`, `ca.crt`, `ca.srl`,
`clients/<host>.*`), `restic_tls_ca_cn` (`restic-backup-ca`), `restic_tls_ca_days` (`3650`). Один
на всех хостов; создаётся `restic-ca.ansible.yml`, перевыпуск — см. «Режимы сертификата».

External-сертификат: `restic_tls_external_cert`, `restic_tls_external_key` — готовые cert/key на
клиенте (обязательны при `external`). Серверные `rest_server_*`/`restic_server_*` — в
`ansible/host_vars/restic-server/vars.example.yml`.

### Режимы сертификата

- **`internal`**: CA на контроллере выпускает `clients/<host>.{key,csr,ext,crt}`, копии в
  `/etc/stunnel/restic-ssh.{crt,key}` (0644 root:root / 0600 stunnel4:stunnel4), `ca.crt` — в CA
  bundle серверного stunnel.
- **`external`**: исходные пути без копий, вне `/home` и `/root` (`ProtectHome=true`); `stunnel4`
  должен читать cert и key (`chgrp stunnel4` + `chmod 0640` или ACL); `restic_tls_server_name` =
  домен из сертификата, reload `restic-ssh-stunnel.service` после обновления. Пример:
  `external_example`, `/deploy/etc-nginx/certs/example.com/`, `example.com`.
- **`force_reissue`**: старые `clients/<host>.*` удаляются; нужен после смены
  `restic_tls_server_name` или CA, после fallback возвращается `false`.

## Серверная часть

Сервер (хост `restic-server`, группа `restic_servers`) настраивает
`ansible/restic-server.ansible.yml`:

- пользователь `restic` (пароль заблокирован, вход по ключу, доп. группы снимаются каждым
  прогоном), ключ `/home/restic/.ssh/id_ed25519` генерируется при отсутствии;
- rest-server 0.14.0 (versioned-бинарь + симлинк, systemd), данные на CIFS (`/deploy/restic`),
  флаги `--append-only --private-repos --htpasswd-file`;
- htpasswd `/etc/rest-server/htpasswd`: пользователь = `restic_repo`, пароль =
  `restic_rest_password` (`restic-htpasswd.ansible.yml`, первый play);
- runner `/usr/local/bin/restic-backup-run.sh` — только в контейнере Backrest от root;
  расписание — Command Hook в UI (`restic-backup-run.sh --all`), cron/timer нет;
- транспорт `/etc/restic-backup/`: `clients.conf`, `ssh/ssh_config` (файловый маунт в
  `/etc/ssh/ssh_config`), `ssh-client` (ключ и `known_hosts`, в контейнере `/root/.ssh`);
  stunnel-клиент `/etc/stunnel/restic/`, unit `restic-clients-stunnel`, порты 6101+;
- Backrest: Docker, UI :9898, `v1.14.1`, `/deploy/restic` -> `/userdata`.

Порядок первого запуска (из папки `ansible/`):

1. `ansible-playbook restic-fallback.ansible.yml` — CA на контроллере и fallback клиентов.
2. `ansible-playbook restic-server.ansible.yml` — создаёт пользователя и ключ, **осознанно
   падает** на сверке с `restic_server_public_key` (не ошибка конфигурации), печатает ключ.
3. Вписать ключ в `inventory.yml` (`all.vars.restic_server_public_key`).
4. `ansible-playbook restic-client.ansible.yml` — ключ попадает в `authorized_keys` клиентов.
5. `ansible-playbook restic-server.ansible.yml` — проходит до конца.

Ручные шаги в Backrest (UI :9898): добавить репозиторий `/userdata/<restic_repo>` с паролем
**репозитория** `restic_repo_password` (не REST-паролем); Command Hook —
`/usr/local/bin/restic-backup-run.sh --all`. Prune/forget/backup-планы в Backrest запрещены,
см. «Ограничения». Детали: `ansible/README.md`, `server/README.md`.

## Логи и диагностика

stunnel пишет в journald (`syslog = no` + `foreground = yes`, юниты ловят stderr):

- клиент (`restic_external`) — `journalctl -u restic-ssh-stunnel`, сервер —
  `journalctl -u restic-clients-stunnel`;
- `debug = notice` (уже в шаблонах) даёт `accepted connection from ...` и `Connection closed:
  N byte(s) sent to TLS, M byte(s) sent to socket`; ненулевые байты — трафик шёл;
- детали TLS — `debug = info` в обоих шаблонах (`debug = 7` не нужен); файловый `output = ...`
  не использовать: в юнитах `ProtectSystem=strict`, нужны `ReadWritePaths` и ротация;
- stdout/stderr runner'а и `logger -t restic-backup` остаются в контейнере (нет `/dev/log`):
  UI Backrest или `docker logs backrest`; путь — `<client>: WARN: using fallback path: tls`.

```bash
journalctl -u restic-ssh-stunnel --since "1 hour ago" | grep -E 'accepted connection|Connection closed'
docker logs backrest 2>&1 | grep 'restic-backup'
```

## Ограничения и подводные камни

- Firewall на клиентах (22, 21337, 8443) уже настроен; плейбуки и runner его не меняют. На
  сервере `8000` и `6101+` слушают `0.0.0.0` ради host-gateway — снаружи их ограничивает firewall.
- `--append-only`/`--private-repos` действуют только на REST-сервере: Backrest видит `/userdata`
  локально (rw), поэтому prune/forget/backup-планы запрещены (только restore и Command Hook).
- `backup.bash` держит flock `/run/lock/restic-backup.lock`; занят — exit 75, runner видит rc не
  0/255 и не запускает второй прогон по fallback.
- External-ключ обычно root-only: `chgrp stunnel4` + `chmod 0640` или ACL; `verifyChain = no` в
  серверном stunnel не использовать — TLS-плечо обязано проверять сертификат.
- `restrict` включает `no-pty`: runner ходит с `RequestTTY no` (в ssh_config — блок
  `Host restic-*`), иначе ssh из терминала печатает `PTY allocation request failed` (не фатально).
- `known_hosts` runner'а пишется полной заменой из `restic_server_known_hosts`: TOFU нет,
  fingerprint сверять по независимому каналу.
- File-маунты в контейнер (restic, `restic-backup-run.sh`, `ssh_config`) после изменения на
  хосте требуют рестарта: плейбук — handler'ом, вручную — `docker restart backrest`.

## Ссылки

- `ansible/README.md` — плейбуки, порядок запуска, vault, гочи.
- `server/README.md` — runner: пути, `clients.conf`, `ssh_config`, `known_hosts`, stunnel-клиент,
  коды возврата.
- `MEMORY.md` — решения, гочи, текущее состояние.
