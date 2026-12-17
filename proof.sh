#!/usr/bin/env bash
set -euo pipefail

side=${PROOF_SIDE:?PROOF_SIDE must be base or candidate}
room='!FakeRoomAbCdEfGhIjKlMnOpQrStUvWxYz12345:matrix.org'
recipient='@syntheticmixedcaseuser:example.invalid'
message='synthetic case-normalization probe'

run_send() {
  local channel=$1
  local output status
  set +e
  output=$(pnpm openclaw message send --json -m "$message" --channel "$channel" --target "$recipient" 2>&1)
  status=$?
  set -e
  printf '%s\n' "$output"
  if [ "$status" -eq 0 ]; then
    echo 'Expected channel validation to stop before sending.' >&2
    return 1
  fi
}

case "$side" in
  base)
    output=$(run_send "$room")
    printf '%s\n' "$output"
    printf '%s' "$output" | grep -F 'Unknown channel "!fakeroomabcdefghijklmnopqrstuvwxyz12345:matrix.org"' >/dev/null
    ;;
  candidate)
    output=$(run_send "$room")
    printf '%s\n' "$output"
    printf '%s' "$output" | grep -F 'A Matrix room ID or alias was passed as the channel.' >/dev/null
    printf '%s' "$output" | grep -F 'Set channel to "matrix" and pass the exact-case value in the target field' >/dev/null
    if printf '%s' "$output" | grep -F 'Unknown channel' >/dev/null; then
      echo 'Matrix target input still used the generic unknown-channel diagnostic.' >&2
      exit 1
    fi
    ;;
  *)
    echo 'PROOF_SIDE must be base or candidate.' >&2
    exit 2
    ;;
esac

control=$(run_send 'not-installed')
printf '%s\n' "$control"
printf '%s' "$control" | grep -F 'Unknown channel "not-installed"' >/dev/null

echo "PASS: $side Matrix channel diagnostic; unchanged unknown-channel control"
