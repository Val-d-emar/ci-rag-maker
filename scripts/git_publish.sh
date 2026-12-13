#!/usr/bin/env bash
set -euo pipefail

validate_safe_rel_path() {
  local _val="$1"
  local _label="$2"
  local -n _out_ref="$3"

  _val="${_val//$'\r'/}"
  _val="${_val#./}"
  _val="${_val#/}"
  _val="${_val%/}"

  if [[ -z "$_val" ]]; then
    echo "::error::${_label} cannot be empty."
    return 1
  fi
  if [[ "$_val" == *".."* || ! "$_val" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    echo "::error::Invalid ${_label} '${_val}'. Allowed characters: [A-Za-z0-9._/-], no '..'."
    return 1
  fi
  _out_ref="$_val"
}

# Публикует сгенерированные файлы из <artifact_src_dir> в <target_repo>@<target_branch>:<rag_dir>/<source_branch>/
# Аргументы:
#   $1 artifact_src_dir (папка с repomix-output.* и meta.json)
#   $2 source_branch
#   $3 rag_dir (напр. "rag")
#   $4 target_branch (напр. "ai-rag-db")
#   $5 target_repo (пусто = GITHUB_REPOSITORY)
#   $6 target_token (PAT)
#   $7 github_token (GITHUB_TOKEN)
#   $8 dry_run (true|false)
publish_rag_artifacts() {
  local artifact_src_dir="$1"
  local raw_source_branch="$2"
  local raw_rag_dir="$3"
  local raw_target_branch="$4"
  local raw_target_repo="$5"
  local raw_target_token="$6"
  local raw_github_token="$7"
  local dry_run="${8:-false}"

  if [[ ! -d "$artifact_src_dir" ]]; then
    echo "::error::Artifact source directory '${artifact_src_dir}' does not exist."
    return 1
  fi

  local source_branch="" rag_dir="" target_branch=""
  validate_safe_rel_path "$raw_source_branch" "source_branch" source_branch || return 1
  validate_safe_rel_path "$raw_rag_dir" "rag_dir" rag_dir || return 1
  validate_safe_rel_path "$raw_target_branch" "target_branch" target_branch || return 1

  local current_repo="${GITHUB_REPOSITORY:-}"
  local target_repo="${raw_target_repo//[[:space:]]/}"
  if [[ -z "$target_repo" ]]; then
    target_repo="$current_repo"
  fi
  if [[ -z "$target_repo" || ! "$target_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "::error::Invalid target_repo '${target_repo}'. Expected 'owner/name'."
    return 1
  fi

  local clean_target_token="${raw_target_token//[[:space:]]/}"
  local clean_github_token="${raw_github_token//[[:space:]]/}"
  local auth_token=""

  if [[ -n "$current_repo" && "$target_repo" != "$current_repo" ]]; then
    if [[ -z "$clean_target_token" ]]; then
      echo "::error::Missing required input 'target_token': a PAT with 'Contents: Read and write' is required to push to external repository '${target_repo}'."
      return 1
    fi
    auth_token="$clean_target_token"
  else
    auth_token="${clean_target_token:-$clean_github_token}"
    if [[ -z "$auth_token" ]]; then
      echo "::error::Missing token: neither 'target_token' nor 'github_token' is set for pushing to '${target_repo}'."
      return 1
    fi
  fi

  local dest_rel_dir="${rag_dir}/${source_branch}"
  if [[ "${dry_run,,}" == "true" ]]; then
    echo "[git_publish] [DRY-RUN] Validated target='${target_repo}@${target_branch}', path='${dest_rel_dir}/'. Skipping git push."
    return 0
  fi

  local server_url="${GITHUB_SERVER_URL:-https://github.com}"
  server_url="${server_url%/}"
  local remote_url="${server_url}/${target_repo}.git"

  local work_repo="" askpass_script="" ls_err_file="" push_err_file=""
  trap 'rm -rf "${work_repo:-}" "${askpass_script:-}" "${ls_err_file:-}" "${push_err_file:-}"' RETURN

  work_repo="$(mktemp -d)"
  askpass_script="$(mktemp)"
  ls_err_file="$(mktemp)"
  push_err_file="$(mktemp)"

  chmod 700 "$askpass_script"
  cat <<'EOF' >"$askpass_script"
#!/usr/bin/env bash
case "${1:-}" in
  *Username*) printf 'x-access-token\n' ;;
  *Password*) printf '%s\n' "${GIT_PUBLISH_TOKEN:-}" ;;
  *) printf '\n' ;;
esac
EOF

  run_git_auth() {
    GIT_TERMINAL_PROMPT=0 \
      GCM_INTERACTIVE=never \
      GIT_ASKPASS="$askpass_script" \
      GIT_PUBLISH_TOKEN="$auth_token" \
      git -c credential.helper= "$@"
  }

  local ls_rc=0
  if run_git_auth ls-remote --exit-code --heads "$remote_url" "refs/heads/${target_branch}" >/dev/null 2>"$ls_err_file"; then
    ls_rc=0
  else
    ls_rc=$?
  fi

  if ((ls_rc == 0)); then
    echo "[git_publish] Cloning existing branch '${target_branch}' from '${target_repo}'..."
    if ! run_git_auth clone --depth 1 --single-branch --branch "$target_branch" "$remote_url" "$work_repo" 2>"$ls_err_file"; then
      echo "::error::Failed to clone '${target_repo}@${target_branch}': $(head -c 400 "$ls_err_file")"
      return 1
    fi
  elif ((ls_rc == 2)); then
    echo "[git_publish] Branch '${target_branch}' does not exist yet in '${target_repo}'. Initializing orphan branch..."
    git -C "$work_repo" init -q || return 1
    git -C "$work_repo" remote add origin "$remote_url" || return 1
    git -C "$work_repo" checkout --orphan "$target_branch" -q || return 1
  else
    local ls_err
    ls_err="$(head -c 400 "$ls_err_file" | tr '\r\n' ' ')"
    echo "::error::Cannot access '${target_repo}' (check target_token / github_token permissions and repository name): ${ls_err}"
    return 1
  fi

  git -C "$work_repo" config user.name "github-actions[bot]"
  git -C "$work_repo" config user.email "41898282+github-actions[bot]@users.noreply.github.com"

  local dest_abs_dir="${work_repo}/${dest_rel_dir}"
  mkdir -p "$dest_abs_dir"
  # Чистим старые repomix-выгрузки этой ветки при смене стиля (xml/md/txt)
  rm -f "${dest_abs_dir}/repomix-output."* "${dest_abs_dir}/meta.json"
  cp -f "${artifact_src_dir}/"* "$dest_abs_dir/" || return 1

  git -C "$work_repo" add -A "$dest_rel_dir" || return 1
  if git -C "$work_repo" diff --cached --quiet; then
    echo "[git_publish] No changes in '${dest_rel_dir}' on '${target_branch}'."
    return 0
  fi

  local short_sha="${GITHUB_SHA:-local}"
  short_sha="${short_sha:0:12}"
  git -C "$work_repo" commit -m "chore(rag): update ${source_branch} (${short_sha})" -q || return 1

  local attempt=1 max_attempts=3 push_err=""
  while ((attempt <= max_attempts)); do
    if run_git_auth -C "$work_repo" push origin "HEAD:refs/heads/${target_branch}" 2>"$push_err_file"; then
      echo "[git_publish] Published '${dest_rel_dir}/' to '${target_repo}@${target_branch}'."
      return 0
    fi

    push_err="$(head -c 500 "$push_err_file" | tr '\r\n' ' ')"
    if [[ "$push_err" == *"403"* || "$push_err" == *"Permission"* || "$push_err" == *"Authentication failed"* || "$push_err" == *"protected branch"* ]]; then
      echo "::error::Push to '${target_repo}@${target_branch}' denied (check PAT Contents:write permission or branch protection): ${push_err}"
      return 1
    fi

    echo "[git_publish] Push conflict on attempt ${attempt}/${max_attempts}; rebasing and retrying..."
    if ((attempt < max_attempts)); then
      run_git_auth -C "$work_repo" fetch origin "$target_branch" --depth=1 -q || true
      run_git_auth -C "$work_repo" rebase -X theirs "origin/${target_branch}" -q || true
      sleep 2
    fi
    attempt=$((attempt + 1))
  done

  echo "::error::Failed to push '${dest_rel_dir}/' to '${target_repo}@${target_branch}' after ${max_attempts} attempts: ${push_err}"
  return 1
}
