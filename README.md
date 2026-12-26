# toolkit

handbook: v0.1

Переиспользуемые модули `techfriends-eng`. Модули перенесены из проектов, где они уже работают
в проде (в первую очередь stack-radar), вместе с тестами. Правила, по которым они написаны, лежат в
[handbook](https://github.com/techfriends-eng/handbook), а ограничения внешних API — в `handbook/gotchas/`.

## Установка

```sh
npm install "github:techfriends-eng/toolkit#v0.31.0"
```

Версия — это git-тег. Проект пинует точный тег, а обновление делается отдельным коммитом с прогоном гейта.
При установке из git npm сам собирает `dist/` (скрипт `prepare`).

## Модули

| Импорт | Что внутри | Источник | Грабли |
|---|---|---|---|
| `@techfriends-eng/toolkit/telegram` | `createTelegram` (call, sendMessage с темой и нарезкой, ожидание по 429; после сбоя `sentMessageIds(err)` → `sentIds` продолжает длинное сообщение без дублей), `splitTelegram`, `splitTelegramHtml` (не рвёт теги), `escapeHtml`, `verdictOf` / `verdictForCard` (разбор ответа «да/нет») | stack-radar `src/lib/telegram/*` | [telegram](https://github.com/techfriends-eng/handbook/blob/main/gotchas/telegram.md) |
| `@techfriends-eng/toolkit/telegram` (v0.3) | `callbackData`/`parseCallback` (≤64 байт), `inlineKeyboard`, `closeCard` (пометка в конце, entities сохранены), `createPoller` (single-flight, курсор через отброшенные, сохранение до успешного), `fromChat` (чат + тема + автор) | stack-radar `site/pick-card.ts`, `site/pick.ts` | [telegram](https://github.com/techfriends-eng/handbook/blob/main/gotchas/telegram.md) |
| `@techfriends-eng/toolkit/wp` | `createWp({ baseUrl, postType })`: `findEntry`, `createEntry`, `updateEntry`, `trashEntry`, `getEntryStatus`, `publishEntry` (с датой), `rawContent`, `countEntries`, `entryDates`, `matchCategories`, `ensureTags`, `restMetaKeys`, `uploadMedia`, `lookupPublished`; CLI `toolkit-wp` для bash | stack-radar `src/lib/wp/client.ts` | [wordpress](https://github.com/techfriends-eng/handbook/blob/main/gotchas/wordpress.md) |
| `@techfriends-eng/toolkit/visuals` | `renderScheme`/`finalizePreview` через `dockerRunner` или `localRunner`, `forceLR`, `generatePreview`, `parseVisuals`; CLI `toolkit-visuals` для bash | bds-satellites `src/lib/visuals` | — |
| `@techfriends-eng/toolkit/filter` | `createTopicMatcher(patterns)`: `match`, `profileHits` (заголовок или ≥2 в теле), `explain` | stack-radar `src/lib/ingest/keywords.ts` | [filters-topics](https://github.com/techfriends-eng/handbook/blob/main/gotchas/filters-topics.md) |
| `@techfriends-eng/toolkit/ingest` | `parseFeed` (RSS/Atom; `&lt;br&gt;` в анонсе считается разметкой и убирается, даже если статья о HTML), `parseTelegramChannel` (t.me/s), `fetchText` с таймаутом и лимитом байтов, внутренние адреса не открывает (v0.28), `sanitizePgText`, свежесть по дате из URL, `canonicalArticleUrl` (дедуп utm) | stack-radar `src/lib/ingest/*` | [filters-topics](https://github.com/techfriends-eng/handbook/blob/main/gotchas/filters-topics.md) |
| `@techfriends-eng/toolkit/llm` | `buildCacheKey` с версией промпта (`LLM_PROMPT_VERSION`); `createChat` (v0.3) — OpenAI-совместимый вызов с повторами на 429/5xx и подключаемым кэшем; `completeDetailed` и `body` (v0.6) — расход, обрезка, поля провайдера; части сообщения `ChatContentPart` (v0.15) — видео и картинки; `throwOn` и `ChatHttpError` (v0.16) — отказ 401/402/403 исключением с текстом провайдера; `onEmpty` (v0.28) — расход пустого ответа; `createLedger` (v0.13) — журнал расхода в `llm.calls`, bash — `ops/lib/llm_ledger.sh` | stack-radar | [llm](https://github.com/techfriends-eng/handbook/blob/main/gotchas/llm.md) |
| `@techfriends-eng/toolkit/db` | `migrate` (файл = транзакция, учёт в `_migrations`, одновременные запуски по очереди, всегда `READ COMMITTED`: операторы одного файла не видят единый снимок), `pendingMigrations`. `pg` — peer-зависимость | stack-radar `scripts/migrate.mjs` | — |
| `@techfriends-eng/toolkit/config` | `readSecret(NAME)`: переменная или файл из `NAME_FILE` | stack-radar `site/pick-card.ts` | — |
| `@techfriends-eng/toolkit/async` | `singleFlight`: не больше одного вызова за раз (поллеры) | stack-radar `src/lib/single-flight.ts` | [telegram](https://github.com/techfriends-eng/handbook/blob/main/gotchas/telegram.md#one-poller) |
| `ops/monitoring/` | общий `check.sh` + подключаемые проверки проектов (`checks.d/`), `runjob.sh`, `alert.sh`, юниты таймеров, `install.sh`; хост ставит с тега: `git clone` в `/opt/toolkit`, `sudo ops/monitoring/install.sh` | stack-radar `ops/monitoring/` | [monitoring](https://github.com/techfriends-eng/handbook/blob/main/gotchas/monitoring.md) |
| `ops/lib/tg.sh` | Telegram для bash: `tg_send_text/photo/document`, `tg_get_updates`, `tg_delete_messages`; ошибки — код 1 и описание в stderr; тесты `ops/lib/tg.test.sh` | wiki_visualizer `scripts/lib/telegram.sh` | [telegram](https://github.com/techfriends-eng/handbook/blob/main/gotchas/telegram.md) |
| `ops/lightsail-wp/` | сервер WordPress на AWS Lightsail для любой сети: создание, Docker, WordPress, ночная копия; отличия сети в одном файле настроек; тесты `lightsail-wp.test.sh` | сервер Pet, season-network | — |
| `ops/diskclean/` | еженедельная очистка диска хоста от восстановимого: журнал, apt, npm, старые версии snap, по настройке `DISKCLEAN_CLONES` — клоны после ревью, все коммиты которых есть на GitHub; без `--apply` только показ; рабочие каталоги, запуски агентов и бэкапы не трогает; установка `sudo ops/diskclean/install.sh`, таймер — `--enable`; тесты `disk-clean.test.sh` | wsa100 | — |
| `ops/ghbackup/` | ночная копия всех репозиториев организации GitHub: ветки, теги, головы PR, Issues, PR, комментарии и ревью; 14 дневных и 8 недельных снимков, пробное восстановление каждую ночь; установка `sudo ops/ghbackup/install.sh`, таймер — `--enable`; тесты `github-backup.test.ts` | handbook `standards/10-backup.md` | — |
| `ops/pin_lag.sh` | отставание пина toolkit в `package.json` потребителя от последнего тега; выход 1, если тегов новее пина больше допуска (по умолчанию 2); вызов из selfcheck и CI потребителя: `bash node_modules/@techfriends-eng/toolkit/ops/pin_lag.sh`; тесты `ops/pin_lag.test.sh` | правило bds-content ADR 0001, п. 7 | — |

Пример:

```ts
import { createTelegram } from "@techfriends-eng/toolkit/telegram";
import { readSecret } from "@techfriends-eng/toolkit/config";

const tg = createTelegram({ token: readSecret("TELEGRAM_BOT_TOKEN") });
await tg.sendMessage({ chatId: process.env.BDS_SERVICE_CHAT_ID!, threadId: 620, text: "готово" });
```

## Разработка

```sh
npm install
npm run test:unit && npm run typecheck && npm run lint && npm run build
```

Правила для изменений — [AGENTS.md](AGENTS.md).
