# Russian (ru) localization

**Maintainer:** [@rvetlyakov](https://github.com/rvetlyakov).

Russian is a required app language, like Simplified Chinese and Spanish. CI checks
bundled string catalogs for complete Russian translations, plural forms and compatible
format specifiers (`scripts/check_localization_completeness.py`). Text passed to
`localizedAppText(_:de:ja:zh:es:ru:)` needs a Russian catalog entry under the English
text, or an inline `ru:` argument with the same interpolated expressions when the
English literal contains interpolation (`scripts/check_localized_app_text.py`).

## Maintenance

- Tag @rvetlyakov on pull requests that add or change Russian strings when a native
  review is needed.
- AI-assisted translations should follow this guide and the existing translations.
  Provide the English source and UI context when asking for a review.
- Do not hold a release waiting for a Russian review. If the maintainer is unavailable,
  merge the proposed translations after the required checks pass; linguistic corrections
  can follow in a separate PR.

## Style

- Use standard, neutral Russian and polite lowercase "вы" / "ваш" when addressing
  the user. Prefer concise, natural instructions ("Выберите модель", "Нажмите",
  "Удерживайте"). Do not switch to informal "ты".
- Use sentence case for titles, buttons and menu items. Prefer infinitives for
  action buttons ("Сохранить", "Удалить", "Отменить") and concise nouns for sections.
- Use Russian quotation marks («…»), with „…“ for nested quotes, and the ellipsis
  character (…). Use ё where appropriate, as in "учётная запись" and "всё".
- Keep product, provider, model and plugin names, code identifiers, URLs, paths,
  file extensions and technical abbreviations (API, LLM, MCP, ONNX) unchanged.
  Preserve keyboard symbols (⌘ ⌥ ⌃ ⇧) and key combinations. For system settings
  and permissions, use the actual Russian macOS labels rather than literal
  translations of English labels.
- Translate the meaning, not English word order. Distinguish the recognition process
  ("распознавание речи") from the resulting text ("расшифровка"). Avoid unnecessary
  English calques and redundant possessive pronouns.
- Preserve the meaning and types of format arguments (`%@`, `%lld`, `%1$@`).
  Use positional specifiers when Russian word order requires rearranging arguments;
  preserve Swift interpolation expressions and Markdown/link syntax. Do not translate
  machine-readable identifiers or protocol values. Keep exported transcript and watch-folder
  Markdown headings (`Transcription:`) in English for locale-independent output.
- Use all four Russian plural categories (`one`, `few`, `many`, `other`) for
  pluralized catalog entries. For example: 1 слово, 2 слова, 5 слов, 11 слов,
  21 слово, 22 слова, 25 слов, 1,5 слова. Preserve the format arguments in each
  form according to the existing checker rules.
- Prefer complete sentences over concatenated fragments, which can prevent correct
  word order and inflection. Keep text concise but allow the layout to wrap rather
  than abbreviating important instructions. Check longer labels, dialogs and
  accessibility text in the Russian UI.

## Glossary

Use the following terms consistently; inflect them as required by the sentence.
Where a term has several meanings, choose the translation appropriate to the UI
context rather than applying a literal substitution.

| English | Russian |
| --- | --- |
| dictation / dictate | диктовка / диктовать |
| transcription, transcript / transcribe | расшифровка / расшифровать (or распознавание / распознать for the process) |
| raw transcript | исходная расшифровка |
| speech-to-text / text-to-speech | распознавание речи / синтез речи |
| engine / model / provider | движок / модель / поставщик |
| transcription engine / speech provider | движок распознавания / поставщик распознавания речи |
| plugin / add-on / integration | плагин / дополнение / интеграция |
| workflow / trigger | сценарий / триггер |
| prompt / prompt actions | промпт / действия с промптами |
| snippet / dictionary / term / correction | сниппет / словарь / термин / исправление |
| history / statistics / dashboard | история / статистика / обзор |
| Recorder / recording | Запись / запись |
| speaker (person) / speaker detection | говорящий / определение говорящих (not a loudspeaker) |
| indicator / Notch / Overlay | индикатор / вырез экрана / плавающее окно |
| shortcut / hotkey | сочетание клавиш |
| Push-to-Talk / Toggle / Hybrid | Удержание для диктовки / Переключение / Гибридный |
| press / hold a key | нажать / удерживать клавишу |
| Command / Option / Control / Shift | Command / Option / Control / Shift (preserve macOS key names and symbols) |
| Return / Enter / Escape / Space | Return / Enter / Esc / Пробел |
| clipboard / paste | буфер обмена / вставить |
| Settings / System Settings | Настройки / Системные настройки |
| Privacy & Security / Accessibility / Input Monitoring | Конфиденциальность и безопасность / Универсальный доступ / Мониторинг ввода |
| Screen Recording / Microphone | Запись экрана / Микрофон (match the system label in the relevant macOS version) |
| setup wizard | помощник настройки |
| Welcome to TypeWhisper | Добро пожаловать в TypeWhisper |
| Done / OK / Cancel | Готово / OK / Отменить |
| Delete / Remove / Add | Удалить / Удалить / Добавить |
| Enable / Disable; On / Off | Включить / Отключить; Вкл. / Выкл. |
| download / unload a model | скачать / выгрузить модель (unload does not mean delete) |
| default / custom | по умолчанию / пользовательский |
| fallback | резервный вариант |
| live / streaming / real-time | в реальном времени / потоковый / в реальном времени |
| local / cloud / on-device | локально / в облаке / на устройстве |
| API key / endpoint / token | ключ API / адрес API / токен |
| license / Supporter / Premium | лицензия / Поддержка проекта / Premium |
| Individual / Team / Enterprise / Lifetime | Индивидуальный / Командный / Корпоративный / Бессрочно |
| Whisper Mode | режим Whisper (режим шёпота when describing microphone gain) |
| Keychain | Связка ключей |
| Couldn't … / Failed to … | Не удалось … |
| This can't be undone. | Это действие нельзя отменить. |

## Validation

Before submitting localization changes, run from the repository root:

```sh
python3 scripts/check_localization_completeness.py
python3 scripts/check_localized_app_text.py
```

For changes affecting UI layout or localized runtime messages, also build and check
the relevant application or plugin in Russian. Pay particular attention to plural
forms, permission instructions, keyboard shortcuts, truncated strings and
accessibility labels.
