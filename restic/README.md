# Бэкапы на restic

Restic-репозиторий живёт на сервере бэкапов и работает в режиме append-only: клиент умеет
только добавлять снапшоты, удалять данные не может. Каждый клиент пишет в свой подрепозиторий
(private-repos), доступ закрыт htpasswd.

Клиент наружу соединения не инициирует: сервер бэкапов сам ходит к клиенту по SSH под
пользователем `restic`, поднимает обратный туннель до rest-server, forced command запускает
клиентский скрипт бэкапа. Запуск — runner'ом `restic-backup-run.sh` из контейнера Backrest.

## Схема работы

```
Сервер бэкапов (restic-backup)               Клиент
┌──────────────────────────────────────┐   ┌──────────────────────────────────────┐
│ rest-server :8000 (0.0.0.0)          │   │ sshd :22, пользователь restic        │
│   данные: /deploy/restic (CIFS)      │   │                                      │
│   --append-only --private-repos      │   │ authorized_keys (одна строка):       │
│   --htpasswd-file                    │   │   restrict, port-forwarding,         │
│                                      │   │   permitlisten="127.0.0.1:18000",    │
│ Backrest :9898 (UI, Docker)          │   │   command="sudo /usr/local/bin/      │
│   /deploy/restic -> /userdata        │   │                 backup.bash"         │
│   restic, restic-backup-run.sh       │   │                                      │
│     (runner, в контейнере)           │   │ restic-sshd-alt.service :21337       │
│ stunnel client (restic_external):    │   │ restic-ssh-stunnel.service :8443     │
│   0.0.0.0:6101+ -> клиент:8443       │   │   -> 127.0.0.1:22 (только fallback)  │
└──────────────────────────────────────┘   │ /usr/local/bin/backup.bash (0750)    │
         ▲                                 │   flock /run/lock/restic-backup.lock │
         │                                 └──────────────────────────────────────┘
         │ reverse-туннель: 127.0.0.1:18000 на клиенте --> rest-server:8000
         │ runner (из контейнера Backrest) пробует пути по порядку,
         │ каждый путь прозванивается SSH-баннером до forced command:
         │   1. direct — SSH :22
         │   2. alt    — SSH :21337             (только restic_external)
         │   3. tls    — stunnel 0.0.0.0:6101+ -> клиент :8443 -> sshd :22
         │ ssh -R 127.0.0.1:18000:host.docker.internal:8000 <alias>
```

По шагам:

1. На сервере бэкапов работают rest-server (:8000, данные на CIFS) и Backrest (:9898, Docker, `/deploy/restic` -> `/userdata`).
2. Триггер-план Backrest (`<client>_plan`, создаёт роль `restic_server`, тег `backrest`) вызывает runner `restic-backup-run.sh <client>` из контейнера (от root).
3. Runner прозванивает пути по порядку: direct :22 -> alt :21337 (`restic_external`) -> TLS
   (stunnel сервера -> клиент :8443 -> `127.0.0.1:22`); баннер не `SSH-*` = путь мёртв.
4. Runner подключается под `restic` и поднимает reverse-туннель `127.0.0.1:18000` ->
   `host.docker.internal:8000` (rest-server через host-gateway контейнера Backrest).
5. `authorized_keys` клиента ограничивает ключ: forwarding только на `127.0.0.1:18000`, при входе sshd принудительно запускает `sudo /usr/local/bin/backup.bash`.
6. `backup.bash` берёт flock и запускает restic: снапшот в подрепозиторий клиента (REST, append-only); сессия и туннель закрываются. Просмотр и восстановление — через Backrest.

`backup.bash` работает через sudo от root: в нём могут быть docker-команды, а добавлять `restic` в группу `docker` нельзя (это дало бы root-доступ к хосту).

## Состав репозитория

| Путь | Назначение |
| --- | --- |
| `site.server.yml`, `site.clients.yml` | Входные точки: сервер бэкапов и клиенты |
| `inventory.yml`, `host_vars/`, `ansible.cfg` | Inventory и переменные хостов, конфиг Ansible |
| `roles/`, `tasks/validate-inventory.yml` | Ansible-роли и валидатор inventory |
| `roles/restic_server/files/restic-backup-run.sh` | Runner запуска бэкапов клиентов с fallback (только в контейнере Backrest); роль `restic_server` деплоит его в `/usr/local/bin/restic-backup-run.sh` |

Каталога `client` нет: `authorized_keys` клиента рендерится из `roles/restic_client/templates/authorized_keys.j2`.

`host_vars` в репозитории — только примеры (`*.example.yml`): для рабочего прогона скопируйте их в `vars.yml`/`vault.yml` и заполните значения.

## Зоны клиентов и fallback

Зоны в `inventory.yml`:

| Зона | Доступ | Текущие хосты (ноябрь 2026) |
| --- | --- | --- |
| `restic_internal` (внутри `restic_clients`) | только SSH :22, fallback не настраивается | `internal_example` — `ansible_host: 192.0.2.10` |
| `restic_external` (внутри `restic_clients`) | SSH :22 + alt :21337 + TLS :8443 | `external_example` — `ansible_host: 203.0.113.10` |
| `restic_servers` | сам сервер бэкапов | `restic-server` — `ansible_host: restic-backup` |

Пути runner'а:

- **direct** — SSH :22, доступен всем клиентам;
- **alt** — SSH :21337, отдельный sshd-инстанс `restic-sshd-alt.service` (тот же sshd_config, host keys, `authorized_keys`); основной sshd :22 не трогается. Только `restic_external`;
- **tls** — stunnel-клиент на сервере (`0.0.0.0:6101+` -> клиент :8443) -> stunnel клиента `restic-ssh-stunnel.service` (`0.0.0.0:8443` -> `127.0.0.1:22`). Только `restic_external`.

Клиенты вне `restic_external`: fallback нет, в `clients.conf` alt/tls-алиасы = direct-алиас.

## Входные точки и роли

Всё лежит в корне `restic/`; порядок запуска — в разделах «Быстрый старт» и «Серверная часть».

- `site.server.yml` (`restic_servers`): сервер бэкапов — роль `restic_server`: пользователь `restic` и ключ, restic, htpasswd, rest-server (CIFS, append-only, private-repos), runner, транспорт (clients.conf, ssh_config, ключ и `known_hosts`, stunnel-клиент), Backrest в Docker, проверки, регистрация репозиториев и триггер-планов `<client>_plan` через HTTP API.
- `site.clients.yml`: роль `restic_ca` — CA на контроллере (`~/.ansible/restic-tls`, идемпотентно); роль `restic_client` (все `restic_clients`) — пользователь `restic`, ключ сервера в `authorized_keys`, бинарь restic, `.resticpass`, `backup.bash` (при отсутствии файла), sudoers; роль `restic_fallback` (только `restic_external`) — `restic-sshd-alt.service` (:21337), `restic-ssh-stunnel.service` (:8443), проверки баннера за TLS и listener'а.
- Первая задача обеих входных точек — валидация inventory (`tasks/validate-inventory.yml`, localhost, `tags: always`).
- Частичные прогоны — тегами: `site.server.yml --tags htpasswd|transport|backrest`, `site.clients.yml --tags ca|client|fallback`.

## Быстрый старт

Команды из папки `restic/`:

```bash
ansible restic_clients -m ping
ansible-playbook site.clients.yml               # CA + клиенты + fallback
# один хост:
ansible-playbook site.clients.yml --limit internal_example
```

- Секреты `restic_repo_password`, `restic_rest_password` — в `host_vars/<host>/vault.yml`
  (ansible-vault): `ansible-vault edit host_vars/<host>/vault.yml`; пароль vault в
  `~/.ansible/vault-pass-restic` (`ansible.cfg`).
- Сервер бэкапов — отдельная входная точка `site.server.yml`; первый запуск:
  server (осознанно падает на сверке ключа) -> вписать ключ в inventory ->
  clients -> server до конца; подробности: «Серверная часть».

## Переменные

### Общие (`all.vars` и группа `restic_clients` в `inventory.yml`)

| Переменная | Дефолт | Смысл |
| --- | --- | --- |
| `restic_version` | `0.19.1` | Версия бинаря (общая для клиентов и сервера), скачивается из GitHub-релизов |
| `restic_arch` | `linux_amd64` | Архитектура бинаря |
| `restic_sha256` | `f415415624dcc452f2a02b8c33641791a8c6d6d3b65bbb3543fcf9a25151585c` | SHA256 архива `.bz2`, проверяется при загрузке |
| `restic_server_public_key` | `ssh-ed25519 AAAA... restic@restic-server` | Публичный ключ сервера, кладётся в `authorized_keys` клиентов; фактический ключ в `inventory.yml` (генерируется ролью `restic_server`, при первом прогоне вписывается вручную) |
| `restic_tunnel_port` | `18000` | Reverse-туннель `127.0.0.1:<port>` -> rest-server; зашит в `permitlisten` ключа |

### Хост (`host_vars/<host>/vars.yml`)

| Переменная | Дефолт | Смысл |
| --- | --- | --- |
| `restic_repo` | нет; `internal_example`: `internal_example`, `external_example`: `external_example` | Имя подрепозитория на сервере; совпадает с htpasswd-пользователем. Не секрет |
| `restic_repo_password` | нет, обязателен (vault) | Пароль шифрования репозитория; кладётся в `/home/restic/.resticpass` (0600, restic:restic) |
| `restic_rest_password` | нет, обязателен (vault) | REST-пароль (htpasswd) в URL репозитория в `backup.bash` |

### Fallback (группа `restic_external` в `inventory.yml`, override в `host_vars`)

| Переменная | Дефолт | Смысл |
| --- | --- | --- |
| `restic_ssh_alt_port` | `21337` | Порт `restic-sshd-alt.service` |
| `restic_tls_port` | `8443` | Порт stunnel-обёртки (`0.0.0.0:<port>` -> `127.0.0.1:22`) |
| `restic_tls_cert_mode` | `internal` / `external`, задаётся явно (сейчас в inventory — `external`) | `internal` — сертификат от CA на контроллере; `external` — существующий cert/key на клиенте |
| `restic_tls_server_name` | `{{ inventory_hostname }}` | CN и SAN сертификата; для external — домен из сертификата, не IP |
| `restic_tls_client_days` | `1825` | Срок жизни internal-сертификата |
| `restic_tls_force_reissue` | `false` | Перевыпустить internal-сертификат на следующем прогоне (флаг временный) |

### CA

| Переменная | Дефолт | Смысл |
| --- | --- | --- |
| `restic_tls_ca_dir` | `~/.ansible/restic-tls` | CA на контроллере, вне репозитория: `ca.key`, `ca.crt`, `ca.srl`, `clients/<host>.*`; CA один на всех хостов, per-host не переопределять (`all.vars` в `inventory.yml`) |
| `restic_ca_cn` | `restic-backup-ca` | CN CA-сертификата (defaults роли `restic_ca`) |
| `restic_ca_days` | `3650` | Срок жизни CA (defaults роли `restic_ca`) |

CA создаётся автоматически в `site.clients.yml` (плей до плеев клиентов, идемпотентно); перевыпуск — удалить `ca.key`/`ca.crt` и повторить прогон.

### External-сертификат (`host_vars`, только при `restic_tls_cert_mode: external`)

| Переменная | Дефолт | Смысл |
| --- | --- | --- |
| `restic_tls_external_cert` | нет, обязателен | Путь к существующему сертификату на клиенте; stunnel использует его по исходному пути |
| `restic_tls_external_key` | нет, обязателен | Путь к ключу; пользователь `stunnel4` должен уметь его читать (плейбук проверяет) |

Серверные переменные (`rest_server_*`, `restic_server_*`) описаны комментариями в `host_vars/restic-server/vars.example.yml` — отдельной таблицы нет.

## Режимы сертификата

- **`internal`** (дефолт): сертификат выпускает CA на контроллере (`{{ restic_tls_ca_dir }}/clients/<host>.{key,csr,ext,crt}`), cert/key копируются в `/etc/stunnel/restic-ssh.{crt,key}` (0644 root:root / 0600 stunnel4:stunnel4); `ca.crt` входит в CA bundle серверного stunnel.
- **`external`**: stunnel использует исходные пути, копии нет. Требования: пути вне `/home`
  и `/root` (`ProtectHome=true`); `stunnel4` читает и cert, и key (плейбук проверяет; типовой
  LE-ключ `root:root 0600` не читается — `chgrp stunnel4 <key> && chmod 0640 <key>` или ACL);
  `restic_tls_server_name` = домен из сертификата; автообновление certbot + reload
  `restic-ssh-stunnel.service`. Текущий пример: `external_example` — cert/key
  `/deploy/etc-nginx/certs/example.com/custom.crt` и `custom.key`,
  `restic_tls_server_name: example.com`.
- **`restic_tls_force_reissue: true`** — перевыпустить internal-сертификат (старые
  `clients/<host>.*` удаляются); нужно после смены `restic_tls_server_name` или CA. Задаётся в
  `host_vars` или `-e`, запускается `site.clients.yml --tags fallback`, затем возвращается `false`.

## Серверная часть

Сервер бэкапов (хост `restic-server`, группа `restic_servers`) настраивает
роль `restic_server` (входная точка `site.server.yml`). Ключевое:

- пользователь `restic` на сервере (пароль заблокирован, вход только по ключу, доп. группы снимаются при каждом прогоне), ключ `/home/restic/.ssh/id_ed25519` генерируется ролью при отсутствии;
- rest-server 0.14.0 на хосте (versioned-бинарь + симлинк, systemd), данные на CIFS-шаре (`/deploy/restic`), флаги `--append-only --private-repos --htpasswd-file`;
- htpasswd `/etc/rest-server/htpasswd`: пользователь = `restic_repo` клиента, пароль = `restic_rest_password` (задача `htpasswd` роли `restic_server`, до старта rest-server);
- runner `/usr/local/bin/restic-backup-run.sh` работает только в контейнере Backrest от root; расписание — триггер-план `<client>_plan` (хук `restic-backup-run.sh <client>`, регистрирует роль `restic_server`, тег `backrest`), тайминг ставится в UI; cron/timer нет;
- транспорт до клиентов: `/etc/restic-backup/` (`clients.conf`, `ssh/ssh_config` — файлом в контейнере в `/etc/ssh/ssh_config`, `ssh-client` — ключ + `known_hosts`, в контейнере `/root/.ssh`); stunnel-клиент (конфиг `/etc/stunnel/restic/`, unit `restic-clients-stunnel`, порты 6101+);
- Backrest (Docker, UI :9898, `v1.14.1`, `/deploy/restic` -> `/userdata`).

Порядок первого запуска (из папки `restic/`):

1. `ansible-playbook site.server.yml` — создаёт пользователя и ключ, **осознанно
   падает** на сверке с `restic_server_public_key` (не ошибка конфигурации), печатает ключ.
2. Вписать напечатанный ключ в `inventory.yml` (`all.vars.restic_server_public_key`).
3. `ansible-playbook site.clients.yml` — CA создаётся автоматически (плей до клиентов),
   ключ попадает в `authorized_keys` клиентов.
4. `ansible-playbook site.server.yml` — проходит до конца.

Оговорка: хосты из inventory без заполненных `host_vars` уронят валидацию
inventory; до заполнения переменных работайте с ними через `--limit <host>`.

Ручные шаги в Backrest (UI :9898):

- заполнить vault учёткой HTTP API Backrest (`restic_server_backrest_api_user` /
  `restic_server_backrest_api_password`) — `host_vars/restic-server/vault.yml`;
- в UI остаётся только тайминг планов: расписание триггер-плана `<client>_plan`.
  Репозитории `/userdata/<restic_repo>` (пароль **репозитория**
  `restic_repo_password`) и сами планы (хук
  `/usr/local/bin/restic-backup-run.sh <client>`) создаёт роль `restic_server`
  (тег `backrest`) через HTTP API; prune/forget/backup-планы в
  Backrest запрещены — см. «Ограничения».

## Логи и диагностика

stunnel пишет в journald: в конфигах `syslog = no` + `foreground = yes` (`stunnel-restic.conf.j2`, `stunnel-clients.conf.j2`), юниты systemd ловят stderr.

- Клиент (`restic_external`): `journalctl -u restic-ssh-stunnel`; сервер: `journalctl -u restic-clients-stunnel`.
- При `debug = notice` (уже стоит в шаблонах): `Service [restic-ssh] accepted connection from ...` (клиент; у сервера секция называется `<client>-ssh`) и `Connection closed: N byte(s) sent to TLS, M byte(s) sent to socket` — ненулевые байты = трафик реально шёл.
- Для доказательства TLS (версия, ciphersuite, проверка сертификата) поднять `debug = info` в `roles/restic_fallback/templates/stunnel-restic.conf.j2` и `roles/restic_server/templates/stunnel-clients.conf.j2`; `debug = 7` не нужно.
- Файловый лог (`output = ...`) не рекомендуется: в юнитах `ProtectSystem=strict`, нужен `ReadWritePaths` + ротация.
- stdout/stderr runner'а и `logger -t restic-backup` остаются в контейнере (нет маунта `/dev/log`), в journald хоста не попадают: хук-логи в UI Backrest или `docker logs backrest`; выбранный путь виден по строке `<client>: WARN: using fallback path: tls` (или `alt`).

```bash
journalctl -u restic-ssh-stunnel --since "1 hour ago" | grep -E 'accepted connection|Connection closed'
journalctl -u restic-clients-stunnel --since "1 hour ago" | grep -E 'accepted connection|Connection closed'
docker logs backrest 2>&1 | grep 'restic-backup'
```

## Ручная настройка клиента (справочно)

Чек-лист на клиенте от root. Все шаги автоматизированы ролью `restic_client`
(`site.clients.yml`); исключение — `backup.bash` ставится только при
отсутствии файла (существующий считается операторским).

1. **Пользователь**: `useradd -s /bin/bash -m restic`. Проверка: `id restic`.
2. **Ключ сервера** — `roles/restic_client/templates/authorized_keys.j2`, одна строка, в `/home/restic/.ssh/authorized_keys` (0600 restic:restic, `.ssh` 0700):

   ```bash
   install -d -m 700 -o restic -g restic /home/restic/.ssh
   cat > /home/restic/.ssh/authorized_keys <<'EOF'
   restrict,port-forwarding,permitlisten="127.0.0.1:18000",command="sudo /usr/local/bin/backup.bash" ssh-ed25519 AAAA... restic@restic-server
   EOF
   chown restic:restic /home/restic/.ssh/authorized_keys && chmod 600 /home/restic/.ssh/authorized_keys
   ```

   Роль заменяет файл целиком из шаблона; `restrict` включает `no-pty`.
3. **`/usr/local/bin/backup.bash`** (0750 root:root): шаблон `roles/restic_client/templates/backup.bash.j2` (роль `restic_client`) берёт flock `/run/lock/restic-backup.lock` (при занятом lock — exit 75), задаёт `RESTIC_REPOSITORY` (rest:http://...:18000/...) и `RESTIC_PASSWORD_FILE=/home/restic/.resticpass`; TODO заполняется под клиента. `restic_repo_password` кладётся в `/home/restic/.resticpass` (0600) отдельно; повторный рендер — удалить файл и прогнать `site.clients.yml`.
4. **sudoers** `/etc/sudoers.d/restic`: `Defaults:restic !requiretty` и `restic ALL=(root) NOPASSWD: /usr/local/bin/backup.bash`. Проверка: `visudo -cf /etc/sudoers.d/restic`.
5. **restic 0.19.1**: `restic_0.19.1_linux_amd64.bz2` из GitHub-релизов (роль `restic_install` сверяет SHA256 `restic_sha256`), `install` в `/usr/local/bin/restic_0.19.1_linux_amd64` + симлинк `/usr/local/bin/restic`. Проверка: `/usr/local/bin/restic version`.
6. **Проверка связки** — подключение под ключом сервера всегда запускает реальный бэкап
   (forced command). Выполнять так же, как runner, из контейнера Backrest:

   ```bash
   docker exec backrest ssh -F /etc/ssh/ssh_config \
     -R 127.0.0.1:18000:host.docker.internal:8000 \
     restic-internal-example-direct
   ```

   Ожидание: shell не открывается, `backup.bash` отрабатывает, сессия закрывается, в Backrest
   появляется снапшот (:9898). Хостовый `ssh -R` с `host.docker.internal` не работает: имя
   резолвится только в контейнере.

## Ограничения и подводные камни

- Firewall на клиентах (22, 21337, 8443) уже настроен; плейбуки и runner его не меняют. На сервере бэкапов `8000` и `6101+` слушают `0.0.0.0` ради host-gateway из контейнера — снаружи их должен ограничивать firewall.
- `--append-only`/`--private-repos` действуют только на REST-сервере: Backrest видит `/userdata` локально (rw) — в Backrest запрещены prune/forget/backup-планы (только просмотр/restore + Command Hook).
- `backup.bash` берёт flock `/run/lock/restic-backup.lock`, при занятом lock — exit 75: runner видит rc, не равный 0/255, и не запускает второй прогон по fallback.
- Alt SSH — отдельный sshd-инстанс (`sshd -D -p 21337`, `PidFile=/run/restic-sshd-alt.pid`); основной sshd :22, его конфиг и сессии не трогаются.
- External-ключ обычно root-only: `chgrp stunnel4` + `chmod 0640` или ACL, пути вне `/home` и `/root`; после обновления — `systemctl reload restic-ssh-stunnel.service`.
- `verifyChain = no` в серверном stunnel не использовать: TLS-плечо обязано проверять сертификат клиента.
- `restrict` в `authorized_keys` включает `no-pty`: runner ходит с `RequestTTY no` (в ssh_config — `RequestTTY no` в блоке `Host restic-*`); иначе из терминала ssh печатает `PTY allocation request failed on channel 0` (не фатально).
- `known_hosts` runner'а пишется полной заменой; записи собирает плейбук (`ssh-keyscan -t ed25519` с контроллера по адресу каждого клиента), отпечатки печатаются в выводе плейбука; TOFU в рантайме нет (`StrictHostKeyChecking yes`).
- File-маунты в контейнер (restic, `restic-backup-run.sh`, `ssh_config`) после изменения на хосте требуют перезапуска контейнера: плейбук — handler'ом, вручную — `docker restart backrest`.
