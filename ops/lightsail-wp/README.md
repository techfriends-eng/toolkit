# Серверы WordPress на Lightsail

Один скрипт для всех сетей. Сети отличаются только файлом настроек (`<сеть>.conf`, лежит в репозитории сети).
Основа: `lightsail-oregon-wp-deploy.sh` v2.0, выровнен по работающему серверу Pet (опись 2026-12-25).

Порядок для новой сети:

1. Mac владельца: `lightsail-wp.sh сеть.conf provision` (платно, 12 $ в месяц).
2. Сервер: `sudo lightsail-wp.sh сеть.conf bootstrap-host`, затем войти заново.
3. Сертификаты Cloudflare Origin CA в `<BASE_DIR>/certs/<домен>.pem` и `.key`, root, 600. Режим зоны: Full (strict).
4. `deploy-stack`, затем `MU_PLUGINS_DIR=… setup-sites`, `update-author`, `write-lock`.
5. DNS: A `@` и CNAME `www` через прокси. Проверка: `check`.
6. `install-backup` после настройки rclone.

Повторный запуск не меняет пароли и не создаёт второго сервера. Если файл на сервере отличается, скрипт показывает
разницу и останавливается; замена с копией прежнего файла: `APPLY=1`. На чужой сети он не запускается.

Сайт до открытия: его ключ в `CLOSED_SITES`, наружу ответ 401. Почта администратора: `ADMIN_EMAIL_<ключ>`.

Проверка: `bash ops/lightsail-wp/lightsail-wp.test.sh`.
