#!/usr/bin/env bash
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./repomix.sh
source "${SCRIPT_DIR}/repomix.sh"
# shellcheck source=./git_publish.sh
source "${SCRIPT_DIR}/git_publish.sh"

set_output() {
  local key="$1" val="$2"
  if [[ -z "${GITHUB_OUTPUT:-}" ]]; then
    return 0
  fi
  val="${val//$'\r'/}"
  printf '%s=%s\n' "$key" "$val" >>"$GITHUB_OUTPUT"
}

resolve_source_branch() {
  local explicit="${1:-}"
  local source_dir="$2"
  local event_name="${GITHUB_EVENT_NAME:-}"
  local event_path="${GITHUB_EVENT_PATH:-}"

  if [[ -n "${explicit//[[:space:]]/}" ]]; then
    printf '%s' "$explicit"
    return 0
  fi

  if [[ "$event_name" == "pull_request" || "$event_name" == "pull_request_target" ]]; then
    if [[ -n "${GITHUB_HEAD_REF:-}" ]]; then
      printf '%s' "$GITHUB_HEAD_REF"
      return 0
    fi
    if [[ -n "$event_path" && -f "$event_path" ]]; then
      local pr_ref
      pr_ref="$(jq -r '.pull_request.head.ref // empty' "$event_path" 2>/dev/null || true)"
      if [[ -n "$pr_ref" ]]; then
        printf '%s' "$pr_ref"
        return 0
      fi
    fi
  fi

  if [[ -n "${GITHUB_REF_NAME:-}" ]]; then
    printf '%s' "$GITHUB_REF_NAME"
    return 0
  fi

  if git -C "$source_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    local git_branch
    git_branch="$(git -C "$source_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [[ -n "$git_branch" && "$git_branch" != "HEAD" ]]; then
      printf '%s' "$git_branch"
      return 0
    fi
  fi

  printf 'main'
}

resolve_commit_sha() {
  local source_dir="$1"
  local event_name="${GITHUB_EVENT_NAME:-}"
  local event_path="${GITHUB_EVENT_PATH:-}"

  if [[ ("$event_name" == "pull_request" || "$event_name" == "pull_request_target") && -n "$event_path" && -f "$event_path" ]]; then
    local pr_sha
    pr_sha="$(jq -r '.pull_request.head.sha // empty' "$event_path" 2>/dev/null || true)"
    if [[ -n "$pr_sha" ]]; then
      printf '%s' "$pr_sha"
      return 0
    fi
  fi

  if [[ -n "${GITHUB_SHA:-}" ]]; then
    printf '%s' "$GITHUB_SHA"
    return 0
  fi

  if git -C "$source_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$source_dir" rev-parse HEAD 2>/dev/null || printf 'unknown'
    return 0
  fi

  printf 'unknown'
}

main() {
  local mode="${RAG_MODE:-repomix}"
  mode="${mode//[[:space:]]/}"
  mode="${mode,,}"

  local max_tokens="${RAG_MAX_TOKENS:-800000}"
  max_tokens="${max_tokens//[[:space:]]/}"

  local source_path="${RAG_SOURCE_PATH:-.}"
  local raw_rag_dir="${RAG_DIR:-rag}"
  local raw_target_branch="${RAG_TARGET_BRANCH:-ai-rag-db}"
  local target_repo="${RAG_TARGET_REPO:-}"
  target_repo="${target_repo//[[:space:]]/}"

  local target_token="${RAG_TARGET_TOKEN:-}"
  target_token="${target_token//[[:space:]]/}"

  local gh_token="${GH_TOKEN:-}"
  gh_token="${gh_token//[[:space:]]/}"

  local ignore_patterns="${RAG_IGNORE_PATTERNS:-}"
  local style="${RAG_REPOMIX_STYLE:-xml}"
  style="${style//[[:space:]]/}"
  style="${style,,}"

  local dry_run="${RAG_DRY_RUN:-false}"
  dry_run="${dry_run//[[:space:]]/}"

  if [[ "$mode" != "repomix" ]]; then
    echo "::error::Unsupported mode '${mode}'. Currently only 'repomix' is implemented ('graph' will be added in the next milestone)."
    exit 1
  fi

  local raw_source_branch
  raw_source_branch="$(resolve_source_branch "${RAG_SOURCE_BRANCH:-}" "$source_path")"

  local source_branch="" rag_dir="" target_branch=""
  validate_safe_rel_path "$raw_source_branch" "source_branch" source_branch || exit 1
  validate_safe_rel_path "$raw_rag_dir" "rag_dir" rag_dir || exit 1
  validate_safe_rel_path "$raw_target_branch" "target_branch" target_branch || exit 1

  # Защита от бесконечного цикла: не собираем RAG по самой ветке ai-rag-db в том же репо
  local current_repo="${GITHUB_REPOSITORY:-}"
  if [[ "$source_branch" == "$target_branch" && (-z "$target_repo" || "$target_repo" == "$current_repo") ]]; then
    echo "::warning::source_branch equals target_branch ('${target_branch}') in '${current_repo:-local}'; skipping to prevent infinite loop."
    exit 0
  fi

  # Защита от PR из форка (у форка нет секретов и прав write в базовый репозиторий)
  local event_name="${GITHUB_EVENT_NAME:-}"
  local event_path="${GITHUB_EVENT_PATH:-}"
  if [[ "${dry_run,,}" != "true" && ("$event_name" == "pull_request" || "$event_name" == "pull_request_target") && -n "$event_path" && -f "$event_path" && -n "$current_repo" ]]; then
    local head_repo
    head_repo="$(jq -r '.pull_request.head.repo.full_name // empty' "$event_path" 2>/dev/null || true)"
    if [[ -n "$head_repo" && "$head_repo" != "$current_repo" && -z "$target_token" ]]; then
      echo "::warning::Pull request from fork '${head_repo}'; skipping RAG publish (no write access or external PAT)."
      exit 0
    fi
  fi

  local commit_sha
  commit_sha="$(resolve_commit_sha "$source_path")"

  local work_out
  work_out="$(mktemp -d)"
  trap 'rm -rf "${work_out:-}"' RETURN

  echo "[ci-rag-maker] mode=${mode}, branch=${source_branch}, sha=${commit_sha:0:12}, budget=${max_tokens}, dry_run=${dry_run}"

  generate_repomix_bundle "$source_path" "$work_out" "$max_tokens" "$style" "$ignore_patterns" "$source_branch" "$commit_sha"
  publish_rag_artifacts "$work_out" "$source_branch" "$rag_dir" "$target_branch" "$target_repo" "$target_token" "$gh_token" "$dry_run"

  local out_dir="${rag_dir}/${source_branch}"
  set_output "branch" "$source_branch"
  set_output "output_dir" "$out_dir"
  set_output "artifact_path" "${out_dir}/${REPOMIX_ARTIFACT_NAME}"
  set_output "compression_level" "$REPOMIX_LEVEL"
  set_output "tokens" "$REPOMIX_TOKENS"
  set_output "truncated" "$REPOMIX_TRUNCATED"
}

main "$@"
