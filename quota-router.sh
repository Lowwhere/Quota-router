#!/usr/bin/env bash
# quota-router.sh — Cloudflare WARP free-tier quota router + access check + TUI.
# Satu file untuk Linux dan Termux/Android (mode 1.1.1.1 app atau warp-cli).
# Pemakaian: ./quota-router.sh [opsi]

set -u

# ----------------------------------------------------------------------------
# Default konfigurasi
# ----------------------------------------------------------------------------
ATTEMPTS=0
PROXY='http://127.0.0.1:40000'
ENDPOINT='https://opencode.ai/inference/openai/v1/chat/completions'
TRACE_URL='https://www.cloudflare.com/cdn-cgi/trace'
STATE_DIR=''
NO_TUI=0
NO_WARP=0
ACCESS_CHECK_ONLY=0
STATUS_ONLY=0
PROBE_TIMEOUT=20
EGRESS_TIMEOUT=8
TRANSIENT_RETRIES=2
APP_WAIT=60
WARP_MODE_REQUEST=''
WARP_APP_PKG='com.cloudflare.cloudflare'

FREE_MODELS=(
  'deepseek-v4.1-flash-free'
  'longcat-2.5-free'
  'big-pickle'
  'beam-free'
  'hy4-flash-free'
  'nemotron-3.5-super-vl-free'
  'iceman-free'
  'flint-40b-free'
  'nemotron-3.5-lightning-free'
  'mimo-v2.6-flash-free'
)

IS_TERMUX=0
if [ -n "${TERMUX_VERSION:-}" ]; then
  IS_TERMUX=1
else
  case "${PREFIX:-}" in
    *com.termux*) IS_TERMUX=1 ;;
  esac
fi

WARP_MODE='cli'
WARP_STATE_TTL=2
TERMUX_WAKE_LOCKED=0

# Runtime state
WARP_CLI=''
CURL_BIN=''
PAYLOAD_PATH=''
HEADER_PATH=''
BODY_PATH=''
STATE_PATH=''
WARP_STATUS_OK=0
WARP_STATUS_STATE='unknown'
WARP_STATE_CACHE=''
WARP_STATE_CACHE_AT=0

WARP_APP_INSTALLED=0
PM_BIN=''
AM_BIN=''
CMD_BIN=''
MONKEY_BIN=''
APP_EGRESS_IP=''
APP_EGRESS_WARP=''

PROXY_HOST='127.0.0.1'
PROXY_PORT='40000'

PROBE_STATE='unreachable'
PROBE_STATUS=0
PROBE_RETRY_AFTER=''
ALL_MODEL=''
ALL_PROBE_STATE=''
ALL_PROBE_STATUS=0
ALL_PROBE_RETRY_AFTER=''
ALL_STATES=''
MODEL_ORDER=()

ACCESS_FAILED=0
ACCESS_OK=0

ROUTER_OK=0
ROUTER_MODEL=''
ROUTER_STATE='unknown'
ROUTER_EGRESS=''
ROUTER_WARP=''
ROUTER_DIRECT_IP=''
ROUTER_RETRY_AFTER=''
ROUTER_ATTEMPTS=0
ROUTER_RESETS_AT=''
ROUTER_STATE_PATH=''
ROUTER_MESSAGE=''
ROUTER_ERROR_CODE=1

# ----------------------------------------------------------------------------
# Tema hitam putih (hanya saat stdout terminal)
# ----------------------------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m\033[40m\033[97m'
  C_BG=$'\033[40m'
  C_WHITE=$'\033[97m'
  C_BOLD=$'\033[1;97m'
  C_INVERSE=$'\033[30;47m'
  C_DIM=$'\033[97m'
  C_RED=$'\033[1;97m'
  C_GREEN=$'\033[97m'
  C_YELLOW=$'\033[97m'
  C_CYAN=$'\033[1;97m'
  C_BOLDCYAN=$'\033[1;97m'
else
  C_RESET='' C_BG='' C_WHITE='' C_BOLD='' C_INVERSE=''
  C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_BOLDCYAN=''
fi

# ----------------------------------------------------------------------------
# Helper umum
# ----------------------------------------------------------------------------
fail_usage() { printf '%s\n' "$*" >&2; exit 2; }
platform_name() { if [ "$IS_TERMUX" -eq 1 ]; then printf 'Termux (Android)'; else printf 'Linux'; fi; }
clear_screen() { if [ -t 1 ]; then printf '\033[40m\033[97m\033[2J\033[H'; fi; }
cleanup_terminal() {
  if [ -t 1 ]; then printf '\033[0m\033[?25h'; fi
  if [ "${TERMUX_WAKE_LOCKED:-0}" -eq 1 ] && command -v termux-wake-unlock >/dev/null 2>&1; then
    termux-wake-unlock >/dev/null 2>&1 || true
  fi
}

read_key() {
  local key=''
  if IFS= read -rsn1 key; then
    if [ -z "$key" ]; then KEY=$'\r'; else KEY="$key"; fi
  else
    KEY='q'
  fi
}

run_timed() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then timeout "${secs}s" "$@"; else "$@"; fi
}

json_string() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  printf '"%s"' "$s"
}
json_value() { if [ -n "${1:-}" ]; then json_string "$1"; else printf 'null'; fi; }

utc_next_midnight() {
  if date -u -d 'tomorrow 00:00:00' +%Y-%m-%dT%H:%M:%SZ >/dev/null 2>&1; then
    date -u -d 'tomorrow 00:00:00' +%Y-%m-%dT%H:%M:%SZ
  else
    date -u -d '@'$(( $(date -u +%s) / 86400 * 86400 + 86400 )) +%Y-%m-%dT%H:%M:%SZ
  fi
}

format_remaining() {
  local resets_at="$1" now reset_ts diff
  now=$(date -u +%s)
  reset_ts=$(date -u -d "$resets_at" +%s 2>/dev/null || echo "$now")
  diff=$((reset_ts - now))
  [ "$diff" -lt 0 ] && diff=0
  printf '%02d:%02d' $((diff / 3600)) $(((diff % 3600) / 60))
}

# ----------------------------------------------------------------------------
# Bantuan & argumen
# ----------------------------------------------------------------------------
show_help() {
  cat <<'EOF'
quota-router.sh — Cloudflare WARP free-tier quota router + access check + TUI
(Linux dan Termux/Android)

Pemakaian:
  ./quota-router.sh [opsi]

Opsi:
  --attempts N              Batas percobaan rotasi (0 = unlimited sampai berhasil)
  --proxy URL               Proxy WARP mode warp-cli (default: http://127.0.0.1:40000)
  --endpoint URL            Endpoint chat completions
  --trace-url URL           URL Cloudflare trace untuk cek egress
  --state-dir DIR           Direktori state (default: $XDG_STATE_HOME/opencode/quota-router
                            atau ~/.local/state/opencode/quota-router)
  --probe-timeout SEC       Timeout satu probe model (default: 20)
  --egress-timeout SEC      Timeout cek egress (default: 8)
  --transient-retries N     Retry error non-kuota (default: 2)
  --no-tui                  Mode headless sekali jalan
  --no-warp                 Jangan connect/rotate WARP; pakai koneksi saat ini
  --access-check-only       Hanya jalankan cek akses lalu keluar
  --status-only             Tampilkan status WARP lalu keluar

Termux/Android:
  --warp-app                Paksa mode aplikasi 1.1.1.1 (default di Termux)
  --warp-cli                Paksa mode warp-cli (butuh warp-cli terpasang)
  --app-wait SEC            Batas tunggu WARP app aktif/reconnect (default: 60)

  -h, --help                Tampilkan bantuan ini

Exit code:
  0  sukses / akses tersedia
  1  gagal / tidak ada kuota / akses tidak tersedia
  3  warp-cli tidak ditemukan
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) show_help; exit 0 ;;
      --no-tui|-NoTui) NO_TUI=1; shift; continue ;;
      --no-warp|-NoWarp) NO_WARP=1; shift; continue ;;
      --access-check-only|-AccessCheckOnly) ACCESS_CHECK_ONLY=1; shift; continue ;;
      --status-only|-StatusOnly) STATUS_ONLY=1; shift; continue ;;
      --warp-app|-WarpApp) WARP_MODE_REQUEST='app'; shift; continue ;;
      --warp-cli|-WarpCli) WARP_MODE_REQUEST='cli'; shift; continue ;;
      --attempts|-Attempts|--proxy|-Proxy|--endpoint|-Endpoint|--trace-url|-TraceUrl|\
      --state-dir|-StateDir|--probe-timeout|-ProbeTimeoutSec|\
      --egress-timeout|-EgressTimeoutSec|--transient-retries|-TransientRetries|\
      --app-wait|-AppWait)
        [ $# -ge 2 ] || fail_usage "Opsi $1 butuh nilai"
        case "$1" in
          --attempts|-Attempts) ATTEMPTS="$2" ;;
          --proxy|-Proxy) PROXY="$2" ;;
          --endpoint|-Endpoint) ENDPOINT="$2" ;;
          --trace-url|-TraceUrl) TRACE_URL="$2" ;;
          --state-dir|-StateDir) STATE_DIR="$2" ;;
          --probe-timeout|-ProbeTimeoutSec) PROBE_TIMEOUT="$2" ;;
          --egress-timeout|-EgressTimeoutSec) EGRESS_TIMEOUT="$2" ;;
          --transient-retries|-TransientRetries) TRANSIENT_RETRIES="$2" ;;
          --app-wait|-AppWait) APP_WAIT="$2" ;;
        esac
        shift 2 ;;
      *) fail_usage "Opsi tidak dikenal: $1 (gunakan --help untuk bantuan)" ;;
    esac
  done

  local spec
  for spec in "attempts:$ATTEMPTS" "probe-timeout:$PROBE_TIMEOUT" \
              "egress-timeout:$EGRESS_TIMEOUT" "transient-retries:$TRANSIENT_RETRIES" \
              "app-wait:$APP_WAIT"; do
    local name="${spec%%:*}" value="${spec#*:}"
    case "$value" in ''|*[!0-9]*) fail_usage "--$name harus angka" ;; esac
  done
  [ "$PROBE_TIMEOUT" -ge 3 ] || PROBE_TIMEOUT=3
  [ "$EGRESS_TIMEOUT" -ge 2 ] || EGRESS_TIMEOUT=2
  [ "$APP_WAIT" -ge 3 ] || APP_WAIT=3
}

# ----------------------------------------------------------------------------
# Tools & path
# ----------------------------------------------------------------------------
find_tool() {
  local name="$1" c
  for c in "/system/bin/$name" "${PREFIX:-}/bin/$name" "$(command -v "$name" 2>/dev/null || true)"; do
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

resolve_tools() {
  local c prefix="${PREFIX:-}"
  if [ -n "${QUOTA_ROUTER_WARP_CLI:-}" ] && [ -x "$QUOTA_ROUTER_WARP_CLI" ]; then
    WARP_CLI="$QUOTA_ROUTER_WARP_CLI"
  fi
  if [ -z "$WARP_CLI" ]; then
    local -a candidates=()
    if [ -n "$prefix" ]; then candidates+=("$prefix/bin/warp-cli" "$prefix/local/bin/warp-cli"); fi
    candidates+=(
      /usr/bin/warp-cli /usr/local/bin/warp-cli /bin/warp-cli
      "$HOME/.local/bin/warp-cli" "$HOME/bin/warp-cli"
      /data/data/com.termux/files/usr/bin/warp-cli
      /data/data/com.termux/files/usr/local/bin/warp-cli
    )
    for c in "${candidates[@]}"; do
      if [ -n "$c" ] && [ -x "$c" ]; then WARP_CLI="$c"; break; fi
    done
  fi
  if [ -z "$WARP_CLI" ]; then WARP_CLI=$(command -v warp-cli 2>/dev/null || true); fi
  if [ -n "$prefix" ] && [ -x "$prefix/bin/curl" ]; then
    CURL_BIN="$prefix/bin/curl"
  else
    CURL_BIN=$(command -v curl 2>/dev/null || true)
  fi
}

resolve_android_tools() {
  PM_BIN=$(find_tool pm || true)
  AM_BIN=$(find_tool am || true)
  CMD_BIN=$(find_tool cmd || true)
  MONKEY_BIN=$(find_tool monkey || true)
}

detect_warp_app() {
  WARP_APP_INSTALLED=0
  [ -n "$PM_BIN" ] || return 0
  local out
  out=$(run_timed 8 "$PM_BIN" list packages "$WARP_APP_PKG" 2>/dev/null || true)
  case "$out" in
    *"package:$WARP_APP_PKG"*) WARP_APP_INSTALLED=1 ;;
  esac
}

select_warp_mode() {
  if [ -n "$WARP_MODE_REQUEST" ]; then
    WARP_MODE="$WARP_MODE_REQUEST"
  elif [ "$IS_TERMUX" -eq 1 ]; then
    WARP_MODE='app'
  else
    WARP_MODE='cli'
  fi
  if [ "$WARP_MODE" = 'app' ]; then
    WARP_STATE_TTL=10
    resolve_android_tools
    detect_warp_app
  fi
}

init_paths() {
  if [ -z "$STATE_DIR" ]; then
    local base="${XDG_STATE_HOME:-$HOME/.local/state}"
    STATE_DIR="$base/opencode/quota-router"
  fi
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  STATE_PATH="$STATE_DIR/quota-router.json"
  PAYLOAD_PATH="$STATE_DIR/quota-router-payload.json"
  HEADER_PATH="$STATE_DIR/quota-router-headers.txt"
  BODY_PATH="$STATE_DIR/quota-router-body.txt"
}

# ----------------------------------------------------------------------------
# WARP CLI + aplikasi Android 1.1.1.1
# ----------------------------------------------------------------------------
invoke_warp() {
  local timeout_s="$1"; shift
  if [ -z "$WARP_CLI" ]; then printf 'warp-cli not found\n' >&2; return 127; fi
  local out rc
  out=$(run_timed "$timeout_s" "$WARP_CLI" --accept-tos --no-ansi "$@" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then printf 'warp-cli %s failed: %s\n' "$*" "$out" >&2; return "$rc"; fi
  return 0
}

get_warp_status_now() {
  WARP_STATUS_OK=0
  WARP_STATUS_STATE='unknown'
  if [ "$WARP_MODE" = 'app' ]; then
    [ -n "$CURL_BIN" ] || return 0
    local out ip warp colo loc
    out=$(get_egress direct || true)
    [ -n "$out" ] || return 0
    WARP_STATUS_OK=1
    IFS='|' read -r ip warp colo loc <<< "$out"
    case "$warp" in
      on|plus) WARP_STATUS_STATE='connected' ;;
      off)     WARP_STATUS_STATE='disconnected' ;;
    esac
    return 0
  fi
  [ -n "$WARP_CLI" ] || return 0
  local out rc
  out=$(run_timed 10 "$WARP_CLI" --accept-tos --no-ansi status 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || return 0
  WARP_STATUS_OK=1
  case "$out" in
    *Disconnected*|*Unable*) WARP_STATUS_STATE='disconnected' ;;
    *Connected*)             WARP_STATUS_STATE='connected' ;;
  esac
}

refresh_warp_state() {
  local force="${1:-0}" now
  now=$(date +%s)
  if [ "$force" -eq 0 ] && [ -n "$WARP_STATE_CACHE" ] && [ $((now - WARP_STATE_CACHE_AT)) -lt "$WARP_STATE_TTL" ]; then
    return 0
  fi
  get_warp_status_now
  WARP_STATE_CACHE="$WARP_STATUS_STATE"
  WARP_STATE_CACHE_AT="$now"
}

wait_warp_connected() {
  local timeout_s="${1:-30}" deadline di=0
  deadline=$(( $(date +%s) + timeout_s ))
  local -a delays=(0.3 0.5 0.8 1.0 1.2 1.5)
  while :; do
    get_warp_status_now
    WARP_STATE_CACHE="$WARP_STATUS_STATE"
    WARP_STATE_CACHE_AT=$(date +%s)
    [ "$WARP_STATUS_STATE" = 'connected' ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep "${delays[$di]}" 2>/dev/null || sleep 1
    [ "$di" -lt 5 ] && di=$((di + 1))
  done
}

open_warp_app() {
  local activity=''
  if [ -n "$CMD_BIN" ] && [ -n "$AM_BIN" ]; then
    activity=$(run_timed 5 "$CMD_BIN" package resolve-activity --brief "$WARP_APP_PKG" 2>/dev/null | tail -n1 | tr -d '\r' || true)
    case "$activity" in
      */*) if run_timed 5 "$AM_BIN" start -n "$activity" >/dev/null 2>&1; then return 0; fi ;;
    esac
  fi
  if [ -n "$MONKEY_BIN" ] && run_timed 8 "$MONKEY_BIN" -p "$WARP_APP_PKG" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

app_egress_connected() {
  APP_EGRESS_IP=''
  APP_EGRESS_WARP=''
  local out ip warp
  out=$(get_egress direct || true)
  [ -n "$out" ] || return 1
  IFS='|' read -r ip warp _ _ <<< "$out"
  APP_EGRESS_IP="$ip"
  APP_EGRESS_WARP="$warp"
  case "$warp" in on|plus) return 0 ;; *) return 1 ;; esac
}

wait_app_connected() {
  local timeout_s="${1:-60}" deadline
  deadline=$(( $(date +%s) + timeout_s ))
  while :; do
    app_egress_connected && return 0
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 2
  done
}

app_rotate_warp() {
  local old_ip="$1" timeout_s="${2:-60}" deadline out ip warp k
  deadline=$(( $(date +%s) + timeout_s ))
  printf '  %sRotasi WARP lewat aplikasi 1.1.1.1:%s\n' "$C_CYAN" "$C_RESET"
  printf '   1. Buka aplikasi 1.1.1.1 lalu matikan dan nyalakan lagi WARP.\n'
  printf '   2. Jika IP egress tidak berubah/kuota tetap habis: Setelan Android > Aplikasi > 1.1.1.1 > Penyimpanan > Hapus data, lalu aktifkan WARP lagi.\n'
  printf '   3. Script lanjut otomatis saat egress IP berubah (atau tekan sembarang tombol di terminal).\n'
  open_warp_app || true

  while :; do
    if [ -t 0 ]; then
      if IFS= read -rsn1 -t 1 k; then
        printf '  %sLanjut (konfirmasi manual)%s\n' "$C_DIM" "$C_RESET"
        return 0
      fi
    else
      sleep 2
    fi

    out=$(get_egress direct || true)
    if [ -n "$out" ]; then
      IFS='|' read -r ip warp _ _ <<< "$out"
      case "$warp" in
        on|plus)
          if [ -n "$ip" ] && [ "$ip" != "$old_ip" ]; then
            printf '%s  WARP reconnect terdeteksi: IP %s -> %s%s\n' "$C_GREEN" "${old_ip:-unknown}" "$ip" "$C_RESET"
            return 0
          fi ;;
      esac
    fi

    if [ "$(date +%s)" -ge "$deadline" ]; then
      printf '%s  rotation timeout: egress IP tidak berubah (%s)%s\n' "$C_YELLOW" "${old_ip:-unknown}" "$C_RESET"
      return 1
    fi
  done
}

# ----------------------------------------------------------------------------
# Jaringan: egress, proxy TCP, probe kuota, urutan model
# ----------------------------------------------------------------------------
get_egress() {
  local mode="${1:-direct}"
  [ -n "$CURL_BIN" ] || return 1
  local -a args=(-sS --connect-timeout 4 --max-time "$EGRESS_TIMEOUT")
  if [ "$mode" = 'proxy' ]; then
    if [ -n "$PROXY" ]; then args+=(-x "$PROXY"); fi
  else
    args+=(--noproxy '*')
  fi
  args+=("$TRACE_URL")

  local out
  out=$("$CURL_BIN" "${args[@]}" 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | tr -d '\r' | awk -F= '
    /^ip=/{ip=substr($0,4)} /^warp=/{warp=substr($0,6)}
    /^colo=/{colo=substr($0,6)} /^loc=/{loc=substr($0,5)}
    END { printf "%s|%s|%s|%s\n", ip, warp, colo, loc }'
}

parse_proxy_parts() {
  PROXY_HOST='127.0.0.1'
  PROXY_PORT='40000'
  if [ -z "$PROXY" ]; then PROXY_HOST=''; PROXY_PORT=''; return 0; fi
  local rest="${PROXY#*://}"
  rest="${rest%%/*}"
  if [ "${rest##*:}" != "$rest" ]; then
    PROXY_HOST="${rest%:*}"
    PROXY_PORT="${rest##*:}"
  else
    PROXY_HOST="$rest"
    PROXY_PORT='80'
  fi
  [ -n "$PROXY_HOST" ] || PROXY_HOST='127.0.0.1'
  case "$PROXY_PORT" in ''|*[!0-9]*) PROXY_PORT='40000' ;; esac
}

test_tcp_port() {
  local host="$1" port="$2" timeout_s="${3:-2}"
  [ -n "$host" ] && [ -n "$port" ] || return 1
  if command -v timeout >/dev/null 2>&1; then
    if timeout "${timeout_s}s" bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then return 0; fi
    if command -v nc >/dev/null 2>&1 && timeout "${timeout_s}s" nc -z "$host" "$port" >/dev/null 2>&1; then return 0; fi
    return 1
  fi
  if bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then return 0; fi
  if command -v nc >/dev/null 2>&1 && nc -z -w "$timeout_s" "$host" "$port" >/dev/null 2>&1; then return 0; fi
  return 1
}

test_quota() {
  local model="$1"
  PROBE_STATE='unreachable'
  PROBE_STATUS=0
  PROBE_RETRY_AFTER=''
  [ -n "$CURL_BIN" ] || return 0

  local payload
  payload=$(printf '{"model":"%s","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"stream":false}' "$model")
  printf '%s' "$payload" > "$PAYLOAD_PATH" 2>/dev/null || true

  local -a args=(
    -sS --connect-timeout 4 --max-time "$PROBE_TIMEOUT"
    -o "$BODY_PATH" -D "$HEADER_PATH" -w '%{http_code}'
    -X POST
    -H 'Authorization: Bearer public'
    -H 'Content-Type: application/json'
    -H 'User-Agent: opencode/2.3.2'
    --data-binary "@$PAYLOAD_PATH"
    "$ENDPOINT"
  )
  if [ "$WARP_MODE" = 'app' ]; then
    args+=(--noproxy '*')
  elif [ -n "$PROXY" ]; then
    args=(-x "$PROXY" "${args[@]}")
  fi

  local out rc
  out=$(run_timed $((PROBE_TIMEOUT + 5)) "$CURL_BIN" "${args[@]}" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && [[ "$out" =~ ^[0-9]{3}$ ]]; then
    PROBE_STATUS="$out"
  else
    PROBE_STATUS=0
  fi

  if [ -f "$HEADER_PATH" ]; then
    PROBE_RETRY_AFTER=$(sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$HEADER_PATH" | tail -n1 | tr -d '\r')
  fi

  if [ "$PROBE_STATUS" -eq 200 ]; then
    PROBE_STATE='ok'
  elif [ "$PROBE_STATUS" -eq 0 ]; then
    PROBE_STATE='unreachable'
  elif [ -f "$BODY_PATH" ] && grep -q 'FreeUsageLimitError' "$BODY_PATH" 2>/dev/null; then
    PROBE_STATE='exhausted'
  elif [ -f "$BODY_PATH" ] && grep -q 'RegionError' "$BODY_PATH" 2>/dev/null; then
    PROBE_STATE='region'
  elif [ -f "$BODY_PATH" ] && grep -q 'Model is unavailable' "$BODY_PATH" 2>/dev/null; then
    PROBE_STATE='offline'
  elif [ "$PROBE_STATUS" -eq 401 ]; then
    PROBE_STATE='auth'
  else
    PROBE_STATE='other'
  fi

  rm -f "$BODY_PATH" "$HEADER_PATH" "$PAYLOAD_PATH" 2>/dev/null || true
}

last_working_model() {
  [ -f "$STATE_PATH" ] || return 0
  local val=''
  val=$(sed -n 's/.*"lastModel"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STATE_PATH" 2>/dev/null | head -n1)
  if [ -z "$val" ]; then
    val=$(sed -n 's/.*"model"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STATE_PATH" 2>/dev/null | head -n1)
  fi
  printf '%s' "$val"
}

refresh_model_order() {
  local last m found=0
  last=$(last_working_model)
  MODEL_ORDER=()
  if [ -n "$last" ]; then
    for m in "${FREE_MODELS[@]}"; do
      if [ "$m" = "$last" ]; then found=1; break; fi
    done
  fi
  if [ "$found" -eq 1 ]; then
    MODEL_ORDER+=("$last")
    for m in "${FREE_MODELS[@]}"; do
      if [ "$m" != "$last" ]; then MODEL_ORDER+=("$m"); fi
    done
  else
    MODEL_ORDER=("${FREE_MODELS[@]}")
  fi
}

test_all_models() {
  ALL_MODEL=''
  ALL_PROBE_STATE=''
  ALL_PROBE_STATUS=0
  ALL_PROBE_RETRY_AFTER=''
  ALL_STATES=''
  refresh_model_order

  local model last_status=0 last_retry='' verdict='unknown' cand
  for model in "${MODEL_ORDER[@]}"; do
    test_quota "$model"
    ALL_STATES+="$model=$PROBE_STATE,"
    if [ "$PROBE_STATE" = 'ok' ]; then
      ALL_MODEL="$model"
      ALL_PROBE_STATE='ok'
      ALL_PROBE_STATUS="$PROBE_STATUS"
      ALL_PROBE_RETRY_AFTER="$PROBE_RETRY_AFTER"
      return 0
    fi
    last_status="$PROBE_STATUS"
    last_retry="$PROBE_RETRY_AFTER"
  done

  for cand in exhausted region offline auth unreachable other; do
    case ",$ALL_STATES" in *"=$cand,"*) verdict="$cand"; break ;; esac
  done
  ALL_PROBE_STATE="$verdict"
  ALL_PROBE_STATUS="$last_status"
  ALL_PROBE_RETRY_AFTER="$last_retry"
  return 1
}

# ----------------------------------------------------------------------------
# State JSON
# ----------------------------------------------------------------------------
write_state_file() {
  local updated_at retry_json last tmp
  updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  last="${ROUTER_MODEL:-}"
  [ -n "$last" ] || last=$(last_working_model || true)
  retry_json='null'
  if [[ "${ROUTER_RETRY_AFTER:-}" =~ ^[0-9]+$ ]]; then retry_json="$ROUTER_RETRY_AFTER"; fi
  tmp="$STATE_PATH.tmp.$$"
  {
    printf '{\n'
    printf '  "updatedAt": %s,\n' "$(json_string "$updated_at")"
    printf '  "egress": %s,\n' "$(json_value "${ROUTER_EGRESS:-}")"
    printf '  "warp": %s,\n' "$(json_value "${ROUTER_WARP:-}")"
    printf '  "directIp": %s,\n' "$(json_value "${ROUTER_DIRECT_IP:-}")"
    printf '  "model": %s,\n' "$(json_value "${ROUTER_MODEL:-}")"
    printf '  "lastModel": %s,\n' "$(json_value "$last")"
    printf '  "state": %s,\n' "$(json_string "${ROUTER_STATE:-unknown}")"
    printf '  "retryAfter": %s,\n' "$retry_json"
    printf '  "attempts": %s,\n' "${ROUTER_ATTEMPTS:-0}"
    printf '  "resetsAt": %s\n' "$(json_string "${ROUTER_RESETS_AT:-}")"
    printf '}\n'
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_PATH" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
}

# ----------------------------------------------------------------------------
# Cek akses
# ----------------------------------------------------------------------------
access_line() {
  local ok="$1" required="$2" name="$3" detail="$4" tag color
  if [ "$ok" -eq 1 ]; then
    tag='[PASS]'; color="$C_GREEN"
  elif [ "$required" -eq 1 ]; then
    tag='[FAIL]'; color="$C_RED"; ACCESS_FAILED=$((ACCESS_FAILED + 1))
  else
    tag='[INFO]'; color="$C_DIM"
  fi
  printf '%s%s %-18s %s%s\n' "$color" "$tag" "$name" "$detail" "$C_RESET"
}

invoke_access_check() {
  ACCESS_FAILED=0
  local curl_ok=0 warp_cli_ok=0 warp_required=0
  local warp_state='unknown' daemon_ok=0 connected=0
  local proxy_required=0 tcp_ok=0 egress_proxy='' direct_out='' warp_on=0
  local endpoint_reachable=0
  local d_ip='' d_warp=''

  [ -n "$CURL_BIN" ] && curl_ok=1
  [ -n "$WARP_CLI" ] && warp_cli_ok=1
  [ "$NO_WARP" -eq 0 ] && warp_required=1
  if [ "$WARP_MODE" = 'cli' ] && [ -n "$PROXY" ]; then proxy_required=1; fi

  printf '\n%s================ CEK AKSES / ACCESS CHECK ================%s\n' "$C_CYAN" "$C_RESET"
  access_line 1 0 'Platform' "$(platform_name) | bash $BASH_VERSION"
  access_line 1 0 'WARP mode' "$WARP_MODE"

  if [ "$curl_ok" -eq 1 ]; then
    access_line 1 1 'curl' "$CURL_BIN"
  else
    access_line 0 1 'curl' 'curl tidak ditemukan di PATH'
  fi

  if [ "$curl_ok" -eq 1 ]; then direct_out=$(get_egress direct || true); fi
  if [ -n "$direct_out" ]; then IFS='|' read -r d_ip d_warp _ _ <<< "$direct_out"; fi

  if [ "$WARP_MODE" = 'app' ]; then
    if [ -n "$PM_BIN" ]; then
      if [ "$WARP_APP_INSTALLED" -eq 1 ]; then
        access_line 1 "$warp_required" 'WARP app 1.1.1.1' "$WARP_APP_PKG installed"
      else
        access_line 0 "$warp_required" 'WARP app 1.1.1.1' "$WARP_APP_PKG tidak terdeteksi"
      fi
    else
      access_line 0 0 'WARP app 1.1.1.1' 'cek paket tidak tersedia (pm tidak ada)'
    fi
    if [ -n "$direct_out" ]; then
      case "$d_warp" in
        on|plus) warp_state='connected' ;;
        off)     warp_state='disconnected' ;;
      esac
    fi
    [ "$warp_state" = 'connected' ] && connected=1
    access_line "$connected" "$warp_required" 'WARP connected' "state=$warp_state (warp=$d_warp)"
    access_line 1 0 'WARP transport' 'Android VPN langsung (tanpa proxy lokal)'
  else
    if [ "$warp_cli_ok" -eq 1 ]; then
      access_line 1 "$warp_required" 'warp-cli' "$WARP_CLI"
    else
      access_line 0 "$warp_required" 'warp-cli' 'warp-cli tidak ditemukan (pasang Cloudflare WARP)'
    fi
    if [ "$warp_cli_ok" -eq 1 ]; then
      get_warp_status_now
      daemon_ok="$WARP_STATUS_OK"
      warp_state="$WARP_STATUS_STATE"
      access_line "$daemon_ok" "$warp_required" 'WARP daemon' "status query ok; state=$warp_state"
    else
      access_line 0 "$warp_required" 'WARP daemon' 'warp-cli tidak ada'
    fi
    [ "$warp_state" = 'connected' ] && connected=1
    access_line "$connected" "$warp_required" 'WARP connected' "state=$warp_state"

    parse_proxy_parts
    if [ "$proxy_required" -eq 1 ] && test_tcp_port "$PROXY_HOST" "$PROXY_PORT" 2; then tcp_ok=1; fi
    local proxy_ok=1
    if [ "$proxy_required" -eq 1 ] && [ "$tcp_ok" -ne 1 ]; then proxy_ok=0; fi
    if [ "$proxy_required" -eq 1 ]; then
      access_line "$proxy_ok" "$proxy_required" 'WARP proxy' "$PROXY_HOST:$PROXY_PORT tcp=$tcp_ok"
    else
      access_line 1 0 'WARP proxy' 'proxy tidak dipakai'
    fi
  fi

  if [ -n "$direct_out" ]; then
    access_line 1 0 'Egress direct' "$d_ip warp=$d_warp"
  else
    access_line 0 0 'Egress direct' 'egress direct tidak terdeteksi'
  fi

  if [ "$WARP_MODE" = 'cli' ]; then
    if [ "$tcp_ok" -eq 1 ]; then egress_proxy=$(get_egress proxy || true); fi
    if [ -n "$egress_proxy" ]; then
      local p_ip p_warp p_colo
      IFS='|' read -r p_ip p_warp p_colo _ <<< "$egress_proxy"
      access_line 1 "$proxy_required" 'Egress via proxy' "$p_ip warp=$p_warp colo=$p_colo"
      case "$p_warp" in on|plus) warp_on=1 ;; esac
    else
      access_line 0 "$proxy_required" 'Egress via proxy' 'egress via proxy tidak terdeteksi'
    fi
  else
    case "$d_warp" in on|plus) warp_on=1 ;; esac
  fi
  if [ "$warp_on" -eq 1 ]; then
    access_line 1 0 'WARP warp=on' 'traffic lewat WARP'
  else
    access_line 0 0 'WARP warp=on' 'warp flag bukan on'
  fi

  if [ "$curl_ok" -eq 1 ]; then
    test_all_models || true
    if [ "$ALL_PROBE_STATUS" -ne 0 ]; then endpoint_reachable=1; fi
  fi
  access_line "$endpoint_reachable" 1 'Endpoint reachable' "$ENDPOINT (http=$ALL_PROBE_STATUS)"
  if [ -n "$ALL_MODEL" ]; then
    access_line 1 1 'Model access' "OK model=$ALL_MODEL"
  else
    local pstate="${ALL_PROBE_STATE:-unknown}"
    access_line 0 1 'Model access' "tidak ada model 'ok'; state=$pstate"
  fi

  printf '%s----------------------------------------------------------%s\n' "$C_CYAN" "$C_RESET"
  if [ "$ACCESS_FAILED" -eq 0 ]; then
    ACCESS_OK=1
    printf '%sAKSES: TERSEDIA  (access available)%s\n' "$C_GREEN" "$C_RESET"
  else
    ACCESS_OK=0
    printf '%sAKSES: TIDAK TERSEDIA  (no access); %s check wajib gagal%s\n' "$C_RED" "$ACCESS_FAILED" "$C_RESET"
  fi
  printf '%sstate dir: %s%s\n' "$C_DIM" "$STATE_DIR" "$C_RESET"
  printf '%s==========================================================%s\n\n' "$C_CYAN" "$C_RESET"
  return 0
}

# ----------------------------------------------------------------------------
# Quota router (satu loop untuk mode app maupun warp-cli)
# ----------------------------------------------------------------------------
invoke_quota_router() {
  local working='' verdict_state='unknown' verdict_retry='' direct='' egress=''
  local attempt=0 transient_fails=0

  ROUTER_OK=0
  ROUTER_MODEL=''
  ROUTER_STATE='unknown'
  ROUTER_EGRESS=''
  ROUTER_WARP=''
  ROUTER_DIRECT_IP=''
  ROUTER_RETRY_AFTER=''
  ROUTER_ATTEMPTS=0
  ROUTER_STATE_PATH="$STATE_PATH"
  ROUTER_ERROR_CODE=1
  ROUTER_MESSAGE=''
  ROUTER_RESETS_AT=''

  if [ "$NO_WARP" -eq 1 ]; then
    direct=$(get_egress direct || true)
    if [ -n "$direct" ]; then
      local d_ip d_warp
      IFS='|' read -r d_ip d_warp _ _ <<< "$direct"
      ROUTER_DIRECT_IP="$d_ip"
      printf 'egress (direct): %s warp=%s\n' "$d_ip" "$d_warp"
    else
      printf 'egress (direct): unknown\n'
    fi

    test_all_models || true
    verdict_state="$ALL_PROBE_STATE"
    verdict_retry="$ALL_PROBE_RETRY_AFTER"
    if [ "$WARP_MODE" = 'app' ]; then
      egress="$direct"
    else
      egress=$(get_egress proxy || true)
      if [ -n "$egress" ]; then
        local p_ip p_warp
        IFS='|' read -r p_ip p_warp _ _ <<< "$egress"
        printf 'egress (proxy):  %s warp=%s\n' "$p_ip" "$p_warp"
      else
        printf 'egress (proxy):  unknown\n'
      fi
    fi
    if [ -n "$ALL_MODEL" ]; then
      working="$ALL_MODEL"
      printf '%squota available on %s%s\n' "$C_GREEN" "$working" "$C_RESET"
    else
      [ -n "$verdict_state" ] || verdict_state='unknown'
      printf '%sno quota on current connection (%s)%s\n' "$C_YELLOW" "$verdict_state" "$C_RESET"
    fi
  else
    if [ "$WARP_MODE" = 'app' ]; then
      if [ -n "$PM_BIN" ] && [ "$WARP_APP_INSTALLED" -ne 1 ]; then
        printf '%sPERINGATAN: aplikasi 1.1.1.1 (%s) tidak terdeteksi oleh pm%s\n' "$C_YELLOW" "$WARP_APP_PKG" "$C_RESET"
      fi
    elif [ -z "$WARP_CLI" ]; then
      printf '%sERROR: warp-cli not found%s\n' "$C_RED" "$C_RESET" >&2
      ROUTER_MESSAGE='warp-cli not found'
      ROUTER_ERROR_CODE=3
      return 1
    fi

    local attempt_total='unlimited'
    if [ "$ATTEMPTS" -gt 0 ]; then attempt_total="$ATTEMPTS"; fi

    while :; do
      if [ "$ATTEMPTS" -gt 0 ] && [ "$attempt" -ge "$ATTEMPTS" ]; then break; fi
      attempt=$((attempt + 1))

      if [ "$WARP_MODE" = 'app' ]; then
        printf 'WARP app attempt %s/%s\n' "$attempt" "$attempt_total"
        if ! app_egress_connected; then
          printf '%s  WARP belum aktif; buka aplikasi 1.1.1.1 lalu nyalakan WARP...%s\n' "$C_YELLOW" "$C_RESET"
          open_warp_app || true
          if ! wait_app_connected "$APP_WAIT"; then
            printf '%s  connect failed: WARP app tidak terdeteksi (egress warp=on)%s\n' "$C_DIM" "$C_RESET"
            transient_fails=$((transient_fails + 1))
            if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
            continue
          fi
        fi
        printf '  egress: %s warp=%s\n' "$APP_EGRESS_IP" "$APP_EGRESS_WARP"
      else
        printf 'WARP attempt %s/%s\n' "$attempt" "$attempt_total"
        local connect_failed=0
        if ! invoke_warp 60 connect; then
          printf '%s  connect failed%s\n' "$C_DIM" "$C_RESET"
          connect_failed=1
        elif ! wait_warp_connected 30; then
          printf '%s  connect failed: warp did not reach connected state%s\n' "$C_DIM" "$C_RESET"
          connect_failed=1
        fi
        if [ "$connect_failed" -eq 1 ]; then
          transient_fails=$((transient_fails + 1))
          if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
          continue
        fi
      fi

      test_all_models || true
      verdict_state="$ALL_PROBE_STATE"
      verdict_retry="$ALL_PROBE_RETRY_AFTER"
      if [ -n "$ALL_MODEL" ]; then
        working="$ALL_MODEL"
        printf '%s  quota available on %s%s\n' "$C_GREEN" "$working" "$C_RESET"
        break
      fi

      local st="${verdict_state:-unknown}"
      if [ "$st" = 'exhausted' ] || [ "$st" = 'region' ]; then
        local rotation_ok=0
        if [ "$WARP_MODE" = 'app' ]; then
          printf '%s  kuota habis/region (%s); perlu rotasi WARP via aplikasi 1.1.1.1%s\n' "$C_YELLOW" "$st" "$C_RESET"
          if app_rotate_warp "$APP_EGRESS_IP" "$APP_WAIT"; then rotation_ok=1; fi
          if [ "$rotation_ok" -ne 1 ]; then
            transient_fails=$((transient_fails + 1))
            if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
            continue
          fi
        else
          printf '%s  that registration is exhausted/unavailable (%s), rotating%s\n' "$C_YELLOW" "$st" "$C_RESET"
          if ! invoke_warp 40 disconnect; then
            rotation_ok=0
          else
            invoke_warp 60 registration delete >/dev/null 2>&1 || printf '%s  no stored registration to delete%s\n' "$C_DIM" "$C_RESET"
            if invoke_warp 90 registration new; then rotation_ok=1; fi
          fi
          if [ "$rotation_ok" -ne 1 ]; then
            printf '%s  rotation failed%s\n' "$C_DIM" "$C_RESET"
            transient_fails=$((transient_fails + 1))
            if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
            continue
          fi
        fi
        transient_fails=0
        continue
      fi

      if [ "$st" = 'unreachable' ]; then
        transient_fails=$((transient_fails + 1))
        if [ "$WARP_MODE" = 'app' ]; then
          printf '%s  endpoint unreachable (%s); retry %s/%s%s\n' \
            "$C_YELLOW" "$st" "$transient_fails" "$TRANSIENT_RETRIES" "$C_RESET"
          if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
          sleep 2
        else
          printf '%s  endpoint unreachable (%s); not deleting registration (retry %s/%s)%s\n' \
            "$C_YELLOW" "$st" "$transient_fails" "$TRANSIENT_RETRIES" "$C_RESET"
          if [ "$transient_fails" -gt "$TRANSIENT_RETRIES" ]; then break; fi
          invoke_warp 40 disconnect >/dev/null 2>&1 || true
        fi
        continue
      fi

      if [ "$WARP_MODE" = 'app' ]; then
        printf '%s  stopping: state=%s; rotasi WARP tidak membantu%s\n' "$C_YELLOW" "$st" "$C_RESET"
      else
        printf '%s  stopping: state=%s; rotating registration would not help%s\n' "$C_YELLOW" "$st" "$C_RESET"
      fi
      break
    done

    if [ "$WARP_MODE" = 'app' ]; then
      egress=$(get_egress direct || true)
      if [ -n "$egress" ]; then
        local e_ip e_warp
        IFS='|' read -r e_ip e_warp _ _ <<< "$egress"
        printf 'egress (direct): %s warp=%s\n' "$e_ip" "$e_warp"
      else
        printf 'egress (direct): unknown\n'
      fi
    else
      egress=$(get_egress proxy || true)
      if [ -n "$egress" ]; then
        local e_ip e_warp
        IFS='|' read -r e_ip e_warp _ _ <<< "$egress"
        printf 'egress (proxy):  %s warp=%s\n' "$e_ip" "$e_warp"
      else
        printf 'egress (proxy):  unknown\n'
      fi
    fi
  fi

  ROUTER_MODEL="$working"
  ROUTER_STATE="${verdict_state:-unknown}"
  ROUTER_RETRY_AFTER="$verdict_retry"
  ROUTER_ATTEMPTS="$attempt"
  ROUTER_RESETS_AT=$(utc_next_midnight)
  if [ "$NO_WARP" -eq 1 ] && [ -n "$direct" ]; then
    local dip
    IFS='|' read -r dip _ _ _ <<< "$direct"
    ROUTER_DIRECT_IP="$dip"
  fi
  if [ -n "$egress" ]; then
    local ep ew
    IFS='|' read -r ep ew _ _ <<< "$egress"
    ROUTER_EGRESS="$ep"
    ROUTER_WARP="$ew"
    if [ "$WARP_MODE" = 'app' ]; then ROUTER_DIRECT_IP="$ep"; fi
  fi

  if [ -n "$working" ]; then
    ROUTER_OK=1
    ROUTER_MESSAGE="free tier available on $working"
  else
    ROUTER_OK=0
    if [ "$WARP_MODE" = 'app' ]; then
      ROUTER_MESSAGE="no WARP app session had quota after $attempt attempts"
    else
      ROUTER_MESSAGE="no WARP registration had quota after $attempt attempts"
    fi
  fi

  write_state_file
  if [ "$ROUTER_OK" -eq 1 ]; then ROUTER_ERROR_CODE=0; return 0; fi
  return 1
}

# ----------------------------------------------------------------------------
# Status WARP
# ----------------------------------------------------------------------------
show_status() {
  printf 'Platform : %s\n' "$(platform_name)"
  printf 'WARP mode : %s\n' "$WARP_MODE"
  if [ "$WARP_MODE" = 'app' ]; then
    if [ -n "$PM_BIN" ]; then
      if [ "$WARP_APP_INSTALLED" -eq 1 ]; then
        printf 'app : installed (%s)\n' "$WARP_APP_PKG"
      else
        printf 'app : NOT DETECTED (%s)\n' "$WARP_APP_PKG"
      fi
    else
      printf 'app : pm tidak tersedia\n'
    fi
  else
    if [ -n "$WARP_CLI" ]; then printf 'warp-cli : %s\n' "$WARP_CLI"; else printf 'warp-cli : not found\n'; fi
  fi
  if [ -n "$CURL_BIN" ]; then printf 'curl : %s\n' "$CURL_BIN"; else printf 'curl : not found\n'; fi
  refresh_warp_state 1
  printf 'state : %s\n' "$WARP_STATE_CACHE"

  local d_out='' d_ip d_warp p_out='' p_ip p_warp tcp_ok=0
  if [ -n "$CURL_BIN" ]; then d_out=$(get_egress direct || true); fi
  if [ -n "$d_out" ]; then
    IFS='|' read -r d_ip d_warp _ _ <<< "$d_out"
    printf 'egress direct : %s warp=%s\n' "$d_ip" "$d_warp"
  else
    printf 'egress direct : unknown\n'
  fi
  if [ "$WARP_MODE" = 'cli' ]; then
    parse_proxy_parts
    if [ -n "$PROXY_HOST" ] && [ -n "$PROXY_PORT" ] && test_tcp_port "$PROXY_HOST" "$PROXY_PORT" 2; then tcp_ok=1; fi
    if [ "$tcp_ok" -eq 1 ]; then p_out=$(get_egress proxy || true); fi
    if [ -n "$p_out" ]; then
      IFS='|' read -r p_ip p_warp _ _ <<< "$p_out"
      printf 'egress proxy : %s warp=%s\n' "$p_ip" "$p_warp"
    else
      printf 'egress proxy : unknown\n'
    fi
    printf 'proxy tcp %s:%s : %s\n' "${PROXY_HOST:-127.0.0.1}" "${PROXY_PORT:-40000}" "$tcp_ok"
  else
    printf 'catatan : toggle WARP di aplikasi 1.1.1.1 untuk reconnect/rotasi\n'
  fi
}

# ----------------------------------------------------------------------------
# TUI
# ----------------------------------------------------------------------------
start_tui() {
  local menu_labels=(
    'Cek Akses / Access Check (verifikasi akses benar ada)'
    'Jalankan Quota Router (connect + test + rotate)'
    'Status WARP'
    'Keluar / Exit'
  )
  local selected=0 i key cols width hr
  if [ -t 1 ]; then printf '\033[?25l'; fi

  while :; do
    refresh_warp_state
    clear_screen
    width=78
    if [ -t 1 ] && command -v tput >/dev/null 2>&1; then
      cols=$(tput cols 2>/dev/null || echo 80)
      case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
      if [ "$cols" -gt 20 ]; then
        width=$((cols - 1))
        if [ "$width" -gt 100 ]; then width=100; fi
      fi
    fi
    hr=$(printf '%*s' "$width" '' | tr ' ' '-')

    printf '%s%s%s\n' "$C_CYAN" "$hr" "$C_RESET"
    printf '%s  quota-router  |  WARP free-tier router + access check%s\n' "$C_BOLDCYAN" "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" "$hr" "$C_RESET"
    printf '  Platform : %s   bash %s\n' "$(platform_name)" "$BASH_VERSION"
    if [ "$WARP_MODE" = 'app' ]; then
      if [ "$WARP_APP_INSTALLED" -eq 1 ]; then
        printf '  WARP app : %s1.1.1.1 installed%s (%s)\n' "$C_GREEN" "$C_RESET" "$WARP_APP_PKG"
      elif [ -n "$PM_BIN" ]; then
        printf '  WARP app : %sNOT DETECTED%s (%s)\n' "$C_RED" "$C_RESET" "$WARP_APP_PKG"
      else
        printf '  WARP app : 1.1.1.1 mode (pm tidak tersedia)\n'
      fi
    elif [ -n "$WARP_CLI" ]; then
      printf '  warp-cli : %sfound%s (%s)\n' "$C_GREEN" "$C_RESET" "$WARP_CLI"
    else
      printf '  warp-cli : %sNOT FOUND%s\n' "$C_RED" "$C_RESET"
    fi
    if [ -n "$CURL_BIN" ]; then
      printf '  curl     : %sfound%s (%s)\n' "$C_GREEN" "$C_RESET" "$CURL_BIN"
    else
      printf '  curl     : %sNOT FOUND%s\n' "$C_RED" "$C_RESET"
    fi
    printf '  WARP     : %s\n' "${WARP_STATE_CACHE:-unknown}"
    if [ "$WARP_MODE" = 'app' ]; then
      printf '  mode     : Android app 1.1.1.1 (direct via VPN)\n'
    else
      printf '  proxy    : %s\n' "$PROXY"
    fi
    printf '%s  state    : %s%s\n' "$C_DIM" "$STATE_DIR" "$C_RESET"
    printf '%s%s%s\n' "$C_CYAN" "$hr" "$C_RESET"

    for i in "${!menu_labels[@]}"; do
      if [ "$i" -eq "$selected" ]; then
        local row="  > $((i + 1)). ${menu_labels[$i]}"
        local pad=$((width - ${#row}))
        [ "$pad" -lt 0 ] && pad=0
        printf '%s%s%*s%s\n' "$C_INVERSE" "$row" "$pad" "" "$C_RESET"
      else
        printf '    %d. %s\n' "$((i + 1))" "${menu_labels[$i]}"
      fi
    done

    printf '%s%s%s\n' "$C_CYAN" "$hr" "$C_RESET"
    printf '%s  Up/Down atau k/j pindah | Enter pilih | 1-4 langsung | q/Esc keluar%s\n' "$C_DIM" "$C_RESET"

    read_key
    key="$KEY"
    [ -n "$key" ] || continue

    if [ "$key" = $'\033' ]; then
      local seq1='' seq2=''
      if IFS= read -rsn1 -t 0.05 seq1 && IFS= read -rsn1 -t 0.05 seq2; then
        case "$seq1$seq2" in
          '[A') selected=$(((selected - 1 + ${#menu_labels[@]}) % ${#menu_labels[@]})) ;;
          '[B') selected=$(((selected + 1) % ${#menu_labels[@]})) ;;
        esac
        continue
      fi
      break
    fi

    case "$key" in
      q|Q) break ;;
      k|K) selected=$(((selected - 1 + ${#menu_labels[@]}) % ${#menu_labels[@]})); continue ;;
      j|J) selected=$(((selected + 1) % ${#menu_labels[@]})); continue ;;
    esac

    local activate=''
    case "$key" in
      $'\r'|$'\n') activate="$selected" ;;
      1) activate=0 ;;
      2) activate=1 ;;
      3) activate=2 ;;
      4) activate=3 ;;
    esac

    case "$activate" in
      0)
        clear_screen
        printf '%sMemeriksa akses... (live probe)%s\n' "$C_CYAN" "$C_RESET"
        invoke_access_check
        printf '%sTekan sembarang tombol untuk kembali...%s\n' "$C_DIM" "$C_RESET"
        read_key ;;
      1)
        clear_screen
        printf '%s---- JALANKAN QUOTA ROUTER ----%s\n\n' "$C_CYAN" "$C_RESET"
        if invoke_quota_router; then
          printf '\n%s---------------- HASIL ----------------%s\n' "$C_CYAN" "$C_RESET"
          printf '%sOK model=%s%s\n' "$C_GREEN" "$ROUTER_MODEL" "$C_RESET"
        else
          printf '\n%s---------------- HASIL ----------------%s\n' "$C_CYAN" "$C_RESET"
          printf '%sGAGAL state=%s%s\n' "$C_YELLOW" "$ROUTER_STATE" "$C_RESET"
        fi
        printf 'egress=%s warp=%s attempts=%s\n' "${ROUTER_EGRESS:-unknown}" "${ROUTER_WARP:-unknown}" "$ROUTER_ATTEMPTS"
        printf '%s\n' "$ROUTER_MESSAGE"
        printf 'quota resets %s - %s from now\n' "$ROUTER_RESETS_AT" "$(format_remaining "$ROUTER_RESETS_AT")"
        printf '%sstate file: %s%s\n' "$C_DIM" "$ROUTER_STATE_PATH" "$C_RESET"
        printf '\n%sTekan sembarang tombol untuk kembali...%s\n' "$C_DIM" "$C_RESET"
        read_key ;;
      2)
        clear_screen
        printf '%s---- STATUS WARP ----%s\n' "$C_CYAN" "$C_RESET"
        show_status
        printf '\n%sTekan sembarang tombol untuk kembali...%s\n' "$C_DIM" "$C_RESET"
        read_key ;;
      3) break ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
  parse_args "$@"
  resolve_tools
  select_warp_mode
  init_paths

  trap cleanup_terminal EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [ "$IS_TERMUX" -eq 1 ] && command -v termux-wake-lock >/dev/null 2>&1; then
    if termux-wake-lock >/dev/null 2>&1; then TERMUX_WAKE_LOCKED=1; fi
  fi

  if [ "$STATUS_ONLY" -eq 1 ]; then
    show_status
    exit 0
  fi

  if [ "$ACCESS_CHECK_ONLY" -eq 1 ]; then
    if [ -z "$CURL_BIN" ]; then
      printf '%scurl tidak ditemukan; akses tidak bisa diverifikasi.%s\n' "$C_RED" "$C_RESET"
    fi
    invoke_access_check
    if [ "$ACCESS_OK" -eq 1 ]; then exit 0; else exit 1; fi
  fi

  if [ "$NO_TUI" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    start_tui
    exit 0
  fi

  if invoke_quota_router; then
    printf '\n%sfree tier available on %s via %s%s\n' "$C_GREEN" "$ROUTER_MODEL" "${ROUTER_EGRESS:-unknown}" "$C_RESET"
    printf '%sstate file: %s%s\n' "$C_DIM" "$ROUTER_STATE_PATH" "$C_RESET"
    exit 0
  fi
  if [ "$ROUTER_ERROR_CODE" -eq 3 ]; then exit 3; fi
  printf '%s%s%s\n' "$C_YELLOW" "$ROUTER_MESSAGE" "$C_RESET"
  printf 'quota resets %s - %s from now\n' "$ROUTER_RESETS_AT" "$(format_remaining "$ROUTER_RESETS_AT")"
  printf '%sstate=%s state file: %s%s\n' "$C_DIM" "$ROUTER_STATE" "$ROUTER_STATE_PATH" "$C_RESET"
  exit 1
}

main "$@"
