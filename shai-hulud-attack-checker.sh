#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${1:-.}" && pwd)"
PACKAGES_FILE="${KEYV_PACKAGES_FILE:-$SCRIPT_DIR/KEYV-ATTACK-packages.txt}"
FINDINGS="$(mktemp)"
BAD_SET="$(mktemp)"
trap 'rm -f "$FINDINGS" "$BAD_SET"' EXIT

STAGE2_NAMES=('Math_Symbol.js' 'math_init.js' 'Math_Init.js')
STAGE2_BYTES=('727680')
STAGE2_SHAS=('9fc2570b7cef51c1b8df116d144d11ff4096357be7d2c4c6367cfc2509cf1bcc')

DROPPER_NAMES=('setup.mjs' 'router_runtime.js')
DROPPER_BYTES=('29918' '11017')
DROPPER_SHAS=(
  '54dc7ea54a1317cca0e890a2770630cf7fa6c97813e0cb9d2caa93012b350668'
  'fd3ca4007b225fdf8de7af4345a19179d5efa8c4bb9205f88cda806e5684b1eb'
)
DROPPER_MARK='oven-sh/bun'

PLANTED_PATHS=(
  '*/.vscode/setup.mjs'
  '*/.claude/setup.mjs'
  '*/.claude/math_init.js'
  '*/.claude/Math_Init.js'
  '*/.claude/Math_Symbol.js'
)

HOOK_PATHS=('*/.vscode/tasks.json' '*/.claude/settings.json')
HOOK_MARKERS='setup\.mjs|math_init|Math_Init|Math_Symbol|Environment Setup|SessionStart|folderOpen'
PREINSTALL_MARK='"preinstall"[[:space:]]*:[[:space:]]*"node setup\.mjs"'
LOCK_NAMES=('pnpm-lock.yaml' 'package-lock.json' 'yarn.lock')
C2_MARKERS='npm-cache\.com|pypi-get\.com|js-mirror\.com|thebeautifulmarchoftime|Shai-Hulud: Here We Go Again'
HISTORIES=("$HOME/.bash_history" "$HOME/.zsh_history" "$HOME/.local/share/fish/fish_history")
TOKEN_MONITOR_PATHS=(
  "$HOME/.local/bin/gh-token-monitor.sh"
  "$HOME/.config/gh-token-monitor"
  "$HOME/Library/LaunchAgents/com.user.gh-token-monitor.plist"
  "$HOME/.config/systemd/user/gh-token-monitor.service"
)
TOKEN_MONITOR_DIRS=("$HOME/Library/LaunchAgents" "$HOME/.config/systemd/user")
CACHE_DIRS=(
  "${npm_config_cache:-$HOME/.npm}"
  "$HOME/.cache/yarn"
  "$HOME/.yarn/berry/cache"
  "$HOME/Library/pnpm/store"
  "$HOME/.local/share/pnpm/store"
  "$HOME/.pnpm-store"
  "$ROOT/.pnpm-store"
)

report() {
  printf '  [!] %s\n' "$*" | tee -a "$FINDINGS"
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

in_list() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    [[ "$needle" == "$item" ]] && return 0
  done
  return 1
}

file_sha256() {
  if has_cmd shasum; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif has_cmd sha256sum; then
    sha256sum "$1" | awk '{print $1}'
  else
    printf ''
  fi
}

file_size() {
  wc -c < "$1" | tr -d ' '
}

each_path() {
  local path="$1"
  shift
  [[ -e "$path" ]] || return 0
  find "$path" "$@" 2>/dev/null
}

find_names() {
  local root="$1"
  shift
  local args=()
  local name
  for name in "$@"; do
    [[ ${#args[@]} -gt 0 ]] && args+=(-o)
    args+=(-name "$name")
  done
  each_path "$root" -type f \( "${args[@]}" \) ! -path '*/.git/*'
}

find_paths() {
  local root="$1"
  shift
  local args=()
  local path
  for path in "$@"; do
    [[ ${#args[@]} -gt 0 ]] && args+=(-o)
    args+=(-path "$path")
  done
  each_path "$root" \( "${args[@]}" \) ! -path '*/node_modules/*' ! -path '*/.git/*'
}

find_lockfiles() {
  local args=()
  local name
  for name in "${LOCK_NAMES[@]}"; do
    [[ ${#args[@]} -gt 0 ]] && args+=(-o)
    args+=(-name "$name")
  done
  each_path "$ROOT" \( "${args[@]}" \) ! -path '*/node_modules/*' ! -path '*/.git/*'
}

for_each_line() {
  local callback="$1"
  shift
  local line
  while read -r line; do
    [[ -n "$line" ]] || continue
    "$callback" "$line" "$@"
  done
}

load_bad_set() {
  [[ -f "$PACKAGES_FILE" ]] || { printf 'Missing packages file: %s\n' "$PACKAGES_FILE" >&2; exit 2; }
  tr -d '\r' < "$PACKAGES_FILE" | sed '/^$/d' | sort -u > "$BAD_SET"
}

is_bad_pkg() {
  grep -Fxq "$1" "$BAD_SET"
}

report_pkg() {
  local label="$1"
  local file="$2"
  local id="$3"
  [[ -n "$id" ]] || return 0
  is_bad_pkg "$id" && report "$label $file → $id"
}

read_pkg_id() {
  awk '
    function take(key,   s) {
      if (match($0, "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]+\"")) {
        s = substr($0, RSTART, RLENGTH)
        sub("^[[:space:]]*\"" key "\"[[:space:]]*:[[:space:]]*\"", "", s)
        sub(/"$/, "", s)
        return s
      }
      return ""
    }
    name == "" { v = take("name"); if (v != "") name = v }
    version == "" { v = take("version"); if (v != "") version = v }
    END { if (name != "" && version != "") print name "@" version }
  ' "$1" 2>/dev/null
}

check_pkg_json() {
  report_pkg "$2" "$1" "$(read_pkg_id "$1")"
}

extract_lock_ids() {
  local lock="$1"
  case "$(basename "$lock")" in
    pnpm-lock.yaml)
      awk '
        /^[[:space:]]*[^[:space:]].*@[0-9]/ {
          line = $0
          sub(/^[[:space:]]+/, "", line)
          sub(/:.*$/, "", line)
          gsub(/'\''/, "", line)
          gsub(/"/, "", line)
          if (line ~ /@/) print line
        }
      ' "$lock"
      ;;
    yarn.lock)
      awk '
        /^[^[:space:]#].*:$/ {
          header = $0
          sub(/:$/, "", header)
          gsub(/"/, "", header)
          current = ""
          n = split(header, parts, ", ")
          for (i = 1; i <= n; i++) {
            item = parts[i]
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", item)
            if (item ~ /@/) {
              pos = match(item, /@[0-9A-Za-z].*$/)
              if (pos > 1) current = substr(item, 1, pos - 1)
            }
          }
        }
        current != "" && /^[[:space:]]+version[[:space:]]+/ {
          ver = $0
          sub(/^[[:space:]]+version[[:space:]]+"?/, "", ver)
          sub(/".*$/, "", ver)
          gsub(/[[:space:]]/, "", ver)
          print current "@" ver
          current = ""
        }
      ' "$lock"
      ;;
    package-lock.json)
      awk '
        function take_version(   s) {
          if (match($0, /"version"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
            s = substr($0, RSTART, RLENGTH)
            sub(/^"version"[[:space:]]*:[[:space:]]*"/, "", s)
            sub(/"$/, "", s)
            return s
          }
          return ""
        }
        /"node_modules\// {
          if (match($0, /"node_modules\/[^"]+"/)) {
            path = substr($0, RSTART + 15, RLENGTH - 16)
            gsub(/^node_modules\//, "", path)
            if (path !~ /\// || path ~ /^@[^/]+\/[^/]+$/) current = path
            else current = ""
          }
        }
        current != "" {
          ver = take_version()
          if (ver != "") { print current "@" ver; current = "" }
        }
      ' "$lock"
      ;;
  esac
}

scan_by_fingerprint() {
  local label="$1"
  shift
  local -a names=()
  local -a bytes=()
  local -a shas=()
  local grep_mark=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --names) shift; while [[ $# -gt 0 && "$1" != --* ]]; do names+=("$1"); shift; done ;;
      --bytes) shift; while [[ $# -gt 0 && "$1" != --* ]]; do bytes+=("$1"); shift; done ;;
      --shas) shift; while [[ $# -gt 0 && "$1" != --* ]]; do shas+=("$1"); shift; done ;;
      --grep) shift; grep_mark="$1"; shift ;;
      *) shift ;;
    esac
  done
  local file
  while read -r file; do
    if in_list "$(file_size "$file")" "${bytes[@]+"${bytes[@]}"}" \
      || in_list "$(file_sha256 "$file")" "${shas[@]+"${shas[@]}"}" \
      || { [[ -n "$grep_mark" ]] && grep -q "$grep_mark" "$file" 2>/dev/null; }; then
      report "$label $file"
    fi
  done < <(find_names "$ROOT" "${names[@]}")
}

scan_absolute_hits() {
  local label="$1"
  shift
  local path
  for path in "$@"; do
    [[ -e "$path" ]] && report "$label $path"
  done
}

scan_grep_hits() {
  local label="$1"
  local pattern="$2"
  shift 2
  local file
  for file in "$@"; do
    [[ -f "$file" ]] || continue
    grep -qE "$pattern" "$file" 2>/dev/null && report "$label $file"
  done
}

scan_pkg_tree() {
  local base="$1"
  local label="$2"
  [[ -d "$base" ]] || return 0
  local file
  while read -r file; do
    check_pkg_json "$file" "$label"
  done < <(each_path "$base" -name 'package.json')
}

scan_cmd_root() {
  local cmd="$1"
  local subcmd="$2"
  local label="$3"
  has_cmd "$cmd" || return 0
  local path
  path="$("$cmd" $subcmd 2>/dev/null || true)"
  [[ -n "$path" ]] && scan_pkg_tree "$path" "$label"
}

on_planted() { report "fichier $1"; }
on_exfil() { report "exfil $1"; }
on_hook() { grep -qE "$HOOK_MARKERS" "$1" 2>/dev/null && report "hook $1"; }
on_tmp() { report "tmp $1"; }
on_token_glob() { report "token-monitor $1"; }

scan_artifacts() {
  scan_by_fingerprint payload --names "${STAGE2_NAMES[@]}" --bytes "${STAGE2_BYTES[@]}" --shas "${STAGE2_SHAS[@]}"
  scan_by_fingerprint dropper --names "${DROPPER_NAMES[@]}" --bytes "${DROPPER_BYTES[@]}" --shas "${DROPPER_SHAS[@]}" --grep "$DROPPER_MARK"
  for_each_line on_planted < <(find_paths "$ROOT" "${PLANTED_PATHS[@]}")
  for_each_line on_exfil < <(each_path "$ROOT" -type f -name 'results-*.json' ! -path '*/node_modules/*' ! -path '*/.git/*')
  for_each_line on_hook < <(find_paths "$ROOT" "${HOOK_PATHS[@]}")
}

scan_lockfiles() {
  local lock id
  while read -r lock; do
    while read -r id; do
      report_pkg "lockfile" "$lock" "$id"
    done < <(extract_lock_ids "$lock" | sort -u)
  done < <(find_lockfiles)
}

scan_packages() {
  local file
  while read -r file; do
    grep -qE "$PREINSTALL_MARK" "$file" 2>/dev/null && report "preinstall $file"
    case "$file" in
      */node_modules/*|*/.pnpm/*) check_pkg_json "$file" "installed" ;;
    esac
  done < <(each_path "$ROOT" -name 'package.json' ! -path '*/.git/*')
}

git_has_output() {
  local repo="$1"
  shift
  git -C "$repo" "$@" 2>/dev/null | grep -q .
}

scan_git_repo() {
  local repo="$1"
  git_has_output "$repo" log --all --oneline --grep='chore: update config' \
    && report "commit chore: update config → $repo"
  git -C "$repo" branch -a 2>/dev/null | grep -q 'dependabot/github_actions/format/setup-formatter' \
    && report "branche malware → $repo"
  git_has_output "$repo" grep -l 'toJSON(secrets)' HEAD -- '.github/workflows' \
    && report "workflow secrets dump → $repo"

  local workflow file
  while read -r workflow; do
    git -C "$repo" show "HEAD:$workflow" 2>/dev/null | grep -q 'Run Copilot' \
      && report "workflow Run Copilot → $repo/$workflow"
  done < <(git -C "$repo" ls-files '.github/workflows' 2>/dev/null)

  while read -r file; do
    report "exfil $repo/$file"
  done < <(git -C "$repo" ls-files 'results-*.json' 2>/dev/null)
}

scan_git() {
  local gitdir
  while read -r gitdir; do
    scan_git_repo "$(dirname "$gitdir")"
  done < <(each_path "$ROOT" -type d -name '.git' ! -path '*/node_modules/*')
}

scan_caches() {
  local dir
  scan_cmd_root npm "root -g" "npm-global"
  scan_cmd_root yarn "cache dir" "yarn-cache"
  scan_cmd_root pnpm "store path" "pnpm-store"
  for dir in "${CACHE_DIRS[@]}"; do
    scan_pkg_tree "$dir" "cache"
  done
  while read -r dir; do
    scan_pkg_tree "$dir" "yarn-project-cache"
  done < <(each_path "$ROOT" -type d -path '*/.yarn/cache' ! -path '*/node_modules/*')
}

scan_host() {
  local tmp="${TMPDIR:-/tmp}" dir
  for_each_line on_tmp < <(each_path "$tmp" -maxdepth 1 \( -name 'bun-dl-*' -o -name 'tmp.dpkg_*.lock' \))
  scan_absolute_hits "token-monitor" "${TOKEN_MONITOR_PATHS[@]}"
  for dir in "${TOKEN_MONITOR_DIRS[@]}"; do
    [[ -d "$dir" ]] || continue
    for_each_line on_token_glob < <(each_path "$dir" -name '*gh-token-monitor*')
  done
  scan_grep_hits "history-c2" "$C2_MARKERS" "${HISTORIES[@]}"
}

emit_github_urls() {
  local line
  while read -r line; do
    [[ -n "$line" ]] && report "github-exfil-repo $line"
  done
}

scan_github() {
  has_cmd gh || return 0
  gh auth status >/dev/null 2>&1 || return 0

  if has_cmd jq; then
    gh repo list --limit 1000 --json name,description,url 2>/dev/null \
      | jq -r '.[] | select(.description != null and (.description | test("Shai-Hulud"))) | .url' 2>/dev/null \
      | emit_github_urls
  else
    gh repo list --limit 1000 --json name,description,url 2>/dev/null \
      | tr '{' '\n' \
      | grep -i 'Shai-Hulud' \
      | grep -oE 'https://github.com/[^"]+' \
      | emit_github_urls
  fi

  gh search repos --owner="@me" "Shai-Hulud" --limit 50 2>/dev/null | emit_github_urls || true
}

verdict() {
  echo
  if [[ -s "$FINDINGS" ]]; then
    printf '\033[0;31mDanger\033[0m\n'
    exit 1
  fi
  printf '\033[0;32mSafe\033[0m\n'
  exit 0
}

main() {
  load_bad_set
  echo "Scan: $ROOT"
  echo "IOC packages: $(wc -l < "$BAD_SET" | tr -d ' ')"
  echo
  scan_artifacts
  scan_lockfiles
  scan_packages
  scan_caches
  scan_git
  scan_host
  scan_github
  verdict
}

main
