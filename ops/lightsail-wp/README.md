# Серверы WordPress на Lightsail

Один скрипт для всех сетей. Сети отличаются только файлом настроек (`<сеть>.conf`, лежит в репозитории сети).
Основа: `lightsail-oregon-wp-deploy.sh` v2.0, выровнен по работающему серверу Pet (опись 2026-12-25).

Порядок для новой сети:

0. Репозиторий сети приватный, в `techfriends-eng`, и его проверки идут на gittest01, а не на платных минутах GitHub:
   `runs-on`, имена тестовых контейнеров и порт стенда по handbook `standards/06-testing.md`, раздел CI. До остальных
   шагов: `scripts/audit.sh <репозиторий>` из handbook даёт PASS в пункте C31, первый прогон прошёл на раннере `yc-…`.
1. Mac владельца: `lightsail-wp.sh сеть.conf provision` (платно, 12 $ в месяц).
2. Сервер: `sudo lightsail-wp.sh сеть.conf bootstrap-host`, затем войти заново.
3. Сертификаты Cloudflare Origin CA в `<BASE_DIR>/certs/<домен>.pem` и `.key`, root, 600. Режим зоны: Full (strict).
4. `deploy-stack`, затем `MU_PLUGINS_DIR=… setup-sites`, `update-author`, `write-lock`.
5. DNS: A `@` и CNAME `www` через прокси. Проверка: `check`.
6. `install-backup` после настройки rclone.

Повторный запуск не меняет пароли и не создаёт второго сервера. Если файл на сервере отличается, скрипт показывает
разницу и останавливается; замена с копией прежнего файла: `APPLY=1`. На чужой сети он не запускается.

Сайт до открытия: его ключ в `CLOSED_SITES`, наружу ответ 401. Почта администратора: `ADMIN_EMAIL_<ключ>`.

Тревога о копии: `checks.d/wp-backup.sh`, проверка для `ops/monitoring/check.sh` на хосте мониторинга, правила как у Pet:
копии за сегодня нет, нет файла, файл пустой или вдвое меньше прежнего, `status.txt` не `OK`, сервер не отвечает.
Установка: `sudo install -m 640 -g monitoring ops/lightsail-wp/checks.d/wp-backup.sh /opt/monitoring/checks.d/` и строка
`WP_BACKUP_HOSTS` в `/etc/monitoring.env`. Нужен вход ssh на сервер, новых токенов на сервере нет.

Пока сайт закрыт, REST (`/wp-json/`) открыт: у него свой вход, но опубликованные записи через него видны. До открытия
держать всё в черновиках.

На работающем сервере без `APPLY=1` не меняются: порты и привязка IP, файлы настроек, mu-plugins с другим текстом,
строка копий в cron. Тему и выключенные плагины работающего сайта скрипт не меняет никогда. Новые настройки проверяются до замены, при сбое запуска возвращаются
прежние. Docker, который уже стоит, не обновляется.

Другие режимы: `all` (шаги 2 и 4 подряд, нужны сертификаты), `backup-now` (копия сейчас), `render <папка>` (собрать
файлы, ничего не меняя). Переменные окружения: `APPLY=1`, `MU_PLUGINS_DIR` (по умолчанию `mu-plugins` рядом со
скриптом), `BLOG_PUBLIC=1` (новый сайт сразу открыт для поиска). С `sudo` их пишут после него: `sudo APPLY=1 …`.

Файл настроек сети: `NETWORK`, `INSTANCE_NAME`, `STATIC_IP_NAME`, `KEY_PAIR_NAME`, `SSH_KEY_PATH`, `SSH_ALIAS`,
`AGENT_PUB_FROM` (откуда взять открытый ключ агентов), `BASE_DIR` (`/opt/<сеть>-network`), `RCLONE_DIR` (кончается тем же
именем папки), `BACKUP_FILES`, `BACKUP_FILES_OPTIONAL`, `SITES` (`ключ|домен|название|язык`), `CLOSED_SITES`,
`CATEGORIES_<ключ>`, `PAGES_<ключ>`, `BIO_<ключ>`, `ADMIN_USER`, `ADMIN_EMAIL` или `ADMIN_EMAIL_<ключ>`, `SECOND_ADMIN`
(`логин|почта|имя|адрес автора`), `AUTHOR_*`, `MU_PLUGINS`, `NGINX_VOLUMES`, `NGINX_HEAD`, `NGINX_SITE_<ключ>`.

`versions.lock` это запись о том, что стоит, а не закрепление: теги образов общие и плавающие. Пароль нового
администратора на время создания виден в списке процессов сервера, где входят только root и ubuntu.

Проверка: `bash ops/lightsail-wp/lightsail-wp.test.sh`.
