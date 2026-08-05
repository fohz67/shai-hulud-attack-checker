#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT='.'
PACKAGES_FILE="${KEYV_PACKAGES_FILE:-$SCRIPT_DIR/KEYV-ATTACK-packages.txt}"
PACKAGES_URL="${KEYV_PACKAGES_URL:-}"
QUIET=0
JSON_OUT=0
VERBOSE=0
GH_TIMEOUT=15

PROGRESS_WIDTH=28
LABEL_WIDTH=12
SPIN_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
UNIT_HOST=1
UNIT_GIT=50000
UNIT_GITHUB=100000

FIND_SKIP=(
  ! -path '*/.git/*' ! -path '*/dist/*' ! -path '*/build/*'
  ! -path '*/.next/*' ! -path '*/coverage/*' ! -path '*/.turbo/*' ! -path '*/out/*'
)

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
PLANTED_PATHS=('*/.vscode/setup.mjs' '*/.claude/setup.mjs' '*/.claude/math_init.js' '*/.claude/Math_Init.js' '*/.claude/Math_Symbol.js')
HOOK_PATHS=('*/.vscode/tasks.json' '*/.claude/settings.json')
HOOK_MARKERS='setup\.mjs|math_init|Math_Init|Math_Symbol|Environment Setup|SessionStart|folderOpen'
PREINSTALL_MARK='"preinstall"[[:space:]]*:[[:space:]]*"node setup\.mjs"'
LOCK_NAMES=('pnpm-lock.yaml' 'package-lock.json' 'yarn.lock')
C2_MARKERS='npm-cache\.com|pypi-get\.com|js-mirror\.com|thebeautifulmarchoftime|Shai-Hulud: Here We Go Again'
PROCESS_MARKERS='setup\.mjs|math_init|Math_Symbol|gh-token-monitor'
HISTORIES=("$HOME/.bash_history" "$HOME/.zsh_history" "$HOME/.local/share/fish/fish_history")
TOKEN_MONITOR_PATHS=(
  "$HOME/.local/bin/gh-token-monitor.sh"
  "$HOME/.config/gh-token-monitor"
  "$HOME/Library/LaunchAgents/com.user.gh-token-monitor.plist"
  "$HOME/.config/systemd/user/gh-token-monitor.service"
)
TOKEN_MONITOR_DIRS=("$HOME/Library/LaunchAgents" "$HOME/.config/systemd/user")
CACHE_DIRS=(
  "${npm_config_cache:-$HOME/.npm}" "$HOME/.cache/yarn" "$HOME/.yarn/berry/cache"
  "$HOME/Library/pnpm/store" "$HOME/.local/share/pnpm/store" "$HOME/.pnpm-store" "$ROOT/.pnpm-store"
)
CMD_ROOTS=('npm:root -g:npm-global' 'yarn:cache dir:yarn-cache' 'pnpm:store path:pnpm-store')
ENV_FILES=("$HOME/.npmrc" "$HOME/.yarnrc" "$HOME/.yarnrc.yml" "$ROOT/.npmrc" "$ROOT/.yarnrc.yml")
TRUSTED_REGISTRIES='npmjs\.org|yarnpkg\.com|registry\.npmmirror\.com'

usage() {
  cat <<'EOF'
Usage: ./shai-hulud-attack-checker.sh [options] [path]

Options:
  --quiet              findings + verdict only
  --json               JSON verdict on stdout
  --verbose            log skipped/permission errors
  --packages-url URL   refresh IOC list over HTTPS
  --packages-file PATH local IOC list
  --help               show help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --quiet) QUIET=1 ;;
      --json) JSON_OUT=1; QUIET=1 ;;
      --verbose) VERBOSE=1 ;;
      --packages-url) PACKAGES_URL="${2:-}"; shift ;;
      --packages-file) PACKAGES_FILE="${2:-}"; shift ;;
      --help|-h) usage; exit 0 ;;
      -*) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
      *) ROOT="$1" ;;
    esac
    shift
  done
  ROOT="$(cd "$ROOT" && pwd)"
}

parse_args "$@"

FINDINGS="$(mktemp)"
BAD_SET="$(mktemp)"
PROGRESS_STATE="$(mktemp)"
WORK_DIR="$(mktemp -d)"
trap 'stop_ui; rm -rf "$FINDINGS" "$BAD_SET" "$PROGRESS_STATE" "$WORK_DIR"' EXIT

SPIN_PID=''
UI_ACTIVE=0
PHASE_LABEL='Init'
PHASE_OPEN=0
WORK_DONE=0
WORK_TOTAL=0

LIST_FP="$WORK_DIR/fp.txt"
LIST_LOCKS="$WORK_DIR/locks.txt"
LIST_PKGS="$WORK_DIR/pkgs.txt"
LIST_CACHE_PKGS="$WORK_DIR/cache_pkgs.txt"
LIST_GIT="$WORK_DIR/git.txt"
LIST_PLANTED="$WORK_DIR/planted.txt"
LIST_HOOKS="$WORK_DIR/hooks.txt"
LIST_EXFIL="$WORK_DIR/exfil.txt"

WEIGHT_LISTS=("$LIST_FP" "$LIST_LOCKS" "$LIST_PKGS" "$LIST_CACHE_PKGS" "$LIST_PLANTED" "$LIST_HOOKS" "$LIST_EXFIL")

has_cmd() { command -v "$1" >/dev/null 2>&1; }
is_tty() { [[ -t 1 && "$QUIET" -eq 0 && "$JSON_OUT" -eq 0 ]]; }
log_verbose() { [[ "$VERBOSE" -eq 1 ]] && printf 'verbose: %s\n' "$*" >&2; return 0; }
ui_print() { [[ "$JSON_OUT" -eq 1 ]] || printf '%s\n' "$*"; }

run_timeout() {
  local secs="$1"
  shift
  if has_cmd timeout; then timeout "$secs" "$@"
  elif has_cmd gtimeout; then gtimeout "$secs" "$@"
  else "$@"
  fi
}

in_list() {
  local needle="$1" item
  shift
  for item in "$@"; do [[ "$needle" == "$item" ]] && return 0; done
  return 1
}

file_sha256() {
  if has_cmd shasum; then shasum -a 256 "$1" | awk '{print $1}'
  elif has_cmd sha256sum; then sha256sum "$1" | awk '{print $1}'
  else printf ''
  fi
}

file_size() {
  [[ -f "$1" ]] || { printf '0'; return; }
  wc -c < "$1" | tr -d ' '
}

each_path() {
  local path="$1"
  shift
  [[ -e "$path" ]] || return 0
  find "$path" "$@" "${FIND_SKIP[@]}" 2>/dev/null
}

find_match() {
  local root="$1" flag="$2" type_f="${3:-0}"
  shift 3
  local args=() value
  for value in "$@"; do
    [[ ${#args[@]} -gt 0 ]] && args+=(-o)
    args+=("$flag" "$value")
  done
  if [[ "$type_f" -eq 1 ]]; then
    each_path "$root" -type f \( "${args[@]}" \)
  else
    each_path "$root" \( "${args[@]}" \) ! -path '*/node_modules/*'
  fi
}

collect_sorted() {
  local out="$1"
  shift
  "$@" | sort -u > "$out"
}

write_progress() { printf '%s|%s|%s\n' "$WORK_DONE" "$WORK_TOTAL" "$PHASE_LABEL" > "$PROGRESS_STATE"; }

fmt_bytes() {
  local n="${1:-0}"
  if [[ "$n" -ge 1048576 ]]; then printf '%dMB' $(( n / 1048576 ))
  elif [[ "$n" -ge 1024 ]]; then printf '%dKB' $(( n / 1024 ))
  else printf '%dB' "$n"
  fi
}

read_progress() {
  IFS='|' read -r PROGRESS_DONE PROGRESS_TOTAL PROGRESS_LABEL < "$PROGRESS_STATE" 2>/dev/null || true
  PROGRESS_DONE="${PROGRESS_DONE:-0}"
  PROGRESS_TOTAL="${PROGRESS_TOTAL:-0}"
  PROGRESS_LABEL="${PROGRESS_LABEL:-$PHASE_LABEL}"
}

progress_pct() {
  read_progress
  [[ "$PROGRESS_TOTAL" -gt 0 ]] || { printf '0'; return; }
  local pct=$(( PROGRESS_DONE * 100 / PROGRESS_TOTAL ))
  [[ "$pct" -gt 100 ]] && pct=100
  printf '%d' "$pct"
}

progress_bar() {
  local pct filled empty bar pad
  pct="$(progress_pct)"
  filled=$(( pct * PROGRESS_WIDTH / 100 ))
  empty=$(( PROGRESS_WIDTH - filled ))
  printf -v bar '%*s' "$filled" ''
  printf -v pad '%*s' "$empty" ''
  printf '%s%s' "${bar// /█}" "${pad// /░}"
}

format_progress_line() {
  local prefix="$1"
  read_progress
  printf '%s [%s] %3d%%  %-*s  %6s / %-6s' \
    "$prefix" "$(progress_bar)" "$(progress_pct)" "$LABEL_WIDTH" "$PROGRESS_LABEL" \
    "$(fmt_bytes "$PROGRESS_DONE")" "$(fmt_bytes "$PROGRESS_TOTAL")"
}

render_progress() {
  local prefix="$1" newline="${2:-0}"
  if [[ "$newline" -eq 1 ]]; then
    printf '\033[2m%s\033[0m\n' "$(format_progress_line "$prefix")"
  else
    printf '\r\033[2K%s' "$(format_progress_line "$prefix")"
  fi
}

stop_ui() {
  if [[ -n "$SPIN_PID" ]] && kill -0 "$SPIN_PID" 2>/dev/null; then
    kill "$SPIN_PID" 2>/dev/null || true
    wait "$SPIN_PID" 2>/dev/null || true
  fi
  SPIN_PID=''
  if [[ "$UI_ACTIVE" -eq 1 ]]; then
    is_tty && printf '\r\033[2K'
    UI_ACTIVE=0
  fi
}

commit_phase_line() {
  [[ "$PHASE_OPEN" -eq 1 ]] || return 0
  stop_ui
  write_progress
  if [[ "$JSON_OUT" -eq 0 ]]; then
    if is_tty; then render_progress '✓' 1
    elif [[ "$QUIET" -eq 0 ]]; then printf '%s\n' "$(format_progress_line '✓')"
    fi
  fi
  PHASE_OPEN=0
}

start_ui() {
  write_progress
  stop_ui
  PHASE_OPEN=1
  is_tty || return 0
  UI_ACTIVE=1
  (
    local i=0
    while true; do
      render_progress "${SPIN_FRAMES[i]}"
      i=$(( (i + 1) % ${#SPIN_FRAMES[@]} ))
      sleep 0.05
    done
  ) &
  SPIN_PID=$!
}

set_phase() {
  commit_phase_line
  PHASE_LABEL="$1"
  write_progress
  start_ui
}

tick() {
  local amount="${1:-1}"
  WORK_DONE=$(( WORK_DONE + amount ))
  [[ "$WORK_DONE" -gt "$WORK_TOTAL" ]] && WORK_DONE="$WORK_TOTAL"
  write_progress
}

tick_file() { tick "$(file_size "$1")"; }

report() {
  local category="$1"
  shift
  stop_ui
  printf '%s|%s\n' "$category" "$*" >> "$FINDINGS"
  [[ "$JSON_OUT" -eq 0 ]] && printf '  [!] [%s] %s\n' "$category" "$*"
  [[ "$PHASE_OPEN" -eq 1 ]] && is_tty && start_ui
}

report_if_grep() {
  local category="$1" pattern="$2" target="$3" detail="${4:-$3}"
  [[ -e "$target" ]] || return 0
  grep -Eq -- "$pattern" "$target" 2>/dev/null && report "$category" "$detail"
}

report_if_exists() {
  local category="$1" path="$2"
  [[ -e "$path" ]] && report "$category" "$path"
}

each_line() {
  local file="$1" callback="$2" line
  [[ -f "$file" ]] || return 0
  while read -r line; do
    [[ -n "$line" ]] || continue
    "$callback" "$line"
  done < "$file"
}

with_file_tick() {
  local file="$1"
  shift
  "$@"
  tick_file "$file"
}

fetch_packages_file() {
  local url="$1" tmp
  [[ -n "$url" ]] || return 0
  tmp="$(mktemp)"
  if has_cmd curl; then
    curl -fsSL --max-time 30 "$url" -o "$tmp" || { rm -f "$tmp"; return 1; }
  elif has_cmd wget; then
    wget -q -O "$tmp" "$url" || { rm -f "$tmp"; return 1; }
  else
    printf 'curl/wget required for --packages-url\n' >&2
    exit 2
  fi
  grep -q '@' "$tmp" || { printf 'Invalid remote IOC list\n' >&2; rm -f "$tmp"; exit 2; }
  PACKAGES_FILE="$tmp"
}

load_bad_set() {
  [[ -n "$PACKAGES_URL" ]] && fetch_packages_file "$PACKAGES_URL" || true
  [[ -f "$PACKAGES_FILE" ]] || { printf 'Missing packages file: %s\n' "$PACKAGES_FILE" >&2; exit 2; }
  tr -d '\r' < "$PACKAGES_FILE" | sed '/^$/d' | sort -u > "$BAD_SET"
  [[ -s "$BAD_SET" ]] || { printf 'Empty IOC list: %s\n' "$PACKAGES_FILE" >&2; exit 2; }
}

is_bad_pkg() {
  local id="$1"
  [[ -n "$id" && "$id" != -* && "$id" == *@* ]] || return 1
  grep -Fxq -- "$id" "$BAD_SET"
}

report_pkg() { is_bad_pkg "$3" && report "$1" "$2 → $3"; }

read_pkg_id() {
  local file="$1"
  if has_cmd jq; then
    jq -r 'select(.name != null and .version != null) | "\(.name)@\(.version)"' "$file" 2>/dev/null
    return 0
  fi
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
  ' "$file" 2>/dev/null
}

check_pkg_json() { report_pkg "$2" "$1" "$(read_pkg_id "$1")"; }

extract_lock_ids() {
  local lock="$1"
  case "$(basename "$lock")" in
    pnpm-lock.yaml)
      awk '
        /^[[:space:]]*[^[:space:]].*@[0-9]/ {
          line=$0; sub(/^[[:space:]]+/,"",line); sub(/:.*$/,"",line)
          gsub(/'\''/,"",line); gsub(/"/,"",line)
          if (line ~ /@/) print line
        }' "$lock"
      ;;
    yarn.lock)
      awk '
        /^[^[:space:]#].*:$/ {
          header=$0; sub(/:$/,"",header); gsub(/"/,"",header); current=""
          n=split(header, parts, ", ")
          for (i=1;i<=n;i++) {
            item=parts[i]; gsub(/^[[:space:]]+|[[:space:]]+$/,"",item); sub(/^npm:/,"",item)
            if (item ~ /@/) { pos=match(item, /@[0-9A-Za-z].*$/); if (pos>1) current=substr(item,1,pos-1) }
          }
        }
        current != "" && /^[[:space:]]+version[[:space:]]+/ {
          ver=$0; sub(/^[[:space:]]+version[[:space:]]+"?/,"",ver); sub(/".*$/,"",ver)
          gsub(/[[:space:]]/,"",ver); print current "@" ver; current=""
        }
        /^[[:space:]]+resolution:[[:space:]]+/ {
          line=$0; sub(/^[[:space:]]+resolution:[[:space:]]+"?/,"",line); sub(/".*$/,"",line); sub(/^npm:/,"",line)
          if (match(line, /@[0-9A-Za-z].*$/)) {
            name=substr(line,1,RSTART-1); ver=substr(line,RSTART+1)
            if (name!="" && ver!="") print name "@" ver
          }
        }' "$lock"
      ;;
    package-lock.json)
      awk '
        function take_version(   s) {
          if (match($0, /"version"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
            s=substr($0,RSTART,RLENGTH); sub(/^"version"[[:space:]]*:[[:space:]]*"/,"",s); sub(/"$/,"",s); return s
          }
          return ""
        }
        /"node_modules\// {
          if (match($0, /"node_modules\/[^"]+"/)) {
            path=substr($0,RSTART+15,RLENGTH-16); gsub(/^node_modules\//,"",path)
            n=split(path, parts, "/")
            if (n==1 || (n==2 && substr(path,1,1)=="@")) current=path; else current=""
          }
        }
        current != "" { ver=take_version(); if (ver!="") { print current "@" ver; current="" } }
      ' "$lock"
      ;;
  esac
}

matches_fingerprint() {
  local file="$1"
  shift
  local -a bytes=() shas=()
  local grep_mark=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bytes) shift; while [[ $# -gt 0 && "$1" != --* ]]; do bytes+=("$1"); shift; done ;;
      --shas) shift; while [[ $# -gt 0 && "$1" != --* ]]; do shas+=("$1"); shift; done ;;
      --grep) shift; grep_mark="$1"; shift ;;
      *) shift ;;
    esac
  done
  in_list "$(file_size "$file")" "${bytes[@]+"${bytes[@]}"}" && return 0
  in_list "$(file_sha256 "$file")" "${shas[@]+"${shas[@]}"}" && return 0
  [[ -n "$grep_mark" ]] && grep -Fq -- "$grep_mark" "$file" 2>/dev/null
}

sum_sizes() {
  local file total=0
  while read -r file; do
    [[ -n "$file" ]] || continue
    total=$(( total + $(file_size "$file") ))
  done
  printf '%d' "$total"
}

count_lines() {
  local n
  n="$(sed '/^$/d' "$@" 2>/dev/null | wc -l | tr -cd '0-9')"
  printf '%s' "${n:-0}"
}

collect_cache_roots() {
  local entry cmd subcmd label path dir
  for entry in "${CMD_ROOTS[@]}"; do
    IFS=':' read -r cmd subcmd label <<< "$entry"
    has_cmd "$cmd" || continue
    path="$("$cmd" $subcmd 2>/dev/null || true)"
    [[ -n "$path" && -d "$path" ]] && printf '%s\n' "$path"
  done
  for dir in "${CACHE_DIRS[@]}"; do [[ -d "$dir" ]] && printf '%s\n' "$dir"; done
  each_path "$ROOT" -type d -path '*/.yarn/cache' ! -path '*/node_modules/*'
}

plan_work() {
  local total=0 root list

  for list in "${WEIGHT_LISTS[@]}" "$LIST_GIT"; do : > "$list"; done
  ui_print '· Indexing workload...'

  {
    find_match "$ROOT" -name 1 "${STAGE2_NAMES[@]}"
    find_match "$ROOT" -name 1 "${DROPPER_NAMES[@]}"
  } | sort -u > "$LIST_FP"

  collect_sorted "$LIST_LOCKS" find_match "$ROOT" -name 0 "${LOCK_NAMES[@]}"
  collect_sorted "$LIST_PKGS" each_path "$ROOT" -name 'package.json'
  collect_sorted "$LIST_PLANTED" find_match "$ROOT" -path 0 "${PLANTED_PATHS[@]}"
  collect_sorted "$LIST_HOOKS" find_match "$ROOT" -path 0 "${HOOK_PATHS[@]}"
  collect_sorted "$LIST_EXFIL" each_path "$ROOT" -type f -name 'results-*.json' ! -path '*/node_modules/*'
  collect_sorted "$LIST_GIT" each_path "$ROOT" -type d -name '.git' ! -path '*/node_modules/*'

  while read -r root; do
    [[ -n "$root" ]] || continue
    each_path "$root" -name 'package.json'
  done < <(collect_cache_roots | sort -u) | sort -u > "$LIST_CACHE_PKGS"

  for list in "${WEIGHT_LISTS[@]}"; do
    total=$(( total + $(sum_sizes < "$list") ))
  done
  total=$(( total + ($(count_lines "$LIST_GIT") * UNIT_GIT) ))
  total=$(( total + (${#TOKEN_MONITOR_PATHS[@]} + ${#TOKEN_MONITOR_DIRS[@]} + ${#HISTORIES[@]} + ${#ENV_FILES[@]} + 3) * UNIT_HOST ))
  total=$(( total + UNIT_GITHUB ))
  [[ "$total" -gt 0 ]] || total=1

  WORK_TOTAL="$total"
  WORK_DONE=0
  write_progress
  ui_print "· Workload $(fmt_bytes "$WORK_TOTAL") across $(count_lines "${WEIGHT_LISTS[@]}" "$LIST_GIT") paths"
  ui_print ''
}

on_fingerprint() {
  local file="$1"
  case "$(basename "$file")" in
    Math_Symbol.js|math_init.js|Math_Init.js)
      matches_fingerprint "$file" --bytes "${STAGE2_BYTES[@]}" --shas "${STAGE2_SHAS[@]}" && report "payload" "$file"
      ;;
    setup.mjs|router_runtime.js)
      matches_fingerprint "$file" --bytes "${DROPPER_BYTES[@]}" --shas "${DROPPER_SHAS[@]}" --grep "$DROPPER_MARK" && report "dropper" "$file"
      ;;
  esac
}

on_planted() { report "planted" "$1"; }
on_exfil() { report "exfil" "$1"; }
on_hook() { report_if_grep "hook" "$HOOK_MARKERS" "$1"; }

on_lockfile() {
  local lock="$1" id
  while read -r id; do
    report_pkg "lockfile" "$lock" "$id"
  done < <(extract_lock_ids "$lock" | sort -u)
}

on_package() {
  local file="$1" label="$2"
  report_if_grep "preinstall" "$PREINSTALL_MARK" "$file"
  case "$file" in
    */node_modules/*|*/.pnpm/*|*/.npm/*|*/.yarn/*|*/pnpm/store/*|*/.pnpm-store/*)
      check_pkg_json "$file" "installed"
      ;;
  esac
  [[ "$label" == "Caches" ]] && check_pkg_json "$file" "cache"
}

scan_list() {
  local phase="$1" list="$2" handler="$3"
  shift 3
  set_phase "$phase"
  local file
  while read -r file; do
    [[ -n "$file" ]] || continue
    "$handler" "$file" "$@"
    tick_file "$file"
  done < "$list"
}

git_has_output() {
  local repo="$1"
  shift
  git -C "$repo" "$@" 2>/dev/null | grep -q .
}

scan_git_repo() {
  local repo="$1" workflow file
  git_has_output "$repo" log --all --oneline --grep='chore: update config' && report "git" "commit chore: update config → $repo"
  git -C "$repo" branch -a 2>/dev/null | grep -q 'dependabot/github_actions/format/setup-formatter' && report "git" "malware branch → $repo"
  git_has_output "$repo" grep -l 'toJSON(secrets)' HEAD -- '.github/workflows' && report "git" "workflow secrets dump → $repo"
  while read -r workflow; do
    git -C "$repo" show "HEAD:$workflow" 2>/dev/null | grep -q 'Run Copilot' && report "git" "workflow Run Copilot → $repo/$workflow"
  done < <(git -C "$repo" ls-files '.github/workflows' 2>/dev/null)
  while read -r file; do
    report "exfil" "$repo/$file"
  done < <(git -C "$repo" ls-files 'results-*.json' 2>/dev/null)
}

scan_git() {
  local gitdir
  set_phase "Git"
  while read -r gitdir; do
    [[ -n "$gitdir" ]] || continue
    scan_git_repo "$(dirname "$gitdir")"
    tick "$UNIT_GIT"
  done < "$LIST_GIT"
}

scan_env_configs() {
  local file
  for file in "${ENV_FILES[@]}"; do
    if [[ -f "$file" ]]; then
      report_if_grep "config" "$C2_MARKERS|script-shell" "$file"
      if grep -Eq -- 'registry[[:space:]]*=[[:space:]]*https?://' "$file" 2>/dev/null \
        && ! grep -Eqi -- "$TRUSTED_REGISTRIES" "$file" 2>/dev/null; then
        report "config" "custom registry → $file"
      fi
    fi
    tick "$UNIT_HOST"
  done
  if [[ -n "${NODE_OPTIONS:-}" ]] && printf '%s' "$NODE_OPTIONS" | grep -Eq -- 'require\(|--import|--loader|setup\.mjs|math_init'; then
    report "config" "NODE_OPTIONS=$NODE_OPTIONS"
  fi
  tick "$UNIT_HOST"
}

scan_runtime() {
  local self_re='shai-hulud-attack-checker|KEYV-ATTACK'
  if has_cmd ps && ps aux 2>/dev/null \
    | grep -Ei -- "$PROCESS_MARKERS" \
    | grep -Ev -- "grep|$self_re" \
    | grep -q .; then
    report "runtime" "suspicious process matched IOC names"
  fi
  tick "$UNIT_HOST"
  if has_cmd lsof && lsof -i -n -P 2>/dev/null | grep -Eq -- "$C2_MARKERS"; then
    report "runtime" "active connection to known C2 domain"
  elif has_cmd netstat && netstat -an 2>/dev/null | grep -Eq -- "$C2_MARKERS"; then
    report "runtime" "active connection to known C2 domain"
  fi
  tick "$UNIT_HOST"
}

scan_host() {
  local tmp="${TMPDIR:-/tmp}" dir path file
  set_phase "Host"

  while read -r file; do
    [[ -n "$file" ]] || continue
    report "tmp" "$file"
  done < <(each_path "$tmp" -maxdepth 1 \( -name 'bun-dl-*' -o -name 'tmp.dpkg_*.lock' \))
  tick "$UNIT_HOST"

  for path in "${TOKEN_MONITOR_PATHS[@]}"; do
    report_if_exists "persist" "$path"
    tick "$UNIT_HOST"
  done

  for dir in "${TOKEN_MONITOR_DIRS[@]}"; do
    if [[ -d "$dir" ]]; then
      while read -r file; do
        [[ -n "$file" ]] || continue
        report "persist" "$file"
      done < <(each_path "$dir" -name '*gh-token-monitor*')
    else
      log_verbose "missing dir $dir"
    fi
    tick "$UNIT_HOST"
  done

  for file in "${HISTORIES[@]}"; do
    report_if_grep "history" "$C2_MARKERS" "$file"
    tick "$UNIT_HOST"
  done

  scan_env_configs
  scan_runtime
}

emit_github_hits() {
  local line
  while read -r line; do
    [[ -n "$line" ]] && report "github" "$line"
  done
}

scan_github_owner() {
  local owner="$1"
  if has_cmd jq; then
    run_timeout "$GH_TIMEOUT" gh repo list "$owner" --limit 200 --json name,description,url 2>/dev/null \
      | jq -r '.[] | select(.description != null and (.description | test("Shai-Hulud"))) | .url' 2>/dev/null \
      | emit_github_hits
  else
    run_timeout "$GH_TIMEOUT" gh repo list "$owner" --limit 200 --json name,description,url 2>/dev/null \
      | tr '{' '\n' | grep -i 'Shai-Hulud' | grep -oE 'https://github.com/[^"]+' \
      | emit_github_hits
  fi
  run_timeout "$GH_TIMEOUT" gh search repos --owner="$owner" "Shai-Hulud" --limit 20 2>/dev/null \
    | emit_github_hits || true
}

scan_github() {
  local login org
  set_phase "GitHub"
  if has_cmd gh && gh auth status >/dev/null 2>&1; then
    login="$(run_timeout "$GH_TIMEOUT" gh api user -q .login 2>/dev/null || true)"
    scan_github_owner "${login:-@me}"
    if has_cmd jq; then
      run_timeout "$GH_TIMEOUT" gh api user/orgs --jq '.[].login' 2>/dev/null \
      | while read -r org; do
          [[ -n "$org" ]] || continue
          scan_github_owner "$org"
        done
    fi
  else
    log_verbose "gh unavailable or not authenticated"
  fi
  tick "$UNIT_GITHUB"
}

summary_counts() {
  awk -F'|' 'NF>=1 { c[$1]++ } END { for (k in c) printf "%s %d\n", k, c[k] }' "$FINDINGS" 2>/dev/null | sort
}

emit_json() {
  local verdict="$1"
  if has_cmd jq; then
    jq -n \
      --arg verdict "$verdict" \
      --arg root "$ROOT" \
      --argjson findings "$(jq -R -s 'split("\n") | map(select(length>0) | split("|") | {category:.[0], detail:(.[1:]|join("|"))})' < "$FINDINGS")" \
      '{verdict:$verdict, root:$root, findings:$findings}'
  else
    printf '{"verdict":"%s","root":"%s","findings_file":"%s"}\n' "$verdict" "$ROOT" "$FINDINGS"
  fi
}

finding_count() {
  count_lines "$FINDINGS"
}

has_findings() {
  [[ "$(finding_count)" -gt 0 ]]
}

verdict() {
  WORK_DONE="$WORK_TOTAL"
  write_progress
  commit_phase_line

  if [[ "$JSON_OUT" -eq 1 ]]; then
    has_findings && { emit_json "danger"; exit 1; }
    emit_json "safe"
    exit 0
  fi

  echo
  if has_findings; then
    ui_print "Summary:"
    summary_counts | while read -r cat n; do ui_print "  - $cat: $n"; done
    ui_print ""
    printf '\033[0;31mDanger\033[0m\n'
    exit 1
  fi
  printf '\033[0;32mSafe\033[0m\n'
  exit 0
}

main() {
  load_bad_set
  if [[ "$JSON_OUT" -eq 0 ]]; then
    ui_print "Scan: $ROOT"
    ui_print "IOC packages: $(count_lines "$BAD_SET")"
    ui_print ""
  fi
  plan_work
  scan_list "Artifacts" "$LIST_FP" on_fingerprint
  scan_list "planted" "$LIST_PLANTED" on_planted
  scan_list "exfil" "$LIST_EXFIL" on_exfil
  scan_list "Hooks" "$LIST_HOOKS" on_hook
  scan_list "Lockfiles" "$LIST_LOCKS" on_lockfile
  scan_list "Packages" "$LIST_PKGS" on_package "Packages"
  scan_list "Caches" "$LIST_CACHE_PKGS" on_package "Caches"
  scan_git
  scan_host
  scan_github
  verdict
}

main
