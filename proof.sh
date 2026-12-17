#!/usr/bin/env bash
set -euo pipefail

side=${PROOF_SIDE:?PROOF_SIDE must be base or candidate}
room='!FakeRoomAbCdEfGhIjKlMnOpQrStUvWxYz12345:matrix.org'
recipient='@syntheticmixedcaseuser:example.invalid'
message='synthetic case-normalization probe'
state_dir=$(mktemp -d)
trap 'rm -rf "$state_dir"' EXIT
printf '{"channels":{"entries":{}}}\n' > "$state_dir/openclaw.json"

run_failure() {
  local output status
  set +e
  output=$("$@" 2>&1)
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    printf 'Expected command to fail before transport or channel mutation.\n' >&2
    return 1
  fi
  printf '%s\n' "$output"
}

message_output=$(run_failure env \
  OPENCLAW_STATE_DIR="$state_dir" \
  OPENCLAW_CONFIG_PATH="$state_dir/openclaw.json" \
  pnpm openclaw message send --json -m "$message" --channel "$room" --target "$recipient")
remove_output=$(run_failure env \
  OPENCLAW_STATE_DIR="$state_dir" \
  OPENCLAW_CONFIG_PATH="$state_dir/openclaw.json" \
  pnpm openclaw channels remove --channel "$room" --delete)
control_output=$(run_failure env \
  OPENCLAW_STATE_DIR="$state_dir" \
  OPENCLAW_CONFIG_PATH="$state_dir/openclaw.json" \
  pnpm openclaw message send --json -m "$message" --channel not-installed --target "$recipient")

printf '%s\n' '--- message send ---' "$message_output" '--- channels remove ---' "$remove_output" '--- ordinary unknown channel ---' "$control_output"

case "$side" in
  base)
    grep -F 'Unknown channel "!fakeroomabcdefghijklmnopqrstuvwxyz12345:matrix.org"' <<< "$message_output" >/dev/null
    grep -F "Unknown channel \"$room\"" <<< "$remove_output" >/dev/null
    if grep -F 'openclaw message send --channel matrix --target <id>' <<< "$message_output$remove_output" >/dev/null; then
      echo 'The base unexpectedly contains the candidate message-send guidance.' >&2
      exit 1
    fi
    ;;
  candidate)
    for output in "$message_output" "$remove_output"; do
      grep -F 'To send a message, set channel to "matrix" and pass the exact-case value as the target' <<< "$output" >/dev/null
      grep -F 'openclaw message send --channel matrix --target <id>' <<< "$output" >/dev/null
    done
    pnpm tsgo:core
    ;;
  *)
    echo 'PROOF_SIDE must be base or candidate.' >&2
    exit 2
    ;;
esac

grep -F 'Unknown channel "not-installed"' <<< "$control_output" >/dev/null
if grep -F 'openclaw message send' <<< "$control_output" >/dev/null; then
  echo 'Ordinary unknown channels must keep their existing diagnostic.' >&2
  exit 1
fi

echo "PASS: $side message guidance, channel-management guidance, and ordinary unknown-channel control"
