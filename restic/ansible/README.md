# Ansible-обвязка restic-бэкапов

Настраивает сервер бэкапов и клиентов: пользователя и ключи, restic, скрипты бэкапа, stunnel,
rest-server, Backrest. Запускается вручную с контроллера, из папки `ansible/`.

- Переменные клиентов/fallback/CA и быстрый старт — в корневом `README.md`; серверные — в
  `host_vars/restic-server/vars.example.yml`.
- Runner (`clients.conf`, `ssh_config`, `known_hosts`, коды возврата, логи) — `server/README.md`.
- Решения и текущее состояние — `MEMORY.md`.

## Плейбуки

| Плейбук | Хосты | Назначение | Standalone |
| --- | --- | --- | --- |
| `restic-client.ansible.yml` | `restic_clients` | Пользователь, ключ, restic, `backup.bash`, sudoers | да |
| `restic-fallback.ansible.yml` | `restic_external` | Alt SSH :21337 + TLS stunnel :8443 (первым play импортирует CA) | да |
| `restic-ca.ansible.yml` | контроллер | CA в `restic_tls_ca_dir` | да |
| `restic-htpasswd.ansible.yml` | `restic_servers` | htpasswd-пользователи rest-server | да |
| `restic-server.ansible.yml` | `restic_servers` | Полный сервер (первым play импортирует htpasswd) | нет |
| `restic-transport.ansible.yml` | `restic_servers` | Только транспорт до клиентов | да |

## Inventory

| Зона | Хост | `ansible_host` | Fallback |
| --- | --- | --- | --- |
| `restic_internal` | `internal_example` | 192.0.2.10 | нет (только SSH :22) |
| `restic_external` | `external_example` | 203.0.113.10 | alt :21337 + TLS :8443, external-сертификат `example.com` |
| `restic_servers` | `restic-server` | `restic-backup` | — |

- Клиенты в `inventory.yml` не заведены — таблица показывает целевую схему; рабочие примеры —
  `host_vars/*_example/`.
- Несекретные переменные — `host_vars/<host>/vars.yml`, секреты — `vault.yml`; примеры —
  `host_vars/*_example/`. Общие (версия restic, CA, `restic_server_public_key`) — `all.vars`.
  Таблицы переменных — в корневом `README.md`.

## Порядок запуска

Первый прогон (из папки `ansible/`):

1. `ansible-playbook restic-fallback.ansible.yml` — CA на контроллере и fallback внешних клиентов.
2. `ansible-playbook restic-server.ansible.yml` — создаёт пользователя `restic` и ключ сервера,
   **осознанно падает** на сверке ключа (ключ только что создан и не вписан в inventory).
3. Вписать напечатанный публичный ключ в `all.vars.restic_server_public_key` в `inventory.yml`.
4. `ansible-playbook restic-client.ansible.yml` — ключ сервера попадает в `authorized_keys`.
5. `ansible-playbook restic-server.ansible.yml` — до конца.

Повторные прогоны идемпотентны; для одного клиента — `--limit <host>`.

## Что делают плейбуки

### restic-client (`restic_clients`)

- Пользователь `restic` (shell /bin/bash), `~/.ssh` 0700; `authorized_keys` — полная замена:
  только ключ сервера с `restrict,port-forwarding,permitlisten="127.0.0.1:<restic_tunnel_port>",
  command="sudo /usr/local/bin/backup.bash"`.
- restic (sha256 из релиза) + симлинк, `.resticpass` 0600, sudoers drop-in `/etc/sudoers.d/restic`
  (0440, visudo): `!requiretty` + NOPASSWD только на `backup.bash`.
- `backup.bash` (0750) — только при отсутствии: шаблон-заглушка с TODO, существующий файл
  операторский.

### restic-fallback (`restic_external`)

- CA первым play (идемпотентно, существующий не перезаписывается).
- `restic-sshd-alt.service` :21337 (`-p`, `PidFile=/run/restic-sshd-alt.pid`), `ExecStartPre`
  создаёт `/run/sshd`, в sshd-конфиге нет активного `ListenAddress`; основной sshd не трогается.
- `restic-ssh-stunnel.service` `0.0.0.0:8443` -> `127.0.0.1:22`; TLS-probe до ~10 с на хост.
- Сертификаты: internal — из CA в `/etc/stunnel/restic-ssh.{crt,key}`; external — исходные пути,
  проверка читаемости `stunnel4`.
- Чистка legacy drop-in'ов alt-порта одноразовая (без notify): основной sshd перезапускается
  вручную.

### restic-server (`restic_servers`)

- htpasswd первым play: без файла rest-server не стартует.
- Пользователь `restic` (password_lock, `groups: ""`), home сверяется с `restic_server_ssh_home`,
  ключ создаётся при первом прогоне.
- rest-server 0.14.0 (versioned + симлинк): `--append-only --private-repos --htpasswd-file`,
  `RequiresMountsFor=<CIFS>`; CIFS-опции без пробелов, data создаётся только если не смонтировано.
- `restic-boot-recover.timer` + service: раз в минуту CIFS-mount и старт rest-server/docker,
  если те упали из-за ещё не поднятой сети; после успеха timer гаснет.
- Runner (0750) только в контейнере Backrest; транспорт — `tasks/restic-transport.yml`; Backrest
  (project `backrest`, :9898) с preflight чужого compose и drop-in CIFS. Firewall плейбук не
  настраивает: 8000 и 6101+ обязан ограничивать firewall сервера.

## Standalone-плейбуки

- `restic-ca.ansible.yml`: создать CA раньше готовности клиентов; перевыпуск — удалить
  `ca.key`/`ca.crt` и повторить прогон.
- `restic-htpasswd.ansible.yml`: обновить/добавить REST-доступы, не трогая CIFS/stunnel/Backrest;
  самодостаточен (passlib/bcrypt, пользователь и каталог `rest-server`); рестарт rest-server —
  только если юнит есть.
- `restic-transport.ansible.yml`: обновить транспорт при добавлении/изменении клиента;
  предусловия — настроенный сервер (пользователь `restic` и ключ) и CA на контроллере;
  перезапускает stunnel и Backrest (только при изменении `ssh_config`); runner не обновляется.

## Секреты (ansible-vault)

- Клиенты: `restic_rest_password`, `restic_repo_password`; сервер: SMB-креденциалы CIFS. В git —
  только зашифрованные `host_vars/<host>/vault.yml`.
- Пароль vault: `~/.ansible/vault-pass-restic` (вне репозитория, 0600), подключён через
  `vault_password_file` в `ansible.cfg`.
- Правка: `ansible-vault edit host_vars/<host>/vault.yml`; rekey — `ansible-vault rekey
  --vault-password-file ~/.ansible/vault-pass-restic host_vars/<host>/vault.yml`.

## Гочи

- Первый прогон сервера: осознанное падение на сверке ключа — ключ печатается, вписать в inventory.
- Плейбук НЕ перезапускает основной sshd: после чистки legacy drop-in'ов вручную
  `systemctl restart ssh` (или `ssh.socket`); до этого alt-инстанс в crash-loop, возможен
  ложный ss-assert.
- Каталог CIFS data создаётся только при несмонтированном пути: на повторном прогоне chown/chmod
  по CIFS дадут EPERM.
- `getent` с `fail_key: false` возвращает null: проверка `| default(none) is not none`.
- `docker inspect`: `Config.Labels` может быть null — `default({}, true)` в preflight.
- TLS-клиентов 0: stop/disable `restic-clients-stunnel`, удалить юнит и `/etc/stunnel/restic`,
  затем `daemon_reload` (без name).
- Адрес клиентов — `ssh -G <ansible_host>` на контроллере (`ansible_host` может быть алиасом из
  `~/.ssh/config`); сам DNS не резолвит.
- `RequestTTY no` (ssh_config и командная строка): иначе из терминала
  `PTY allocation request failed` (`restrict` -> no-pty).
- `backup.bash` рендерится только при отсутствии; повторный рендер — удалить файл вручную.
- `flush_handlers` до TLS-probe и проверки портов: stunnel/sshd-alt перезапускаются до 8443/21337.

## Ссылки

- Корневой `README.md` — зоны, быстрый старт, переменные, сертификаты, сервер, логи.
- `server/README.md` — runner: `clients.conf`, `ssh_config`, `known_hosts`, сеть, коды, логи.
- `MEMORY.md` — решения, гочи, текущее состояние.
