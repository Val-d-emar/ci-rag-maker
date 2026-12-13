# CI RAG Maker

> **[🇬🇧 EN](#english)** | **[🇷🇺 RU](#русский)**

Composite GitHub Action (`bash` + `jq` + `git` + `repomix`) that packages a branch into a token-budgeted repository context (`./rag/<branch>/repomix-output.xml` + `meta.json`) with dynamic compression and publishes it to a dedicated orphan branch (`ai-rag-db`) or an external RAG repository.

---

## English

### Key Features

- **Dynamic Token-Budget Compression**: tries progressively tighter `repomix` levels and stops at the first one that fits `max_tokens`:
  1. `full` (raw source with `ignore_patterns`)
  2. `clean` (`--remove-empty-lines --remove-comments`)
  3. `clean_no_tests` (excludes test files)
  4. `compress` (Tree-sitter skeleton: classes & function signatures)
  5. `compress_no_tests` (skeleton without tests + `--no-file-summary`)
  6. `tree_only` (`--no-files` fallback with `truncated: true` in `meta.json` and a workflow warning)
- **Clean Branch Layout**: stores artifacts under `./<rag_dir>/<branch>/` (`repomix-output.xml` + `meta.json`).
- **Two Storage Modes**:
  - **Same repository**: creates/updates an isolated orphan branch (`ai-rag-db`) using `GITHUB_TOKEN`.
  - **External repository**: pushes to `target_repo` using `target_token` (PAT) via `GIT_ASKPASS` (never leaked in URLs or logs), with conflict-retry and fork-PR protection.
- **Loop Prevention**: skips automatically if `source_branch == target_branch` in the same repository.

### Quick Start (Same Repository → `ai-rag-db`)

```yaml
name: Build Branch RAG

on:
  push:
    branches-ignore:
      - ai-rag-db
  pull_request:
  workflow_dispatch:

concurrency:
  group: ci-rag-maker-${{ github.head_ref || github.ref_name }}
  cancel-in-progress: true

permissions:
  contents: write

jobs:
  rag:
    # Skip fork PRs where GITHUB_TOKEN is read-only
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest
    steps:
      - name: Checkout branch
        uses: actions/checkout@v7
        with:
          persist-credentials: false

      - name: Generate and publish RAG
        uses: Val-d-emar/ci-rag-maker@v1
        with:
          mode: "repomix"
          max_tokens: "80000"   # e.g. 80000 for 128K models, or 800000 for 1M context
          target_branch: "ai-rag-db"
```

### External RAG Repository Example

```yaml
      - name: Publish RAG to external org repository
        uses: Val-d-emar/ci-rag-maker@v1
        with:
          max_tokens: "80000"
          target_repo: "my-org/ai-rag-db"
          target_branch: "ai-rag-db"
          target_token: ${{ secrets.RAG_DB_PAT }}   # Fine-grained PAT with Contents: Read & Write
```

### Inputs

| Input | Default | Description |
| :--- | :--- | :--- |
| `mode` | `repomix` | Generation mode (`repomix`; `graph` reserved for next release) |
| `max_tokens` | `800000` | Target token budget |
| `source_branch` | `""` | Source branch override (auto-detected from PR `head_ref` or `ref_name`) |
| `source_path` | `.` | Directory inside the repo to package |
| `rag_dir` | `rag` | Root directory inside target branch (`./<rag_dir>/<branch>/`) |
| `target_branch` | `ai-rag-db` | Branch storing RAG artifacts |
| `target_repo` | `""` | Target `owner/name` (empty = current repository) |
| `target_token` | `""` | PAT with `Contents: Read and write` (required if `target_repo` is external) |
| `github_token` | `${{ github.token }}` | Token for current-repo publishing |
| `ignore_patterns` | *(compact defaults)* | Comma-separated globs excluded from `repomix` |
| `repomix_style` | `xml` | Output format: `xml`, `markdown`, or `plain` |
| `dry_run` | `false` | Build locally without `git push` |

### Outputs

| Output | Description |
| :--- | :--- |
| `branch` | Resolved source branch name |
| `output_dir` | Directory inside target branch (`rag/<branch>`) |
| `artifact_path` | Path to generated bundle (`rag/<branch>/repomix-output.xml`) |
| `compression_level` | Applied compression level (`full` .. `tree_only`) |
| `tokens` | Reported token count |
| `truncated` | `true` if `tree_only` fallback was triggered |

---

## Русский

> **[🇬🇧 EN](#english)** | **[🇷🇺 RU](#русский)**

Composite GitHub Action (`bash` + `jq` + `git` + `repomix`), который собирает контекст конкретной ветки (`./rag/<branch>/repomix-output.xml` + `meta.json`) с динамическим подбором сжатия под бюджет токенов и публикует его в изолированную `orphan`-ветку (`ai-rag-db`) или в отдельный репозиторий.

### Основные возможности

- **Динамическая лестница сжатия под `max_tokens`**: останавливается на первой ступени, где результат влез в бюджет:
  1. `full` — полный код (с учётом `ignore_patterns`)
  2. `clean` — `+ --remove-empty-lines --remove-comments`
  3. `clean_no_tests` — `+ исключение тестов`
  4. `compress` — Tree-sitter скелет (оставляет классы и сигнатуры функций)
  5. `compress_no_tests` — скелет без тестов и `--no-file-summary`
  6. `tree_only` — аварийный фоллбэк `--no-files` с предупреждением и `"truncated": true` в `meta.json`
- **Аккуратная структура каталогов**: файлы каждой ветки лежат отдельно в `./<rag_dir>/<branch>/` (`repomix-output.xml` + `meta.json`).
- **Два режима хранения**:
  - **В текущем репозитории**: автоматически создаёт/обновляет изолированную `orphan`-ветку `ai-rag-db` через `GITHUB_TOKEN`.
  - **В другом репозитории**: пушит в `target_repo` по PAT (`target_token`) через `GIT_ASKPASS` (токен не светится в URL и логах), с ретраями при конкурентном `push`.
- **Защита от петель и форков**: пропускает сборку, если `source_branch == target_branch`, и отсекает PR из форков.

### Быстрый старт (в ветку `ai-rag-db` текущего репозитория)

```yaml
name: Build Branch RAG

on:
  push:
    branches-ignore:
      - ai-rag-db
  pull_request:
  workflow_dispatch:

concurrency:
  group: ci-rag-maker-${{ github.head_ref || github.ref_name }}
  cancel-in-progress: true

permissions:
  contents: write

jobs:
  rag:
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest
    steps:
      - name: Checkout branch
        uses: actions/checkout@v7
        with:
          persist-credentials: false

      - name: Generate and publish RAG
        uses: Val-d-emar/ci-rag-maker@v1
        with:
          mode: "repomix"
          max_tokens: "80000"   # например, 80000 для моделей 128K или 800000 для окна 1M
          target_branch: "ai-rag-db"
```

### Выгрузка в отдельный репозиторий организации

```yaml
      - name: Publish RAG to external org repository
        uses: Val-d-emar/ci-rag-maker@v1
        with:
          max_tokens: "80000"
          target_repo: "my-org/ai-rag-db"
          target_branch: "ai-rag-db"
          target_token: ${{ secrets.RAG_DB_PAT }}   # Fine-grained PAT с правом Contents: Read and write
```

### Параметры (`inputs`) и выходы (`outputs`)

| Параметр | По умолчанию | Описание |
| :--- | :--- | :--- |
| `mode` | `repomix` | Режим сборки (`repomix`; `graph` запланирован следующим этапом) |
| `max_tokens` | `800000` | Целевой бюджет токенов |
| `source_branch` | `""` | Ветка-источник (если пусто — определяется из PR `head_ref` или `ref_name`) |
| `source_path` | `.` | Папка репозитория для упаковки |
| `rag_dir` | `rag` | Корневая папка внутри ветки с RAG (`./<rag_dir>/<branch>/`) |
| `target_branch` | `ai-rag-db` | Ветка для хранения RAG-артефактов |
| `target_repo` | `""` | Внешний репозиторий `owner/name` (пусто = текущий репозиторий) |
| `target_token` | `""` | PAT с правом `Contents: Read and write` (обязателен для внешнего `target_repo`) |
| `github_token` | `${{ github.token }}` | Токен для записи в текущий репозиторий |
| `ignore_patterns` | *(компактный список)* | Исключаемые glob-шаблоны через запятую |
| `repomix_style` | `xml` | Формат: `xml`, `markdown` или `plain` |
| `dry_run` | `false` | Локальная сборка без `git push` |

Выходы: `branch`, `output_dir`, `artifact_path`, `compression_level`, `tokens`, `truncated`.
