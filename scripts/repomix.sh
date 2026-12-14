#!/usr/bin/env bash
set -euo pipefail

# Глобальные поля результата (читаются в scripts/main.sh без subshell)
# shellcheck disable=SC2034
REPOMIX_ARTIFACT_NAME=""
# shellcheck disable=SC2034
REPOMIX_ARTIFACT_PATH=""
# shellcheck disable=SC2034
REPOMIX_META_PATH=""
# shellcheck disable=SC2034
REPOMIX_LEVEL=""
# shellcheck disable=SC2034
REPOMIX_TOKENS=0
# shellcheck disable=SC2034
REPOMIX_TRUNCATED="false"

readonly REPOMIX_TEST_IGNORES="**/tests/**,**/test/**,**/__tests__/**,**/*.test.*,**/*.spec.*"

# --- нормализация многострочного YAML/CSV с удалением комментариев # и пробелов ---
normalize_ignore_patterns() {
  local raw="$1"
  raw="${raw//$'\r'/}"

  local line item cleaned=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Отсекаем инлайн-комментарии #...
    line="${line%%#*}"
    # Разбиваем строку по запятым (если несколько шаблонов в одной строке)
    while IFS=',' read -ra items; do
      for item in "${items[@]}"; do
        # Обрезаем пробелы по краям
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        if [[ -n "$item" ]]; then
          cleaned+=("$item")
        fi
      done
    done <<<"$line"
  done <<<"$raw"

  if ((${#cleaned[@]} == 0)); then
    printf ''
    return 0
  fi

  local joined
  joined="$(
    IFS=','
    echo "${cleaned[*]}"
  )"
  printf '%s' "$joined"
}

run_repomix_cmd() {
  if [[ -n "${REPOMIX_BIN:-}" ]]; then
    "$REPOMIX_BIN" "$@"
  elif command -v repomix >/dev/null 2>&1; then
    repomix "$@"
  elif command -v npx >/dev/null 2>&1; then
    npx -y repomix@latest "$@"
  else
    echo "ERROR: Neither 'repomix' nor 'npx' was found in PATH." >&2
    return 1
  fi
}

strip_ansi() {
  sed -E 's/\x1B\[[0-9;]*[mK]//g'
}

extract_repomix_tokens() {
  local log_file="$1"
  local out_file="$2"
  local raw_line val tokens=""

  raw_line="$(strip_ansi <"$log_file" | grep -E 'Total Tokens:' | tail -n 1 || true)"
  if [[ -n "$raw_line" ]]; then
    val="${raw_line#*Total Tokens:}"
    val="${val%%[Tt]oken*}"
    tokens="$(printf '%s' "$val" | tr -cd '0-9')"
  fi

  # Фоллбэк: грубая оценка ~3.5 символа на токен, если формат stdout repomix изменился
  if [[ -z "$tokens" || ! "$tokens" =~ ^[0-9]+$ ]]; then
    local bytes
    bytes="$(wc -c <"$out_file" | tr -cd '0-9')"
    bytes="${bytes:-0}"
    tokens=$(((bytes * 10 + 34) / 35))
  fi
  printf '%s' "$tokens"
}

extract_repomix_files() {
  local log_file="$1"
  local raw_line val files=""

  raw_line="$(strip_ansi <"$log_file" | grep -E 'Total Files:' | tail -n 1 || true)"
  if [[ -n "$raw_line" ]]; then
    val="${raw_line#*Total Files:}"
    val="${val%%[Ff]ile*}"
    files="$(printf '%s' "$val" | tr -cd '0-9')"
  fi
  if [[ -z "$files" || ! "$files" =~ ^[0-9]+$ ]]; then
    files="0"
  fi
  printf '%s' "$files"
}

repomix_artifact_filename() {
  local style="$1"
  case "$style" in
  xml) printf 'repomix-output.xml' ;;
  markdown) printf 'repomix-output.md' ;;
  plain) printf 'repomix-output.txt' ;;
  *)
    echo "ERROR: Unsupported repomix_style '${style}'. Expected: xml | markdown | plain." >&2
    return 1
    ;;
  esac
}

# Генерирует бандл repomix и meta.json в <work_out_dir>.
# Аргументы:
#   $1 source_dir
#   $2 work_out_dir
#   $3 max_tokens
#   $4 style (xml|markdown|plain)
#   $5 base_ignore (CSV)
#   $6 branch_name
#   $7 commit_sha
generate_repomix_bundle() {
  local source_dir="$1"
  local work_out_dir="$2"
  local max_tokens="$3"
  local style="${4:-xml}"
  local base_ignore="${5:-}"
  local branch_name="${6:-unknown}"
  local commit_sha="${7:-unknown}"

  if [[ ! -d "$source_dir" ]]; then
    echo "ERROR: source_path '${source_dir}' does not exist." >&2
    return 1
  fi
  if [[ ! "$max_tokens" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: max_tokens must be a positive integer (got '${max_tokens}')." >&2
    return 1
  fi

  local artifact_name
  artifact_name="$(repomix_artifact_filename "$style")"
  mkdir -p "$work_out_dir"

  local out_file="${work_out_dir}/${artifact_name}"
  local meta_file="${work_out_dir}/meta.json"
  local log_file
  log_file="$(mktemp)"
  trap 'rm -f "${log_file:-}"' RETURN

  # --- нормализуем base_ignore (поддержка многострочного YAML и комментариев) ---
  local normalized_base_ignore
  normalized_base_ignore="$(normalize_ignore_patterns "$base_ignore")"

  local no_test_ignore
  if [[ -n "$normalized_base_ignore" ]]; then
    no_test_ignore="${normalized_base_ignore},${REPOMIX_TEST_IGNORES}"
  else
    no_test_ignore="${REPOMIX_TEST_IGNORES}"
  fi

  local levels=("full" "clean" "clean_no_tests" "compress" "compress_no_tests")
  local level tokens=0 files_count=0 matched="false"

  for level in "${levels[@]}"; do
    local args=(
      "$source_dir"
      --output "$out_file"
      --style "$style"
    )

    case "$level" in
    full)
      [[ -n "$normalized_base_ignore" ]] && args+=(--ignore "$normalized_base_ignore")
      ;;
    clean)
      [[ -n "$normalized_base_ignore" ]] && args+=(--ignore "$normalized_base_ignore")
      args+=(--remove-empty-lines --remove-comments)
      ;;
    clean_no_tests)
      args+=(--ignore "$no_test_ignore" --remove-empty-lines --remove-comments)
      ;;
    compress)
      [[ -n "$normalized_base_ignore" ]] && args+=(--ignore "$normalized_base_ignore")
      args+=(--compress --remove-comments --remove-empty-lines)
      ;;
    compress_no_tests)
      args+=(--ignore "$no_test_ignore" --compress --remove-comments --remove-empty-lines --no-file-summary)
      ;;
    esac

    echo "[repomix] Trying level='${level}' (budget=${max_tokens} tokens)..."
    if ! run_repomix_cmd "${args[@]}" >"$log_file" 2>&1; then
      echo "ERROR: repomix failed at level '${level}':" >&2
      cat "$log_file" >&2
      return 1
    fi

    tokens="$(extract_repomix_tokens "$log_file" "$out_file")"
    files_count="$(extract_repomix_files "$log_file")"
    echo "[repomix] level='${level}' -> files=${files_count}, tokens=${tokens}"

    if ((tokens <= max_tokens)); then
      matched="true"
      break
    fi
  done

  local truncated="false"
  if [[ "$matched" != "true" ]]; then
    level="tree_only"
    truncated="true"
    echo "::warning::Repomix output still exceeded max_tokens=${max_tokens} after max compression; falling back to tree_only (--no-files)."
    local fallback_args=(
      "$source_dir"
      --output "$out_file"
      --style "$style"
      --ignore "$no_test_ignore"
      --no-files
    )
    if ! run_repomix_cmd "${fallback_args[@]}" >"$log_file" 2>&1; then
      echo "ERROR: repomix fallback (tree_only) failed:" >&2
      cat "$log_file" >&2
      return 1
    fi
    tokens="$(extract_repomix_tokens "$log_file" "$out_file")"
    files_count="$(extract_repomix_files "$log_file")"
    echo "[repomix] level='tree_only' -> files=${files_count}, tokens=${tokens}"
  fi

  local size_bytes generated_at
  size_bytes="$(wc -c <"$out_file" | tr -cd '0-9')"
  size_bytes="${size_bytes:-0}"
  generated_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

  jq -n \
    --arg mode "repomix" \
    --arg branch "$branch_name" \
    --arg sha "$commit_sha" \
    --arg generated_at "$generated_at" \
    --arg style "$style" \
    --arg artifact "$artifact_name" \
    --arg level "$level" \
    --argjson tokens "$tokens" \
    --argjson max_tokens "$max_tokens" \
    --argjson size_bytes "$size_bytes" \
    --argjson files_count "$files_count" \
    --argjson truncated "$truncated" \
    '{
      schema_version: 1,
      mode: $mode,
      branch: $branch,
      commit_sha: $sha,
      generated_at: $generated_at,
      style: $style,
      artifact: $artifact,
      compression_level: $level,
      tokens: $tokens,
      max_tokens: $max_tokens,
      size_bytes: $size_bytes,
      files_count: $files_count,
      truncated: $truncated
    }' >"$meta_file"

  # shellcheck disable=SC2034
  REPOMIX_ARTIFACT_NAME="$artifact_name"
  # shellcheck disable=SC2034
  REPOMIX_ARTIFACT_PATH="$out_file"
  # shellcheck disable=SC2034
  REPOMIX_META_PATH="$meta_file"
  # shellcheck disable=SC2034
  REPOMIX_LEVEL="$level"
  # shellcheck disable=SC2034
  REPOMIX_TOKENS="$tokens"
  # shellcheck disable=SC2034
  REPOMIX_TRUNCATED="$truncated"
}
