#!/usr/bin/env bash
# Runs the built tool against a server that speaks the engine's real protocol.
# Usage: test/integration.sh <path to the woofx3 binary>
set -euo pipefail

woofx3=$(realpath "$1")
fake_engine=$(cd "$(dirname "${BASH_SOURCE[0]}")/fake-engine" && pwd)
work=$(mktemp -d)
server_pid=""
login_pid=""

cleanup() {
  if [[ -n "$login_pid" ]]; then
    kill "$login_pid" 2>/dev/null || true
  fi
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -r "$work"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  echo "--- stdout" >&2
  cat "$work/stdout" >&2
  echo "--- stderr" >&2
  cat "$work/stderr" >&2
  exit 1
}

# run <expected exit code> <arguments...>, with standard input passed through.
run() {
  local expected=$1
  local actual=0
  shift
  "$woofx3" "$@" >"$work/stdout" 2>"$work/stderr" || actual=$?
  if [[ "$actual" != "$expected" ]]; then
    fail "'woofx3 $1 ${2:-}' exited with $actual, expected $expected"
  fi
  if grep -qF "$client_secret" "$work/stdout" "$work/stderr"; then
    fail "'woofx3 $1 ${2:-}' printed the client secret"
  fi
  echo "ok: woofx3 $1 ${2:-}"
}

stdout_is() {
  [[ "$(cat "$work/stdout")" == "$1" ]] || fail "expected this on stdout: $1"
}

stdout_has() {
  grep -qF -- "$1" "$work/stdout" || fail "expected on stdout: $1"
}

stderr_has() {
  grep -qF -- "$1" "$work/stderr" || fail "expected on stderr: $1"
}

# start_login <arguments...> runs a device sign-in in the background and leaves
# its code in $code. The caller sets $login_pid back when it has ended.
start_login() {
  "$woofx3" auth login --device --engine-url "$url" "$@" >"$work/login" 2>&1 </dev/null &
  login_pid=$!
  for _ in $(seq 100); do
    code=$(sed -n 's/^Your sign-in code is //p' "$work/login")
    [[ -n "$code" ]] && return
    sleep 0.1
  done
  cat "$work/login" >&2
  echo "FAIL: the sign-in showed no code" >&2
  exit 1
}

# end_login <expected exit code> <expected text>
end_login() {
  local actual=0
  wait "$login_pid" || actual=$?
  login_pid=""
  cp "$work/login" "$work/stderr"
  : >"$work/stdout"
  [[ "$actual" == "$1" ]] || fail "the device sign-in exited with $actual, expected $1"
  stderr_has "$2"
  echo "ok: woofx3 auth login --device ends with $1"
}

fixture() {
  (cd "$fake_engine" && bun -e "process.stdout.write(require('./fixtures').$1)")
}

(cd "$fake_engine" && bun install --frozen-lockfile --silent)
api_key=$(fixture API_KEY)
client_id=$(fixture CLIENT_ID)
client_secret=$(fixture CLIENT_SECRET)
registration_token=$(fixture REGISTRATION_TOKEN)

bun "$fake_engine/server.ts" >"$work/url" &
server_pid=$!
for _ in $(seq 100); do
  [[ -s "$work/url" ]] && break
  kill -0 "$server_pid" || { echo "FAIL: the fake engine stopped" >&2; exit 1; }
  sleep 0.1
done
url=$(cat "$work/url")
[[ -n "$url" ]] || { echo "FAIL: the fake engine did not start" >&2; exit 1; }

export WOOFX3_CONFIG_DIR="$work/config"
unset WOOFX3_CONTEXT WOOFX3_ENGINE_URL WOOFX3_API_KEY

run 0 --version </dev/null
run 0 engine ping --engine-url "$url" </dev/null
stdout_has "ok"

run 0 auth login --engine-url "$url" --key-stdin <<<"$api_key"
stderr_has "signed in to $url"
[[ "$(stat -c %a "$WOOFX3_CONFIG_DIR/credentials.json")" == 600 ]] || fail "credentials.json is not private"
[[ "$(stat -c %a "$WOOFX3_CONFIG_DIR")" == 700 ]] || fail "the config directory is not private"

run 0 auth status </dev/null
stdout_has "v0.0.0-fake"
stdout_has "accepted"

run 0 engine info --output json </dev/null
stdout_has '"version": "v0.0.0-fake"'
run 0 engine capabilities </dev/null
stdout_is $'CAPABILITY\nalerts.replay\nclients.apiKeys'

nested='[
  [],
  [
    1,
    [
      "date",
      0
    ]
  ],
  {
    "list": [
      [
        []
      ]
    ],
    "nothing": null
  }
]'
run 0 call echo "[$nested]" </dev/null
stdout_is "$nested"

run 0 call echo </dev/null
stdout_is "null"

run 0 call specialValues </dev/null
stdout_is '{
  "missing": null,
  "date": "1970-01-01T00:00:00.000Z",
  "big": "-7",
  "bytes": "aGk=",
  "infinite": "Infinity",
  "list": [
    [],
    [
      null
    ]
  ]
}'

run 1 call fail </dev/null
stderr_has "the engine reported Error: this method always fails"
run 1 call noSuchMethod </dev/null
stderr_has "does not support 'noSuchMethod'"
run 1 engine ping --engine-url "$url/elsewhere" </dev/null
stderr_has "HTTP 404"

run 1 auth login --context other --engine-url "$url" --client-id "$client_id" --client-secret-stdin <<<"wrong"
stderr_has "the engine refused the credential: Invalid client credentials"
run 0 auth login --context other --engine-url "$url" --client-id "$client_id" --client-secret-stdin <<<"$client_secret"

run 1 auth login --context third --engine-url "$url" --registration-token-stdin <<<"wrong"
stderr_has "The registration token does not match this engine's."
run 0 auth login --context third --engine-url "$url" --registration-token-stdin <<<"$registration_token"

WOOFX3_CONFIG_DIR=/nonexistent WOOFX3_ENGINE_URL=$url WOOFX3_API_KEY=$api_key run 0 engine info </dev/null

chmod 644 "$WOOFX3_CONFIG_DIR/credentials.json"
run 1 engine info </dev/null
stderr_has "chmod 600"
chmod 600 "$WOOFX3_CONFIG_DIR/credentials.json"

run 0 keys create --name deck --scope stream:read </dev/null
stderr_has "will not be shown again"
deck_key=$(awk '$1 == "apiKey" { print $2 }' "$work/stdout")
deck_id=$(awk '$1 == "clientId" { print $2 }' "$work/stdout")
run 0 keys list </dev/null
stdout_has "$deck_id"
if grep -qF "$deck_key" "$work/stdout"; then
  fail "'woofx3 keys list' printed the key"
fi

run 0 auth login --context deck --engine-url "$url" --key-stdin <<<"$deck_key"
run 0 stream status --context deck </dev/null
stdout_has "viewerCount  7"
run 1 alerts skip --context deck </dev/null
stderr_has "the API key does not allow this: skipCurrentAlert requires the scope stream:control;"
run 1 keys revoke "$deck_id" </dev/null
stderr_has "add --yes"
run 0 keys revoke "$deck_id" --yes </dev/null
run 1 keys revoke "$deck_id" --yes </dev/null
run 1 stream status --context deck </dev/null
stderr_has "the engine refused the credential"

run 0 pairing list </dev/null
stdout_has "https://app.example.com"
run 0 pairing approve BCDF-GHJK --yes </dev/null
stderr_has "approved 'Chrome on Windows'"
run 1 pairing deny BCDF-GHJK </dev/null
stderr_has "nothing is waiting with that code"

start_login --context terminal --scope stream:read
run 0 pairing list </dev/null
stdout_has "device"
run 0 pairing approve "$code" --yes </dev/null
stderr_has "SCOPES       stream:read"
end_login 0 "signed in to $url as context 'terminal'"
terminal_secret=$(grep -o '"[0-9a-f]\{64\}"' "$WOOFX3_CONFIG_DIR/credentials.json" | grep -vF "$client_secret" | tail -1 | tr -d '"')
[[ -n "$terminal_secret" ]] || fail "the device sign-in saved no key"
if grep -qF "$terminal_secret" "$work/login"; then
  fail "the device sign-in printed its key"
fi
run 0 stream status --context terminal </dev/null
run 1 alerts skip --context terminal </dev/null
stderr_has "requires the scope stream:control;"
run 0 keys list </dev/null
run 0 keys revoke "$(awk '/woofx3 CLI/ { print $1 }' "$work/stdout")" --yes </dev/null

start_login --context turned-away
run 0 pairing deny "$code" </dev/null
end_login 1 "the sign-in was turned away"

start_login --context stopped --all-scopes
kill -INT "$login_pid"
end_login 130 "canceled"
run 1 pairing approve "$code" --yes </dev/null
stderr_has "nothing is waiting with that code"

run 0 modules list </dev/null
stdout_has "deck"
printf 'PK' >"$work/deck.zip"
run 0 modules install --file "$work/deck.zip" --output json </dev/null
stdout_has "deck.zip holds 2 bytes"
run 0 modules uninstall Deck --yes </dev/null

run 0 workflows list </dev/null
stdout_has "workflow-1  Hello"
run 0 workflows disable workflow-1 </dev/null
run 0 workflows run Hello --payload '{"list": [1]}' --output json </dev/null
stdout_has '"status": "started"'
run 0 workflows runs </dev/null
stdout_has "completed"

run 0 stream session session-1 </dev/null
stdout_has "peakViewers     9"
run 0 stream events </dev/null
stdout_has 'follow.received  twitch  {"userName":"friend"}'
# timeout reports 124 for a command it had to interrupt.
run_followed=0
timeout --signal=INT 2 "$woofx3" stream events --follow >"$work/stdout" 2>"$work/stderr" || run_followed=$?
[[ "$run_followed" == 124 ]] || fail "'stream events --follow' ended by itself with $run_followed"
[[ "$(grep -c "follow.received" "$work/stdout")" == 1 ]] || fail "expected the event once"
[[ ! -s "$work/stderr" ]] || fail "expected nothing on stderr"

run 0 alerts list </dev/null
stdout_has 'follow.received  -      {"userName":"friend"}'
run 0 alerts queue </dev/null
stdout_has "waiting  alert-2"
run 1 alerts replay alert-9 </dev/null
stderr_has "no such alert"
run 0 chat send "hello" </dev/null
run 0 chat shoutout @friend </dev/null

run 0 config export --file "$work/backup.json" </dev/null
run 0 config import "$work/backup.json" --preview </dev/null
stdout_has "vip   create"
run 0 config import "$work/backup.json" --yes </dev/null
stdout_has "created"

run 0 logs files </dev/null
stdout_has "api_20261231_1200.log"
run 0 logs query --level info </dev/null
stdout_has "ready"

run 1 tui </dev/null
stderr_has "needs a terminal"
bun "$fake_engine/tui.ts" "$woofx3"

token_file="$work/data/secrets/registration-token"
mkdir -p "$(dirname "$token_file")"
(umask 077 && echo "first-token" >"$token_file")
WOOFX3_DATA_DIR="$work" run 0 engine token show </dev/null
stdout_is "first-token"
stderr_has "token file: "
run 1 engine token rotate --file "$token_file" </dev/null
stderr_has "add --yes"
run 0 engine token rotate --file "$token_file" --yes </dev/null
rotated=$(cat "$work/stdout")
[[ ${#rotated} == 43 && $(wc -c <"$token_file") == 44 ]] || fail "expected a new token of 43 characters"
run 0 engine token show --file "$token_file" </dev/null
stdout_is "$rotated"
[[ $(stat -c %a "$token_file" 2>/dev/null || stat -f %Lp "$token_file") == 600 ]] || fail "the token file is not private"

run 0 auth logout </dev/null
run 1 engine info </dev/null
stderr_has "not signed in"
run 2 engine nope </dev/null
stderr_has "unknown command 'engine nope'"

echo "PASS"
