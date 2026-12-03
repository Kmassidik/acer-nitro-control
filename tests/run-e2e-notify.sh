#!/usr/bin/env bash
# run-e2e-notify.sh — boot/daily regression runner.
# Runs the audio-guard E2E suite; on failure raises a desktop notification
# (and logs still go to the journal under the unit's tag).
set -u
SUITE="${HOME}/Desktop/nitro-control/tests/e2e-audio-guard.sh"
LOG=/tmp/nitro-e2e-last.log

if [ ! -x "$SUITE" ]; then
    echo "suite missing: $SUITE" >&2
    notify-send -u critical "Audio guard test: suite missing" "$SUITE" 2>/dev/null
    exit 1
fi

if bash "$SUITE" >"$LOG" 2>&1; then
    echo "e2e OK"
    exit 0
fi

fails=$(grep -E '^Failed:' "$LOG" | head -1)
summary=$(grep -E '^== summary' "$LOG" | head -1)
notify-send -u critical "Desktop audio guard regressions" \
    "${summary:-suite failed}${fails:+ — $fails}" 2>/dev/null
cat "$LOG" >&2
exit 1
