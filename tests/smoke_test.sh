#!/usr/bin/env bash
set -euo pipefail

# --- изоляция от переменных раннера GitHub Actions в CI ---
unset GITHUB_HEAD_REF GITHUB_BASE_REF GITHUB_REF_NAME GITHUB_EVENT_NAME GITHUB_EVENT_PATH GITHUB_REPOSITORY GITHUB_SHA

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../scripts/repomix.sh
source "${ROOT_DIR}/scripts/repomix.sh"
# shellcheck source=../scripts/git_publish.sh
source "${ROOT_DIR}/scripts/git_publish.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$name"
  else
    fail "$name (expected: '${expected}', got: '${actual}')"
  fi
}

assert_contains() {
  local name="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$name"
  else
    fail "$name (expected substring '${needle}' not found)"
  fi
}

assert_rc() {
  local name="$1" expected_rc="$2"
  shift 2
  local actual_rc
  if "$@" >/dev/null 2>&1; then
    actual_rc=0
  else
    actual_rc=$?
  fi
  assert_eq "$name" "$expected_rc" "$actual_rc"
}

# --- Поднимаем mock repomix, имитирующий флаги сжатия и локаль с NBSP ---
MOCK_REPOMIX="${TMP_DIR}/mock_repomix.sh"
cat <<'EOF' >"$MOCK_REPOMIX"
#!/usr/bin/env bash
set -euo pipefail

out_file=""
has_comments_removed="false"
has_no_tests="false"
has_compress="false"
has_no_file_summary="false"
has_no_files="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out_file="$2"; shift 2 ;;
    --style) shift 2 ;;
    --ignore)
      [[ "$2" == *"**/tests/**"* ]] && has_no_tests="true"
      shift 2 ;;
    --remove-comments) has_comments_removed="true"; shift ;;
    --remove-empty-lines) shift ;;
    --compress) has_compress="true"; shift ;;
    --no-file-summary) has_no_file_summary="true"; shift ;;
    --no-files) has_no_files="true"; shift ;;
    *) shift ;;
  esac
done

tokens="12000"
if [[ "$has_no_files" == "true" ]]; then
  tokens="350"
elif [[ "$has_compress" == "true" && "$has_no_file_summary" == "true" ]]; then
  tokens="4100"
elif [[ "$has_compress" == "true" ]]; then
  tokens="4 636" # проверяем неразрывный пробел U+00A0
elif [[ "$has_no_tests" == "true" ]]; then
  tokens="8500"
elif [[ "$has_comments_removed" == "true" ]]; then
  tokens="10500"
fi

# Заменяем обычный пробел на U+00A0 для теста локали Node.js
nbsp=$'\xc2\xa0'
tokens_fmt="${tokens/ /$nbsp}"

mkdir -p "$(dirname "$out_file")"
printf '<repomix tokens="%s"/>\n' "${tokens// /}" > "$out_file"
printf '  Total Files: 10 files\n'
printf ' Total Tokens: %s tokens\n' "$tokens_fmt"
EOF
chmod +x "$MOCK_REPOMIX"
export REPOMIX_BIN="$MOCK_REPOMIX"

SRC_DIR="${TMP_DIR}/sample_src"
mkdir -p "$SRC_DIR"
printf 'print("hi")\n' >"${SRC_DIR}/app.py"

echo "=== 1. Тесты динамической лестницы сжатия repomix.sh ==="
out1="${TMP_DIR}/out1"
generate_repomix_bundle "$SRC_DIR" "$out1" 20000 "xml" "**/.git/**" "dev" "sha111" >/dev/null
assert_eq "Бюджет 20000 -> уровень full" "full" "$REPOMIX_LEVEL"
assert_eq "Бюджет 20000 -> 12000 токенов" "12000" "$REPOMIX_TOKENS"
assert_eq "Бюджет 20000 -> truncated=false" "false" "$REPOMIX_TRUNCATED"

out2="${TMP_DIR}/out2"
generate_repomix_bundle "$SRC_DIR" "$out2" 5000 "xml" "**/.git/**" "dev" "sha222" >/dev/null
assert_eq "Бюджет 5000 -> спуск до compress" "compress" "$REPOMIX_LEVEL"
assert_eq "Бюджет 5000 -> NBSP парсится как 4636" "4636" "$REPOMIX_TOKENS"
assert_eq "Бюджет 5000 -> truncated=false" "false" "$REPOMIX_TRUNCATED"
assert_eq "meta.json содержит branch=dev" "dev" "$(jq -r '.branch' "$REPOMIX_META_PATH")"

out3="${TMP_DIR}/out3"
generate_repomix_bundle "$SRC_DIR" "$out3" 1000 "xml" "**/.git/**" "dev" "sha333" >/dev/null 2>&1
assert_eq "Бюджет 1000 -> фоллбэк tree_only" "tree_only" "$REPOMIX_LEVEL"
assert_eq "Бюджет 1000 -> 350 токенов" "350" "$REPOMIX_TOKENS"
assert_eq "Бюджет 1000 -> truncated=true" "true" "$REPOMIX_TRUNCATED"

assert_rc "Ошибка на невалидный max_tokens=0" 1 generate_repomix_bundle "$SRC_DIR" "$out3" "0" "xml" "" "dev" "sha"
assert_rc "Ошибка на невалидный style=yaml" 1 generate_repomix_bundle "$SRC_DIR" "$out3" "1000" "yaml" "" "dev" "sha"

echo "=== 2. Тесты git_publish.sh (PAT-проверки и реальный локальный bare repo) ==="
export GITHUB_REPOSITORY="Val-d-emar/source-repo"
assert_rc "Отказ без target_token для внешнего репо" 1 publish_rag_artifacts "$out1" "dev" "rag" "ai-rag-db" "Val-d-emar/other" "" "gh-tok" "true"
assert_rc "Отказ на traversal ../etc в source_branch" 1 publish_rag_artifacts "$out1" "../etc" "rag" "ai-rag-db" "" "" "gh-tok" "true"

mkdir -p "${TMP_DIR}/Val-d-emar"
BARE_REPO="${TMP_DIR}/Val-d-emar/rag-db.git"
git init -q --bare "$BARE_REPO"

GITHUB_SERVER_URL="file://${TMP_DIR}" \
  GITHUB_SHA="111111111111" \
  publish_rag_artifacts "$out1" "feat/auth" "rag" "ai-rag-db" "Val-d-emar/rag-db" "pat-tok" "gh-tok" "false" >/dev/null

GITHUB_SERVER_URL="file://${TMP_DIR}" \
  GITHUB_SHA="222222222222" \
  publish_rag_artifacts "$out2" "dev" "rag" "ai-rag-db" "Val-d-emar/rag-db" "pat-tok" "gh-tok" "false" >/dev/null

tree_files="$(git -C "$BARE_REPO" ls-tree -r --name-only ai-rag-db)"
assert_contains "В ai-rag-db есть rag/feat/auth/repomix-output.xml" "rag/feat/auth/repomix-output.xml" "$tree_files"
assert_contains "В ai-rag-db есть rag/feat/auth/meta.json" "rag/feat/auth/meta.json" "$tree_files"
assert_contains "В ai-rag-db сохранился и rag/dev/repomix-output.xml" "rag/dev/repomix-output.xml" "$tree_files"

echo "=== 3. Тесты оркестратора main.sh ==="
loop_log="${TMP_DIR}/loop.log"
GITHUB_EVENT_NAME="push" \
  GITHUB_REPOSITORY="Val-d-emar/source-repo" \
  GITHUB_REF_NAME="ai-rag-db" \
  GH_TOKEN="gh-tok" \
  RAG_SOURCE_PATH="$SRC_DIR" \
  RAG_TARGET_BRANCH="ai-rag-db" \
  bash "${ROOT_DIR}/scripts/main.sh" >"$loop_log" 2>&1
assert_contains "Защита от петли: предупреждение о совпадении веток" "prevent infinite loop" "$(cat "$loop_log")"

fork_event="${TMP_DIR}/fork_pr.json"
printf '{"pull_request":{"head":{"ref":"feat/x","sha":"abc","repo":{"full_name":"stranger/fork"}}}}' >"$fork_event"
fork_log="${TMP_DIR}/fork.log"
GITHUB_EVENT_NAME="pull_request" \
  GITHUB_EVENT_PATH="$fork_event" \
  GITHUB_REPOSITORY="Val-d-emar/source-repo" \
  GH_TOKEN="gh-tok" \
  RAG_SOURCE_PATH="$SRC_DIR" \
  bash "${ROOT_DIR}/scripts/main.sh" >"$fork_log" 2>&1
assert_contains "Защита от форка: пропуск без падения" "Pull request from fork" "$(cat "$fork_log")"

assert_rc "Неподдерживаемый mode=graph возвращает ошибку" 1 env \
  GITHUB_REPOSITORY="Val-d-emar/source-repo" \
  RAG_MODE="graph" \
  RAG_SOURCE_PATH="$SRC_DIR" \
  bash "${ROOT_DIR}/scripts/main.sh"

pr_event="${TMP_DIR}/pr_event.json"
pr_out="${TMP_DIR}/pr_out.txt"
printf '{"pull_request":{"head":{"ref":"feat/pr-rag","sha":"deadbeef1234","repo":{"full_name":"Val-d-emar/source-repo"}}}}' >"$pr_event"

GITHUB_SERVER_URL="file://${TMP_DIR}" \
  GITHUB_EVENT_NAME="pull_request" \
  GITHUB_EVENT_PATH="$pr_event" \
  GITHUB_REPOSITORY="Val-d-emar/source-repo" \
  GITHUB_OUTPUT="$pr_out" \
  GH_TOKEN="gh-tok" \
  RAG_SOURCE_PATH="$SRC_DIR" \
  RAG_MAX_TOKENS="5000" \
  RAG_TARGET_REPO="Val-d-emar/rag-db" \
  RAG_TARGET_TOKEN="pat-tok" \
  RAG_DRY_RUN="false" \
  bash "${ROOT_DIR}/scripts/main.sh" >/dev/null

pr_out_text="$(cat "$pr_out")"
assert_contains "PR E2E: branch=feat/pr-rag" "branch=feat/pr-rag" "$pr_out_text"
assert_contains "PR E2E: output_dir=rag/feat/pr-rag" "output_dir=rag/feat/pr-rag" "$pr_out_text"
assert_contains "PR E2E: compression_level=compress" "compression_level=compress" "$pr_out_text"
assert_contains "PR E2E: tokens=4636" "tokens=4636" "$pr_out_text"

tree_files_2="$(git -C "$BARE_REPO" ls-tree -r --name-only ai-rag-db)"
assert_contains "PR E2E: в bare-репо появился rag/feat/pr-rag/repomix-output.xml" "rag/feat/pr-rag/repomix-output.xml" "$tree_files_2"

echo "=== ИТОГ: PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT} ==="
if ((FAIL_COUNT > 0)); then
  exit 1
fi
