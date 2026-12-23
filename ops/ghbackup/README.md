# Ночная копия GitHub

Каждую ночь скачивает все репозитории организации и складывает их на диск своего сервера.
Список репозиториев скрипт берёт у GitHub сам, новые попадают в копию без настройки.

| Входит в копию | Не входит |
|---|---|
| Все ветки и теги, головы всех PR (даже если ветка удалена) | Секреты Actions, правила веток, настройки, доступы |
| Issues и PR с описаниями, комментариями и ревью | Файлы, приложенные к релизам и комментариям, wiki GitHub |
| Архивные репозитории | Файлы Git LFS (скрипт предупредит, если они есть) |

## Поставить

Нужны `git` и системный Node 22.6+ (`/usr/bin/node`, не из nvm).

**1. Токен.** GitHub → Settings → Developer settings → Fine-grained tokens → Generate new token:

- Resource owner: `techfriends-eng`, Repository access: **All repositories**;
- Repository permissions, всё **Read-only**: **Contents**, **Issues**, **Pull requests** (Metadata добавится сам);
- срок до года. Когда он выйдет, копия упадёт с тревогой: выпусти новый и запиши его командой из раздела «Сменить токен».

**2. Установка.** Спросит токен (на экране его не видно), снимет первую копию и включит таймер:

```sh
sudo rm -rf /opt/toolkit-ghbackup && sudo git clone --depth 1 https://github.com/techfriends-eng/toolkit /opt/toolkit-ghbackup && sudo /opt/toolkit-ghbackup/ops/ghbackup/install.sh && sudo systemctl start github-backup && sudo /opt/toolkit-ghbackup/ops/ghbackup/install.sh --enable; sudo journalctl -u github-backup -n 60 --no-pager
```

В журнале должно быть `OK: N репозиториев`. Сверь N с числом репозиториев на GitHub: это единственный раз, когда
скрипту не с чем сравнить список. Дальше пропажу репозитория он заметит сам.

## Как это работает

- Запуск в 00:30 UTC. Если сервер был выключен, копия снимется после старта.
- Снимок: `/var/backups/github/2026-12-23T003000Z/`, последний полный — `/var/backups/github/latest`.
  На репозиторий два файла: `<имя>.bundle` (код) и `<имя>.meta.json.gz` (Issues и PR).
- Хранятся 14 дневных и 8 недельных снимков. Неизменившийся код лежит на диске один раз (жёсткая ссылка).
- Снимок сначала собирается рядом и только потом становится `latest`, поэтому обрыв хорошую копию не портит.
- Каждый новый файл кода сразу восстанавливается во временный каталог и сверяется, а после копии служба
  восстанавливает весь снимок (`verify`).
- Репозиторий пропал, опустел или стал меньше прошлой копии вдвое — это сбой: снимок остаётся с пометкой
  `-incomplete`, старые копии **не удаляются**.
- Код выхода: 0 — всё цело, 1 — копия неполная или битая, 2 — неверная настройка. О сбое пишет в Telegram
  `alert@.service`, о пропущенной ночи — ключ мониторинга `github_backup` (30 ч — warn, 54 ч — crit).
- Токен лежит в `/etc/github-backup/secrets/token`, читает его только пользователь `github-backup`. В журнал,
  аргументы команд и сами копии он не попадает.

Копия защищает от потери GitHub. Кто получит root на этом сервере и запись в GitHub, сможет стереть и то и другое:
от этого нужна вторая копия каталога в другом месте.

## Команды

Снять копию сейчас и посмотреть итог:

```sh
sudo systemctl start github-backup; sudo journalctl -u github-backup -n 60 --no-pager
```

Проверить последнюю копию пробным восстановлением:

```sh
sudo /usr/local/bin/github-backup verify
```

Репозиторий удалён, переименован или почищен намеренно — принять новое состояние:

```sh
sudo /usr/local/bin/github-backup backup --accept имя-репозитория
```

## Восстановить

Рабочая копия одного репозитория (пример — `handbook`):

```sh
sudo git clone /var/backups/github/latest/handbook.bundle /tmp/handbook-restored && sudo chown -R "$USER" /tmp/handbook-restored
```

Вернуть код на GitHub: создай там **пустой** репозиторий, затем отправь все ветки и теги. Команда меняет GitHub,
поэтому проверь имя:

```sh
sudo git clone --mirror /var/backups/github/latest/handbook.bundle /tmp/handbook.git && sudo chown -R "$USER" /tmp/handbook.git && git -C /tmp/handbook.git push git@github.com:techfriends-eng/handbook.git 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*'
```

Ветка удалённого PR (пример — PR 26): в клоне с `--mirror` она лежит как `refs/pull/26/head`.

Прочитать Issues (пример — заголовки и комментарии к Issue 1 из `handbook`):

```sh
sudo zcat /var/backups/github/latest/handbook.meta.json.gz | jq -r '.issues[] | "#\(.number) \(.state) \(.title)"'
sudo zcat /var/backups/github/latest/handbook.meta.json.gz | jq -r '.issueComments[] | select(.issue_url | endswith("/1")) | "\(.created_at) \(.user.login)\n\(.body)\n"'
```

Автоматически вернуть Issues и PR на GitHub нельзя: номера, авторы и даты будут другими. Копия нужна, чтобы их
прочитать и найти.

Проверка сумм без этого скрипта:

```sh
sudo sh -c 'cd /var/backups/github/latest && sha256sum -c SHA256SUMS'
```

## Сменить токен

```sh
sudo rm /etc/github-backup/secrets/token && sudo /opt/toolkit-ghbackup/ops/ghbackup/install.sh && sudo systemctl start github-backup; sudo journalctl -u github-backup -n 60 --no-pager
```

## Удалить

Снимки остаются на диске, их каталог — `/var/backups/github`.

```sh
sudo systemctl disable --now github-backup.timer; sudo rm -rf /etc/systemd/system/github-backup.service /etc/systemd/system/github-backup.timer /usr/local/bin/github-backup /usr/local/lib/github-backup /etc/github-backup /etc/github-backup.env /opt/monitoring/checks.d/github-backup.sh /opt/toolkit-ghbackup; sudo systemctl daemon-reload
```
