#!/usr/bin/env bash
# Integration tests use subprocess fixtures; no Docker daemon or Pushover account is used.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
for dependency in bash jq timeout; do
  command -v "$dependency" >/dev/null || { printf 'Missing test dependency: %s\n' "$dependency" >&2; exit 1; }
done

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/sentinel-tests.XXXXXXXX")
cleanup() {
  # Only remove the temporary directory created by this process.
  case "$TEST_ROOT" in */sentinel-tests.????????) rm -rf -- "$TEST_ROOT" ;; esac
}
trap cleanup EXIT
mkdir -p "$TEST_ROOT/bin"
REAL_DATE=$(command -v date)
export REAL_DATE
cat > "$TEST_ROOT/bin/date" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n ${MOCK_NOW:-} && ${*: -1} == +%s ]]; then
  printf '%s\n' "$MOCK_NOW"
else
  exec "$REAL_DATE" "$@"
fi
MOCK

cat > "$TEST_ROOT/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_DIR/docker.calls"
case "$*" in
  *latest-handshakes*)
    [[ ${MOCK_DOCKER_FAIL:-} != handshakes ]] || exit 1
    cat "$MOCK_DIR/handshakes"
    ;;
  *'cat '*'.conf'*|*'awk '*'.conf'*)
    [[ ${MOCK_DOCKER_FAIL:-} != config ]] || exit 1
    cat "$MOCK_DIR/config"
    ;;
  *inspect*)
    [[ ${MOCK_DOCKER_FAIL:-} != inspect ]] || exit 1
    printf 'running\n'
    ;;
  info*) [[ ${MOCK_DOCKER_FAIL:-} != info ]] ;;
  *) printf 'Unexpected Docker command: %s\n' "$*" >&2; exit 2 ;;
esac
MOCK

cat > "$TEST_ROOT/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
expanded_args=()
body_file= headers_file= write_format= request=curl
while (($#)); do
  case "$1" in
    --output|-o) body_file=$2 ;;
    --dump-header|-D) headers_file=$2 ;;
    --write-out|-w) write_format=$2 ;;
    --data-urlencode)
      case $2 in
        token@*|user@*)
          # Expand only synthetic test credentials and retain the original argv separately.
          expanded_args+=("$1" "${2%%@*}=$(< "${2#*@}")")
          shift 2
          continue
          ;;
      esac
      ;;
    --header|-H)
      if [[ $2 == @* ]]; then
        expanded_args+=("$1" "$(< "${2#@}")")
        shift 2
        continue
      fi
      ;;
    */metrics/json) request=metrics ;;
  esac
  expanded_args+=("$1")
  shift
done
jq -cn --args '$ARGS.positional' -- "${args[@]}" >> "$MOCK_DIR/$request.args"
jq -cn --args '$ARGS.positional' -- "${expanded_args[@]}" >> "$MOCK_DIR/$request.calls"
if [[ $request == metrics ]]; then
  status=${MOCK_METRICS_STATUS:-200}
  body=${MOCK_METRICS_BODY-}
else
  status=${MOCK_HTTP_STATUS:-200}
  body=${MOCK_HTTP_BODY:-'{"status":1,"request":"mock-request"}'}
fi
if [[ -n "$headers_file" ]]; then
  printf 'HTTP/1.1 %s Mock\r\nX-Limit-App-Reset: %s\r\n\r\n' "$status" "${MOCK_QUOTA_RESET:-0}" > "$headers_file"
fi
if [[ -n "$body_file" ]]; then printf '%s' "$body" > "$body_file"; else printf '%s' "$body"; fi
if [[ -n "$write_format" ]]; then printf '%b' "${write_format//\%\{http_code\}/$status}"; fi
exit "${MOCK_CURL_EXIT:-0}"
MOCK
chmod +x "$TEST_ROOT/bin/date" "$TEST_ROOT/bin/docker" "$TEST_ROOT/bin/curl"

HAS_FLOCK=true
if ! command -v flock >/dev/null; then
  HAS_FLOCK=false
  # Git Bash lacks flock. Linux CI exercises actual kernel-backed locking.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_ROOT/bin/flock"
  chmod +x "$TEST_ROOT/bin/flock"
fi

export PATH="$TEST_ROOT/bin:$PATH"
export PUSHOVER_APP_TOKEN=test-app-token PUSHOVER_USER_KEY=test-user-key
export WG_CONTAINER_NAME=test-wireguard WG_INTERFACE=wg0 VPN_NAME=test-vpn
export POLL_INTERVAL=1 TIMEOUT_THRESHOLD=180 DOCKER_TIMEOUT=2
export HTTP_CONNECT_TIMEOUT=1 HTTP_TIMEOUT=2 NOTIFICATION_BATCH_SIZE=5
export DRY_RUN=false
PEER=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

fail() { printf '  %s\n' "$*" >&2; return 1; }
assert_json() { jq -e "$1" "$STATE_FILE" >/dev/null || fail "State assertion failed: $1"; }
assert_calls() {
  local count=0
  if [[ -f "$MOCK_DIR/curl.calls" ]]; then count=$(wc -l < "$MOCK_DIR/curl.calls"); fi
  [[ $count -eq $1 ]] || fail "Expected $1 HTTP calls, found $count"
}
active_peer() { printf '%s\t%s\n' "$PEER" "$(date +%s)" > "$MOCK_DIR/handshakes"; }
run_monitor() { bash "$ROOT/wg-easy-sentinel.sh" "$@" > "$MOCK_DIR/stdout" 2> "$MOCK_DIR/stderr"; }
check_ok() {
  if ! run_monitor "$@"; then cat "$MOCK_DIR/stderr" >&2; fail "Monitor unexpectedly failed: $*"; return 1; fi
}
check_fails() {
  if run_monitor "$@"; then fail "Monitor unexpectedly succeeded: $*"; return 1; fi
}
make_due() {
  jq '.pending |= map(.next_attempt = 0)' "$STATE_FILE" > "$MOCK_DIR/due.json"
  mv "$MOCK_DIR/due.json" "$STATE_FILE"
}

test_first_connection() {
  active_peer
  check_ok --once
  assert_json '.peers["'"$PEER"'"].active == true and (.pending | length) == 0'
  check_ok --once
  assert_calls 1
  grep -q 'wg show wg0 latest-handshakes' "$MOCK_DIR/docker.calls"
  [[ ! -s "$MOCK_DIR/stdout" ]] || fail 'Diagnostic output leaked to stdout'
}
test_empty_snapshot() {
  active_peer; check_ok --once
  : > "$MOCK_DIR/handshakes"
  check_ok --once
  assert_calls 2
  assert_json '([.peers[] | select(.active)] | length) == 0'
}
test_failed_snapshot() {
  active_peer; check_ok --once
  cp "$STATE_FILE" "$MOCK_DIR/before"
  export MOCK_DOCKER_FAIL=handshakes
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 1
}
test_delivery_during_observer_failure() {
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  make_due
  export MOCK_DOCKER_FAIL=handshakes MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1}'
  check_fails --once
  assert_calls 2
  assert_json '.peers["'"$PEER"'"].active and (.pending | length) == 0'
}
test_malformed_snapshot() {
  active_peer; check_ok --once
  cp "$STATE_FILE" "$MOCK_DIR/before"
  printf 'unexpected diagnostics, not a snapshot\n' > "$MOCK_DIR/handshakes"
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 1
}
test_duplicate_handshakes() {
  printf '%s %s\n' "$PEER" "$(date +%s)" > "$MOCK_DIR/handshakes"
  check_ok --once
  cp "$STATE_FILE" "$MOCK_DIR/before"
  printf '%s\t%s\n' "$PEER" "$(date +%s)" >> "$MOCK_DIR/handshakes"
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 1
}
test_large_snapshot() {
  export DRY_RUN=true
  local count=2000 now
  now=$(date +%s)
  awk -v count="$count" -v now="$now" '
    BEGIN { for (i = 1; i <= count; i++) printf "%043d=\t%s\n", i, now }
  ' > "$MOCK_DIR/handshakes"
  awk -v count="$count" '
    BEGIN {
      for (i = 1; i <= count; i++) {
        printf "# Client: Synthetic peer %d (mock-id)\n[Peer]\nPublicKey = %043d=\n", i, i
      }
    }
  ' > "$MOCK_DIR/config"
  check_ok --once
  assert_json '(.peers | length == 2000) and all(.peers[]; .active) and
    ([.peers[].name] | index("Synthetic peer 2000") != null) and (.pending | length == 0)'
  assert_calls 0
}
test_retry_survives_restart() {
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  assert_json '.peers["'"$PEER"'"].active and (.pending | length) == 1 and .pending[0].attempts > 0'
  make_due
  export MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1,"request":"recovered"}'
  check_ok --once
  assert_json '(.pending | length) == 0'
  assert_calls 2
}
test_bad_success_body() {
  active_peer
  export MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  assert_json '(.pending | length) == 1'
}
test_non_json_response() {
  active_peer
  export MOCK_HTTP_BODY='temporarily unavailable'
  check_fails --once
  assert_json '(.pending | length) == 1'
}
test_network_failure() {
  active_peer
  export MOCK_CURL_EXIT=28 MOCK_HTTP_STATUS=000 MOCK_HTTP_BODY=''
  check_fails --once
  assert_json '(.pending | length) == 1 and .pending[0].attempts > 0'
}
test_authentication_failure() {
  active_peer
  export MOCK_HTTP_STATUS=400 MOCK_HTTP_BODY='{"status":0,"errors":["invalid token"]}'
  check_fails --once
  assert_json '(.pending | length) == 1 and .pending[0].blocked == true'
  check_fails --once
  assert_calls 1
  check_ok --retry-failed
  assert_json '.pending[0].blocked == false'
  export MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1}'
  check_ok --once
  assert_calls 2
  assert_json '(.pending | length) == 0'
}
test_quota_backoff() {
  export MOCK_NOW
  MOCK_NOW=$("$REAL_DATE" +%s)
  active_peer
  printf 'BBBB\t%s\n' "$MOCK_NOW" >> "$MOCK_DIR/handshakes"
  export MOCK_HTTP_STATUS=429 MOCK_HTTP_BODY='{"status":0}'
  export MOCK_QUOTA_RESET=$((MOCK_NOW + 60))
  check_fails --once
  assert_json '(.pending | length) == 2 and .quota_reset == '"$MOCK_QUOTA_RESET"
  assert_calls 1

  # A later cycle observes a new peer but makes no requests before quota resets.
  MOCK_NOW=$((MOCK_NOW + 30))
  printf 'CCCC\t%s\n' "$MOCK_NOW" >> "$MOCK_DIR/handshakes"
  check_ok --once
  assert_json '.peers.CCCC.active and (.pending | length) == 3'
  assert_calls 1

  MOCK_NOW=$MOCK_QUOTA_RESET
  export MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1}'
  check_ok --once
  assert_json '(.pending | length) == 0'
  assert_calls 4
}
test_per_peer_ordering() {
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  : > "$MOCK_DIR/handshakes"
  check_ok --once
  assert_json '(.pending | length) == 2 and .pending[0].kind == "active" and .pending[1].kind == "inactive"'
  assert_calls 1
  make_due
  export MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1}'
  check_ok --once
  assert_json '(.pending | length) == 0'
  assert_calls 3
}
test_unique_transition_ids() {
  export MOCK_NOW
  MOCK_NOW=$("$REAL_DATE" +%s)
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  : > "$MOCK_DIR/handshakes"
  check_ok --once
  active_peer
  check_ok --once
  assert_json '(.pending | length) == 3 and ([.pending[].id] | unique | length) == 3'
  make_due
  export MOCK_HTTP_STATUS=200 MOCK_HTTP_BODY='{"status":1}'
  check_ok --once
  assert_json '(.pending | length) == 0'
  assert_calls 4
}
test_legacy_migration() {
  active_peer
  printf 'connected:%s:1\nhandshake:%s:%s\n' "$PEER" "$PEER" "$(date +%s)" > "$STATE_FILE"
  check_ok --once
  assert_json '.version == 1 and .peers["'"$PEER"'"].active == true'
  assert_calls 0
}
test_missing_names() {
  active_peer
  export MOCK_DOCKER_FAIL=config
  check_ok --once
  assert_calls 1
}
test_small_clock_skew() {
  printf '%s\t%s\n' "$PEER" "$(( $(date +%s) + 1 ))" > "$MOCK_DIR/handshakes"
  check_ok --once
  assert_json '.peers["'"$PEER"'"].active == true'
}
test_invalid_future_timestamp() {
  active_peer; check_ok --once
  cp "$STATE_FILE" "$MOCK_DIR/before"
  printf '%s\t%s\n' "$PEER" "$(( $(date +%s) + 86400 ))" > "$MOCK_DIR/handshakes"
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
}
test_secret_files() {
  active_peer
  unset PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY
  export PUSHOVER_APP_TOKEN_FILE="$MOCK_DIR/app-secret" PUSHOVER_USER_KEY_FILE="$MOCK_DIR/user-secret"
  # Keep the substitution literal to detect unsafe shell evaluation of secrets.
  # shellcheck disable=SC2016
  printf 'before$(printf INJECTED)after' > "$PUSHOVER_APP_TOKEN_FILE"
  printf 'user"with\\literal' > "$PUSHOVER_USER_KEY_FILE"
  check_ok --once
  jq -e '.[0] | index("token=before$(printf INJECTED)after") != null' -s "$MOCK_DIR/curl.calls" >/dev/null
  jq -e '.[0] | index("user=user\"with\\literal") != null' -s "$MOCK_DIR/curl.calls" >/dev/null
  jq -se '.[0] | .[0] == "--disable" and any(.[]; startswith("token@")) and any(.[]; startswith("user@")) and
    all(.[]; (startswith("token=") or startswith("user=")) | not)' "$MOCK_DIR/curl.args" >/dev/null
  if grep -Fq -f "$PUSHOVER_APP_TOKEN_FILE" -f "$PUSHOVER_USER_KEY_FILE" "$MOCK_DIR/stderr"; then
    fail 'Credential contents leaked to curl arguments or logs'
  fi
}
test_metrics_snapshot() {
  export MOCK_NOW=1700000000 WG_METRICS_URL=https://vpn.test/metrics/json
  export WG_METRICS_TOKEN_FILE="$MOCK_DIR/metrics-token"
  printf 'test-metrics-token\n' > "$WG_METRICS_TOKEN_FILE"
  MOCK_METRICS_BODY=$(jq -cn --arg key "$PEER" '{
    wireguard_configured_peers: 3,
    clients: [
      {name:"Metrics peer",enabled:true,publicKey:$key,latestHandshakeAt:"2023-11-14T22:13:20.123Z"},
      {name:"Disabled peer",enabled:false,publicKey:"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",latestHandshakeAt:"2023-11-14T22:13:20.123Z"},
      {name:"Never connected",enabled:true,publicKey:"CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=",latestHandshakeAt:null}
    ]
  }')
  export MOCK_METRICS_BODY

  check_ok --once
  assert_json '(.pending | length) == 0 and (.peers | length) == 2 and
    .peers["'"$PEER"'"] == {name:"Metrics peer",active:true,last_handshake:1700000000} and
    any(.peers[]; .name == "Never connected" and .active == false and .last_handshake == 0)'
  assert_calls 1
  jq -se 'length == 1 and (.[0] | .[0] == "--disable" and any(.[]; startswith("@")))' "$MOCK_DIR/metrics.args" >/dev/null
  jq -se '.[0] | index("Authorization: Bearer test-metrics-token") != null' "$MOCK_DIR/metrics.calls" >/dev/null
  jq -se '.[0] | any(.[]; contains("Metrics peer"))' "$MOCK_DIR/curl.calls" >/dev/null
  [[ ! -e $MOCK_DIR/docker.calls ]] || fail 'Metrics mode accessed Docker'
  if grep -q 'test-metrics-token' "$MOCK_DIR/metrics.args" "$MOCK_DIR/curl.args" "$MOCK_DIR/stderr"; then
    fail 'Metrics credential leaked to curl arguments or logs'
  fi

  cp "$STATE_FILE" "$MOCK_DIR/before"
  export MOCK_METRICS_BODY='{"wireguard_configured_peers":0,"clients":'
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  export MOCK_METRICS_BODY='{"wireguard_configured_peers":0,"clients":[]}' MOCK_METRICS_STATUS=503
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 1

  export WG_METRICS_URL=https://different-vpn.test/metrics/json MOCK_METRICS_STATUS=200
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  jq -se 'length == 3' "$MOCK_DIR/metrics.calls" >/dev/null
}
test_metrics_http_requires_opt_in() {
  export WG_METRICS_URL=http://vpn.test/metrics/json
  export WG_METRICS_TOKEN_FILE="$MOCK_DIR/metrics-token"
  printf 'test-metrics-token\n' > "$WG_METRICS_TOKEN_FILE"
  export MOCK_METRICS_BODY='{"wireguard_configured_peers":0,"clients":[]}'
  check_fails --once
  [[ ! -e $MOCK_DIR/metrics.calls ]] || fail 'HTTP metrics request was sent without opt-in'

  export WG_METRICS_ALLOW_HTTP=true
  check_ok --once
  assert_json '(.peers | length) == 0 and .last_success > 0'
  [[ ! -e $MOCK_DIR/docker.calls ]] || fail 'Metrics mode accessed Docker'
  jq -se 'length == 1 and (.[0] | index("http://vpn.test/metrics/json") != null)' "$MOCK_DIR/metrics.calls" >/dev/null
  assert_calls 0
}
test_missing_credentials() {
  active_peer
  unset PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY
  check_fails --once
  assert_calls 0
  [[ ! -f "$STATE_FILE" ]] || fail 'Missing credentials should not consume observed transitions'
}
test_dry_run() {
  active_peer
  export DRY_RUN=true
  unset PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY
  check_ok --once
  assert_json '.peers["'"$PEER"'"].active and (.pending | length) == 0'
  assert_calls 0
}
test_dry_run_preserves_pending() {
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  jq '.pending' "$STATE_FILE" > "$MOCK_DIR/pending.before"
  export DRY_RUN=true
  : > "$MOCK_DIR/handshakes"
  check_ok --once
  jq '.pending' "$STATE_FILE" > "$MOCK_DIR/pending.after"
  cmp "$MOCK_DIR/pending.before" "$MOCK_DIR/pending.after"
  assert_calls 1
}
test_http_timeouts() {
  active_peer; check_ok --once
  jq -e '.[0] | index("--connect-timeout") != null and index("--max-time") != null' -s "$MOCK_DIR/curl.calls" >/dev/null
}
test_storage_failure() {
  active_peer
  mkdir "$MOCK_DIR/not-a-directory"
  printf 'file\n' > "$MOCK_DIR/not-a-directory/file"
  export STATE_FILE="$MOCK_DIR/not-a-directory/file/state"
  check_fails --once
  assert_calls 0
}
test_corrupt_state() {
  active_peer
  printf '{"version":1,"peers":' > "$STATE_FILE"
  cp "$STATE_FILE" "$MOCK_DIR/before"
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 0
}
test_invalid_pending_counters() {
  active_peer
  export MOCK_HTTP_STATUS=503 MOCK_HTTP_BODY='{"status":0}'
  check_fails --once
  cp "$STATE_FILE" "$MOCK_DIR/valid-state"
  for invalid_attempts in -1 0.5; do
    jq --argjson attempts "$invalid_attempts" '.pending[0].attempts = $attempts' "$MOCK_DIR/valid-state" > "$STATE_FILE"
    cp "$STATE_FILE" "$MOCK_DIR/before"
    check_fails --once
    cmp "$STATE_FILE" "$MOCK_DIR/before"
    assert_calls 1
  done
}
test_multiple_state_documents() {
  active_peer; check_ok --once
  cat "$STATE_FILE" "$STATE_FILE" > "$MOCK_DIR/duplicate-documents"
  mv "$MOCK_DIR/duplicate-documents" "$STATE_FILE"
  cp "$STATE_FILE" "$MOCK_DIR/before"
  check_fails --once
  cmp "$STATE_FILE" "$MOCK_DIR/before"
  assert_calls 1
}
test_invalid_settings() {
  active_peer
  export POLL_INTERVAL=not-a-number
  check_fails --once
  assert_calls 0
}
test_healthcheck() {
  check_fails --healthcheck
  active_peer; check_ok --once
  check_ok --healthcheck
  jq '.last_success = 1' "$STATE_FILE" > "$MOCK_DIR/stale.json"
  mv "$MOCK_DIR/stale.json" "$STATE_FILE"
  check_fails --healthcheck
}
test_lock_contention() {
  if [[ $HAS_FLOCK != true ]]; then printf '  SKIP kernel locking unavailable on this host\n'; return 77; fi
  unset LOCK_FILE
  active_peer
  (
    flock -x 9
    printf 'ready\n' > "$MOCK_DIR/lock.ready"
    sleep 5
  ) 9> "${STATE_FILE}.lock" &
  local holder=$!
  for ((attempt=0; attempt<50; attempt++)); do [[ ! -f "$MOCK_DIR/lock.ready" ]] || break; sleep 0.02; done
  check_fails --once
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_calls 0
}
test_watch_shutdown() {
  active_peer
  POLL_INTERVAL=60 bash "$ROOT/wg-easy-sentinel.sh" --watch > "$MOCK_DIR/stdout" 2> "$MOCK_DIR/stderr" &
  local watcher=$! ready=false stopped=false
  for ((attempt=0; attempt<100; attempt++)); do
    if [[ -s "$STATE_FILE" ]]; then ready=true; break; fi
    if ! kill -0 "$watcher" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if [[ $ready != true ]]; then
    kill "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true
    cat "$MOCK_DIR/stderr" >&2
    fail 'Watch mode did not perform its first check promptly'
    return 1
  fi
  kill -TERM "$watcher"
  for ((attempt=0; attempt<50; attempt++)); do
    if ! kill -0 "$watcher" 2>/dev/null; then stopped=true; break; fi
    sleep 0.1
  done
  if [[ $stopped != true ]]; then kill -KILL "$watcher" 2>/dev/null || true; fi
  wait "$watcher" 2>/dev/null || true
  [[ $stopped == true ]] || fail 'SIGTERM did not interrupt the 60-second polling wait'
}
test_watch_secret_files() {
  unset PUSHOVER_APP_TOKEN PUSHOVER_USER_KEY
  export PUSHOVER_APP_TOKEN_FILE="$MOCK_DIR/app-secret" PUSHOVER_USER_KEY_FILE="$MOCK_DIR/user-secret"
  printf 'test-app-token\n' > "$PUSHOVER_APP_TOKEN_FILE"
  printf 'test-user-key\n' > "$PUSHOVER_USER_KEY_FILE"
  test_watch_shutdown
}

tests=(first_connection empty_snapshot failed_snapshot delivery_during_observer_failure malformed_snapshot duplicate_handshakes large_snapshot
  retry_survives_restart
  bad_success_body non_json_response network_failure authentication_failure quota_backoff per_peer_ordering unique_transition_ids
  legacy_migration missing_names small_clock_skew invalid_future_timestamp secret_files missing_credentials
  metrics_snapshot metrics_http_requires_opt_in
  dry_run dry_run_preserves_pending http_timeouts storage_failure corrupt_state invalid_pending_counters multiple_state_documents
  invalid_settings healthcheck lock_contention watch_shutdown watch_secret_files)
if (($#)); then tests=("$@"); fi
export ROOT TEST_ROOT HAS_FLOCK PEER
export -f fail assert_json assert_calls active_peer run_monitor check_ok check_fails make_due test_watch_shutdown
for name in "${tests[@]}"; do export -f "test_$name"; done
passed=0 skipped=0 failed=0
for name in "${tests[@]}"; do
  printf 'TEST %s\n' "$name"
  mkdir "$TEST_ROOT/$name"
  # Run each case in its own Bash process so errexit stays active inside test functions.
  if bash -euo pipefail -c '
    unset PUSHOVER_APP_TOKEN_FILE PUSHOVER_USER_KEY_FILE WG_METRICS_URL WG_METRICS_TOKEN_FILE WG_METRICS_ALLOW_HTTP
    unset MOCK_DOCKER_FAIL MOCK_HTTP_STATUS MOCK_HTTP_BODY MOCK_QUOTA_RESET MOCK_CURL_EXIT MOCK_NOW MOCK_METRICS_BODY MOCK_METRICS_STATUS
    export MOCK_DIR="$TEST_ROOT/$2" STATE_FILE="$TEST_ROOT/$2/state" LOCK_FILE="$TEST_ROOT/$2/lock"
    : > "$MOCK_DIR/handshakes"
    printf "# Client: Test Peer (test-id)\n[Peer]\nPublicKey = %s\n" "$PEER" > "$MOCK_DIR/config"
    "test_$2"
  ' _ unused "$name"; then
    passed=$((passed + 1))
  else
    test_status=$?
    if [[ $test_status -eq 77 ]]; then
      skipped=$((skipped + 1))
    else
      failed=$((failed + 1))
      printf 'FAIL %s\n' "$name" >&2
    fi
  fi
done
printf '\n%s passed; %s skipped; %s failed\n' "$passed" "$skipped" "$failed"
[[ $failed -eq 0 ]]
