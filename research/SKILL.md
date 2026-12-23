---
name: research
description: Исследование темы двумя независимыми агентами
argument-hint: <задача>
disable-model-invocation: true
metadata:
  version: "1.0.2"
# - Запуск агентов повторяет скилл code-review.
# - Сначала разведка: объединить два результата можно, только если у них один
#   формат, а подходящий формат зависит от того, какие данные доступны.
# - Исследование продолжает сессии разведки, чтобы не терять найденное.
#   Поэтому codex запускается без --ephemeral.
# - Codex запускается без сети в sandbox: встроенному веб-поиску она не нужна.
---

Проведи исследование двумя независимыми агентами параллельно, затем объедини
их результаты. Задача:

<task>
$ARGUMENTS
</task>

Промпты: `${CLAUDE_SKILL_DIR}/scout.md`, `${CLAUDE_SKILL_DIR}/research.md`.
JSON-схемы ответов: `${CLAUDE_SKILL_DIR}/scout.schema.json`,
`${CLAUDE_SKILL_DIR}/research.schema.json`.
Промежуточные файлы складывай в новую поддиректорию `$OUT` в
scratchpad-директории сессии.

## Шаг 1. Запиши задачу

Запиши содержимое тега `<task>` без изменений в `$OUT/task.md` инструментом
Write, не через shell: в тексте могут быть кавычки и спецсимволы.

## Шаг 2. Запусти разведку и дождись ее

Запусти команду ниже одним вызовом shell с таймаутом 30 минут и дождись
результата выполнения:

```sh
# codex -o fails with ENOTDIR if the path contains a symlink.
OUT=$(cd "$OUT" && pwd -P)
mkdir -p "$OUT/codex" "$OUT/claude"
cat "${CLAUDE_SKILL_DIR}/scout.md" "$OUT/task.md" > "$OUT/scout-prompt.md"
uuidgen | tr 'A-Z' 'a-z' > "$OUT/claude.session"
start=$(date +%s)

{
  cd "$OUT/codex" && codex exec -s workspace-write --skip-git-repo-check \
    -c approval_policy=never -c web_search=live \
    --output-schema "${CLAUDE_SKILL_DIR}/scout.schema.json" \
    -o "$OUT/codex-scout.json" - < "$OUT/scout-prompt.md" \
    > "$OUT/codex-scout.log" 2>&1
  echo "codex exit: $?, time: $(( $(date +%s) - start ))s"
} &
codex_pid=$!

{
  cd "$OUT/claude" && claude -p --output-format stream-json --verbose \
    --session-id "$(cat "$OUT/claude.session")" \
    --permission-mode acceptEdits --allowedTools WebSearch,WebFetch \
    --json-schema "$(cat "${CLAUDE_SKILL_DIR}/scout.schema.json")" \
    < "$OUT/scout-prompt.md" \
    > "$OUT/claude-scout.jsonl" 2> "$OUT/claude-scout.log"
  echo "claude exit: $?"
} &
claude_pid=$!

wait "$codex_pid" "$claude_pid"
sed -n 's/^session id: //p' "$OUT/codex-scout.log" | head -n 1 \
  > "$OUT/codex.session"
echo "claude effort: ${CLAUDE_CODE_EFFORT_LEVEL:-default}"
```

Ответ codex — файл `$OUT/codex-scout.json`. Ответ claude — поле
`structured_output` в последней строке `$OUT/claude-scout.jsonl`
(`"type": "result"`); если `is_error` равно `true` или поля
`structured_output` нет, считай это ошибкой агента.

Если один из агентов завершился с ошибкой или его ответ отсутствует или пуст,
покажи хвост лога и дальше запускай только второго агента, явно это отметив.
Если ошибки у обоих, напиши об этом и заверши исследование.

## Шаг 3. Определи формат результата

Сведи два предложения в один формат и запиши его в `$OUT/format.md`.
Требования к формату из текста задачи важнее предложений агентов.

Формат должен позволять объединить два независимо полученных результата:
- имя файла и тип;
- что входит в результат, а что нет;
- структура: колонки таблицы или разделы документа; для каждой колонки —
  смысл, форма записи и допустимые значения, если их набор конечен;
- для таблицы — ключ, по которому совпадают строки, и правила его
  нормализации, например «домен без `www`»;
- место для URL источника у каждой строки или утверждения.

Не включай данные, которые, судя по разведке, нельзя найти. Не пиши в
`format.md`, что нашел и предложил каждый из агентов: это нарушит их
независимость.

Покажи формат пользователю в нескольких строках и продолжай без
подтверждения.

## Шаг 4. Запусти исследование и дождись его

Запусти команду ниже одним вызовом shell с таймаутом 30 минут и дождись
результата выполнения:

```sh
OUT=$(cd "$OUT" && pwd -P)
cat "${CLAUDE_SKILL_DIR}/research.md" "$OUT/format.md" \
  > "$OUT/research-prompt.md"
start=$(date +%s)

{
  # "exec resume" has no -s option.
  cd "$OUT/codex" && codex exec resume --skip-git-repo-check \
    -c sandbox_mode=workspace-write -c approval_policy=never \
    -c web_search=live \
    --output-schema "${CLAUDE_SKILL_DIR}/research.schema.json" \
    -o "$OUT/codex-research.json" "$(cat "$OUT/codex.session")" - \
    < "$OUT/research-prompt.md" \
    > "$OUT/codex-research.log" 2>&1
  echo "codex exit: $?, time: $(( $(date +%s) - start ))s"
} &
codex_pid=$!

{
  cd "$OUT/claude" && claude -p --output-format stream-json --verbose \
    --resume "$(cat "$OUT/claude.session")" \
    --permission-mode acceptEdits --allowedTools WebSearch,WebFetch \
    --json-schema "$(cat "${CLAUDE_SKILL_DIR}/research.schema.json")" \
    < "$OUT/research-prompt.md" \
    > "$OUT/claude-research.jsonl" 2> "$OUT/claude-research.log"
  echo "claude exit: $?"
} &
claude_pid=$!

wait "$codex_pid" "$claude_pid"
ls -l "$OUT/codex" "$OUT/claude"
```

Результаты агентов — файлы в `$OUT/codex` и `$OUT/claude`, отчеты —
`$OUT/codex-research.json` и `structured_output` в последней строке
`$OUT/claude-research.jsonl`. Ошибки обрабатывай как в шаге 2; отсутствие
файла с результатом — тоже ошибка агента.

## Шаг 5. Объедини результаты

- Таблица: объедини строки по ключу скриптом, а не вручную. Добавь последнюю
  колонку `found_by` со значениями `claude`, `codex` или `both`. Проверь, что
  ни одна строка не потерялась. Отдельно просмотри строки с похожими, но не
  совпавшими ключами: их может быть нужно склеить. И наоборот, строки с
  одинаковым ключом могут описывать разные объекты: такие раздели.
- Документ: напиши единый текст по структуре из `format.md`, сохранив URL
  источников.

Найди противоречия: разные значения у одного ключа, несовместимые выводы. Не
более трех самых важных для задачи проверь самостоятельно по первоисточникам.
В остальных случаях выбери значение с более надежным источником. То, что не
удалось разрешить, не сглаживай, а укажи в ответе.

Запиши итог в рабочую директорию под именем из `format.md`. Если такой файл
уже есть, не перезаписывай его, а добавь к имени числовой суффикс.

## Шаг 6. Ответ

Покажи краткий отчет на русском языке. Он состоит из перечисленных ниже
элементов, каждый с новой строки; элементы, для которых нет содержания,
пропусти:

- Ответ на задачу жирным шрифтом, одно-два предложения.

- Эмодзи "📄", далее путь к файлу и что в нем. Для таблицы — количество строк:
  всего, найденных обоими, только claude, только codex. Пример:
  ```
  📄 result.csv — 42 строки: 18 нашли оба, 13 только claude, 11 только codex
  ```

- Эмодзи "🤝", далее в чем агенты согласны: до трех главных выводов.

- Эмодзи "↔️" для каждого существенного различия, не более пяти: что
  утверждает каждый агент и что попало в итог. Если различие проверено по
  первоисточнику, укажи результат и URL. Различия в выводах важнее различий в
  охвате.

- Эмодзи "❓", далее что не удалось найти или проверить.

## Шаг 7. Статистика агентов

В конце ответа после пустой строки добавь две строки, по одной на агента:
модель, effort, суммарное время разведки и исследования, количество токенов.
Для упавшего агента покажи то, что удалось узнать, остальное замени на `?`.
Пример:

```
🤖 claude-opus-5-5, high, 14м 12с, 2.1M
🤖 gpt-6.1-sol, high, 13м 5с, 1.2M
```

Откуда брать значения. Токены в обоих случаях уже накоплены за всю сессию,
поэтому бери их только из файлов `*-research.*` и не складывай с разведкой;
если агент до исследования не дошел — из файлов `*-scout.*`.
- claude: модель — поле `model` в строке `"subtype": "init"` файла
  `$OUT/claude-research.jsonl`. Не определяй ее по `modelUsage`: больше всего
  токенов может потратить вспомогательная модель, читающая веб-страницы.
  Токены — из последней строки того же файла (`"type": "result"`): сумма
  `inputTokens`, `outputTokens`, `cacheReadInputTokens`,
  `cacheCreationInputTokens` по всем моделям в `modelUsage`. Время — сумма
  `duration_ms` из `claude-scout.jsonl` и `claude-research.jsonl`. Effort —
  строка `claude effort:` из вывода шага 2.
- codex, `$OUT/codex-research.log`: модель и effort — строки `model:` и
  `reasoning effort:` в заголовке лога; токены — число после строки
  `tokens used` в конце лога. Время — сумма `time:` из вывода шагов 2 и 4.
