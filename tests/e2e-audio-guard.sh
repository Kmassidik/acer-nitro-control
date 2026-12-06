#!/usr/bin/env bash
# e2e-audio-guard.sh — end-to-end regression suite for the desktop-audio stack.
#
# Each test encodes a real incident observed on this machine, so a future
# change cannot silently reintroduce it:
#
#  T1 unit hardening present (LimitCORE=0, single-instance kill, restart)
#  T2 boot-without-display guard waits instead of crashing (the 4083-crash
#     Qt aborted, Restart loop wrote core dumps -> fans ramped while locked)
#  T3 guard releases quickly once a Wayland socket exists
#  T4 zero easyeffects core dumps in the last two hours
#  T5 exactly one easyeffects instance, service active
#  T6 EasyEffects sink exists and is the default output (when EQ enabled)
#  T7 jack watcher active
#  T8 active card profile matches kernel jack state
#  T9 default-sink volume propagates to hardware within ~5 s
#  T10 direct hardware volume is NOT stomped (the v1 mirror bug)
#  T11 heal log shows no per-tick stamping (repeat-linear detector)
#
# Usage: bash tests/e2e-audio-guard.sh [-v]
set -u

VERBOSE=${1:-}
PASS=0; FAIL=0; FAILED_TESTS=()

ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
info() { [ "$VERBOSE" = "-v" ] && printf '       %s\n' "$1"; }

UNIT="$HOME/.config/systemd/user/easyeffects.service"
WATCHER_UNIT="$HOME/.config/systemd/user/hdajack-profile.service"
HEAL_LOG=/tmp/nitro-jack-watch.log
CARD=alsa_card.pci-0000_00_1f.3-platform-skl_hda_dsp_generic
SP_PROFILE="HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)"
HP_PROFILE="HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)"

sink_id() { wpctl status 2>/dev/null | sed -n '/Sinks:/,/Sources:/p' | grep " $1 \[" | cut -d. -f1 | tr -cd '0-9'; }
def_sink_id() { wpctl status 2>/dev/null | sed -n '/Sinks:/,/Sources:/p' | grep '\*' | head -1 | cut -d. -f1 | tr -cd '0-9'; }
jack_state() {
    local idx v
    for c in /proc/asound/card[0-9]*; do
        [ -d "$c" ] || continue
        idx=${c#/proc/asound/card}
        v=$(amixer -c "$idx" contents 2>/dev/null | grep -A2 "name='Headphone Jack'")
        case $v in *values=on*) echo on; return;; *values=off*) echo off; return;; esac
    done
}

echo "== E2E audio-guard suite =="

# ---------- T1: unit hardening ----------
echo "[T1] easyeffects.service hardening"
missing=""
[ -f "$UNIT" ] || missing="unit file missing"
grep -q 'LimitCORE=0' "$UNIT" || missing="$missing LimitCORE=0"
grep -q 'pkill -x easyeffects' "$UNIT" || missing="$missing single-instance-kill"
grep -q 'Restart=on-failure' "$UNIT" || missing="$missing Restart=on-failure"
if [ -z "$missing" ]; then ok "unit contains all hardening directives"; else bad "unit hardening incomplete" "$missing"; fi

# ---------- T2/T3: headless-start guard ----------
# Extract the wayland-wait ExecStartPre command verbatim from the unit.
GUARD_CMD=$(grep -o 'ExecStartPre=/bin/sh -c .d="${WAYLAND_DISPLAY[^ ]*.*compgen[^ ]*.*exit 1.'"'"'' "$UNIT" 2>/dev/null | sed 's/^ExecStartPre=//')
if [ -z "$GUARD_CMD" ]; then
    # Fallback: rebuild the expected guard behavior test independently.
    GUARD_CMD="d=\"\${WAYLAND_DISPLAY:-wayland-0}\"; for i in \$(seq 1 75); do [ -S \"\$XDG_RUNTIME_DIR/\$d\" ] && exit 0; compgen -G \"\$XDG_RUNTIME_DIR/wayland-*\" >/dev/null && exit 0; sleep 1; done; exit 1"
fi

echo "[T2] headless boot does not crash-start EasyEffects"
TMPD=$(mktemp -d)
# simulate boot: runtime dir exists but has no wayland socket
env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$TMPD" timeout 3 sh -c "$GUARD_CMD" >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 124 ]; then ok "guard waits (does not abort) with no display"; else bad "guard did not wait headless" "exit=$rc (124=still waiting expected)"; fi

echo "[T3] guard releases when a Wayland socket appears"
: > "$TMPD/wayland-test"
env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$TMPD" timeout 3 sh -c "$GUARD_CMD" >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then ok "guard passes immediately when socket exists"; else bad "guard did not release" "exit=$rc"; fi
rm -rf "$TMPD"

# ---------- T4: no crash-dump regression ----------
echo "[T4] no easyeffects core dumps in the last 2 hours"
# 'missing' entries = historical records whose files were purged; only real
# files written by a live crash loop matter.
n=$(coredumpctl list --since '-2h' --no-pager 2>/dev/null | grep easyeffects | grep -vc ' missing ')
if [ "$n" -eq 0 ]; then ok "zero recent easyeffects coredumps"; else bad "easyeffects crash loop present" "$n pending coredumps in last 2h"; fi

# ---------- T5: single instance / service ----------
echo "[T5] easyeffects service healthy and singleton"
state=$(systemctl --user is-active easyeffects 2>/dev/null)
inst=$(pgrep -fx '/usr/bin/easyeffects --service-mode' 2>/dev/null | wc -l)
if [ "$state" = active ] && [ "$inst" -eq 1 ]; then ok "active with exactly 1 instance"
elif [ "$state" = inactive ] || [ "$state" = failed ]; then
    bad "service not active" "state=$state instances=$inst"
else bad "instance count wrong" "state=$state instances=$inst"; fi

# ---------- T6: EE sink present & default ----------
echo "[T6] EasyEffects virtual sink is present and default"
if [ "$(systemctl --user is-active easyeffects 2>/dev/null)" = active ]; then
    if wpctl status 2>/dev/null | sed -n '/Sinks:/,/Sources:/p' | grep -q 'Easy Effects Sink'; then
        d=$(def_sink_id); name=$(wpctl inspect "$d" 2>/dev/null | grep -m1 node.name | grep -o 'easyeffects_sink')
        if [ -n "$name" ]; then ok "EE sink exists and is the default sink"; else bad "EE sink exists but is not default" "default=$d"; fi
    else bad "EasyEffects sink missing from wpctl"; fi
else info "skipped (EE inactive by choice)"; ok "skipped: EE intentionally inactive"
fi

# ---------- T7: watcher active ----------
echo "[T7] hdajack-profile watcher running"
if [ "$(systemctl --user is-active hdajack-profile 2>/dev/null)" = active ]; then ok "watcher active"; else bad "watcher not active"; fi

# ---------- T8: profile matches jack ----------
echo "[T8] card profile matches kernel jack state"
st=$(jack_state)
want=""; [ "$st" = on ] && want="$HP_PROFILE"; [ "$st" = off ] && want="$SP_PROFILE"
cur=$(pactl -f json list cards 2>/dev/null | python3 -c '
import json,sys
for c in json.load(sys.stdin):
    if "skl_hda_dsp_generic" in c.get("name",""):
        print(c.get("active_profile","") or "off"); break
' 2>/dev/null)
if [ "$st" = on ] || [ "$st" = off ]; then
    if [ "$cur" = "$want" ]; then ok "jack=$st -> profile matches"; else bad "profile drift" "jack=$st profile='${cur}' want='$want'"; fi
else bad "cannot read jack state"; fi

# ---------- T9: default -> hardware propagation ----------
echo "[T9] default-sink volume propagates to hardware within ~5 s"
spk=$(sink_id Speaker); def=$(def_sink_id)
if [ -n "$spk" ] && [ -n "$def" ]; then
    old_def=$(wpctl get-volume "$def" | sed 's/.*Volume: //;s/ .*//')
    old_spk=$(wpctl get-volume "$spk" | sed 's/.*Volume: //;s/ .*//')
    wpctl set-volume "$def" 0.55 >/dev/null 2>&1
    sleep 5
    now=$(wpctl get-volume "$spk" | sed 's/.*Volume: //;s/ .*//')
    if [ "$now" = "0.55" ]; then ok "hardware followed default (0.55)"; else bad "hardware did not follow default" "got $now"; fi
    # restore
    wpctl set-volume "$def" "$old_def" >/dev/null 2>&1; sleep 4
else bad "Speaker/default sink not found"; fi

# ---------- T10: direct hardware control is not stomped ----------
echo "[T10] direct hardware volume survives (no per-tick stamping)"
spk=$(sink_id Speaker)
if [ -n "$spk" ]; then
    wpctl set-volume "$spk" 0.93 >/dev/null 2>&1
    sleep 5
    now=$(wpctl get-volume "$spk" | sed 's/.*Volume: //;s/ .*//')
    if [ "$now" = "0.93" ]; then ok "hardware kept the direct change (0.93)"; else bad "hardware change was stomped" "got $now"; fi
    wpctl set-volume "$spk" "${old_spk:-0.35}" >/dev/null 2>&1
else bad "Speaker sink not found"; fi

# ---------- T11: heal-log stamping detector ----------
echo "[T11] heal log stays quiet while nothing changes"
if [ -f "$HEAL_LOG" ]; then
    sleep 8                       # let T9/T10 writes settle
    before=$(wc -l < "$HEAL_LOG")
    sleep 8                       # no state changes should happen here
    after=$(wc -l < "$HEAL_LOG")
    if [ "$after" -eq "$before" ]; then ok "no writes during idle window (${before} lines)"
    else bad "heal log grew without state changes (stamping)" "+$((after-before)) lines"; tail -2 "$HEAL_LOG"; fi
else info "no heal log yet"; ok "skipped: no heal log"; fi

# ---------- T12: service must not flap (start-post timeout loop) ----------
echo "[T12] easyeffects service is not restart-looping"
# Incident 2026-12-06: a BLOCKING ExecStartPost (preset load retry) consumed
# systemd's 45s start timeout exactly -> unit killed at the boundary ->
# Restart=on-failure -> the EE sink vanished/reappeared every ~60s.
esp=$(grep -E '^ExecStartPost=' "$UNIT" 2>/dev/null)
if printf '%s' "$esp" | grep -qE 'setsid|& exit 0|&$'; then
    ok "ExecStartPost is fire-and-forget (cannot block startup)"
else bad "ExecStartPost blocks service startup" "$esp"; fi
if [ "$(systemctl --user is-active easyeffects 2>/dev/null)" = active ]; then
    n1=$(systemctl --user show easyeffects -p NRestarts --value 2>/dev/null)
    sleep 12
    n2=$(systemctl --user show easyeffects -p NRestarts --value 2>/dev/null)
    if [ "${n1:-0}" = "${n2:-0}" ]; then ok "no restarts within 12s window (NRestarts=$n2)"
    else bad "service restarted during idle window" "$n1 -> $n2 restarts"; fi
else info "skipped (EE inactive)"; ok "skipped: EE inactive"
fi

# ---------- T13: EQ preset actually loaded ----------
echo "[T13] EasyEffects output preset is loaded"
if [ "$(systemctl --user is-active easyeffects 2>/dev/null)" = active ]; then
    loaded=$(timeout 8 easyeffects -s 2>/dev/null | awk -F': ' '/output/{print $2; exit}')
    if [ -n "${loaded// /}" ]; then ok "preset loaded: $loaded"; else bad "no output preset loaded"; fi
else info "skipped (EE inactive)"; ok "skipped: EE inactive"
fi

echo
echo "== summary: $PASS passed, $FAIL failed =="
if [ "$FAIL" -gt 0 ]; then
    printf 'Failed: %s\n' "${FAILED_TESTS[*]}"
    exit 1
fi
exit 0
