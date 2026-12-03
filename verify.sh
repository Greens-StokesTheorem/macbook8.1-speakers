#!/bin/bash
# verify.sh — check the MacBook8,1 (CS4208) speaker fix end to end, PASS/FAIL.
#
#   sudo bash verify.sh          full check (codec register reads need root)
#   sudo bash verify.sh --tone   also plays a QUIET 3 s tone, restoring the
#                                previous volume afterwards
#   bash verify.sh               user-level checks only (sinks/nodes)
#
# Exit status is 0 only if nothing FAILed. SKIP means "could not check here".
set -u

tone=0
for arg in "$@"; do
    case "$arg" in
        --tone) tone=1 ;;
        -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

pass=0 fail=0 skip=0
ok()    { printf '  PASS  %s\n' "$*"; pass=$((pass+1)); }
bad()   { printf '  FAIL  %s\n' "$*"; fail=$((fail+1)); }
skipit(){ printf '  SKIP  %s\n' "$*"; skip=$((skip+1)); }

is_root=0; [[ $EUID -eq 0 ]] && is_root=1

# The desktop user, for the PipeWire checks (works under sudo and bare root).
DUSER="${SUDO_USER:-}"
if [[ -z $DUSER || $DUSER == root ]]; then
    DUSER="$(loginctl list-users --no-legend 2>/dev/null | awk '$1>=1000{print $2; exit}')"
fi
user_uid=""
[[ -n ${DUSER:-} ]] && user_uid="$(id -u "$DUSER" 2>/dev/null || true)"

as_user() {
    if [[ $is_root -eq 1 && -n ${DUSER:-} && -n $user_uid ]]; then
        sudo -u "$DUSER" XDG_RUNTIME_DIR="/run/user/$user_uid" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$user_uid/bus" "$@"
    else
        "$@"
    fi
}

# --- 1. the patched modules -------------------------------------------------
echo "== modules =="
MODINFO="$(command -v modinfo 2>/dev/null || true)"
for c in /usr/sbin/modinfo /sbin/modinfo; do
    [[ -n $MODINFO ]] && break
    [[ -x $c ]] && MODINFO="$c"
done
for m in snd-hda-codec-cs420x snd-hda-codec-generic snd-hda-intel; do
    path="$([[ -n $MODINFO ]] && "$MODINFO" -n "$m" 2>/dev/null || true)"
    if [[ -z $path ]]; then
        bad "$m not found"
    elif [[ $path == */updates/* ]]; then
        ok "$m -> $path"
    else
        bad "$m -> $path (stock module, not the patched one under updates/dkms)"
    fi
done

# --- 2. card and PCM devices ------------------------------------------------
echo
echo "== card / devices =="
codec="$(grep -l "Cirrus Logic CS4208" /proc/asound/card*/codec#0 2>/dev/null | head -1)"
card="$(printf '%s' "$codec" | sed -n 's|.*card\([0-9]*\)/codec#0|\1|p')"
DEV="/dev/snd/hwC${card:-1}D0"
if [[ -n $card ]]; then
    ok "CS4208 codec found on card $card"
else
    bad "CS4208 codec not found (driver not bound?)"
fi
if [[ -e /proc/asound/card${card:-1}/pcm2p ]]; then
    ok "speaker PCM present (pcm2p)"
else
    bad "speaker PCM missing (pcm2p)"
fi
if [[ -e /proc/asound/card${card:-1}/pcm1p ]]; then
    bad "pcm1p exists: the false S/PDIF PCM is back (bug 4 regression)"
else
    ok "no S/PDIF PCM on the card"
fi
mic_state="$(tr -d '[:space:]' < "/proc/asound/card${card:-1}/pcm0c/sub0/status" 2>/dev/null)"
mic_state="${mic_state#state:}"   # "state:closed" -> "closed"; bare "closed" unchanged
if [[ $mic_state == closed ]]; then
    ok "microphone ADC is closed"
else
    bad "pcm0c is '${mic_state:-<unknown>}' — something opened the ADC"
fi

# --- 3. codec registers -----------------------------------------------------
echo
echo "== codec registers =="
HDAVERB="$(command -v hda-verb 2>/dev/null || true)"
for c in /usr/bin/hda-verb /usr/local/bin/hda-verb \
         "$(getent passwd "${DUSER:-root}" | cut -d: -f6)/bin/hda-verb"; do
    [[ -n $HDAVERB ]] && break
    [[ -x $c ]] && HDAVERB="$c"
done
if [[ $is_root -eq 1 && -n $HDAVERB && -e $DEV ]]; then
    readv() { "$HDAVERB" "$DEV" "$1" "$2" 0 2>/dev/null | sed -n 's/.*value = //p'; }
    fmt="$(readv 0x0a 0xa00)"
    cnt="$(readv 0x0a 0xf2d)"
    tdm="$(readv 0x24 0xff0)"
    tag_spk="$(readv 0x0a 0xf06)"
    tag_hp="$(readv 0x02 0xf06)"
    "$HDAVERB" "$DEV" 0x24 0x500 0x1f > /dev/null 2>&1
    pll="$(readv 0x24 0xc00)"

    # hda-verb's hex may be zero-padded, so compare numerically.
    if [[ -n $fmt ]] && (( fmt == 0x4013 )); then
        ok "0x0a STREAM_FORMAT = $fmt (44.1k/16/4ch)"
    else
        bad "0x0a STREAM_FORMAT = ${fmt:-<none>} (want 0x4013)"
    fi
    if [[ -n $cnt ]] && (( cnt == 3 )); then
        ok "0x0a CVT_CHAN_COUNT = $cnt (4 channels)"
    else
        bad "0x0a CVT_CHAN_COUNT = ${cnt:-<none>} (want 0x3 - bug 5 regression)"
    fi
    if [[ -n $tdm ]] && (( tdm == 1 )); then
        ok "0x24 TDM_ENABLE = $tdm"
    else
        bad "0x24 TDM_ENABLE = ${tdm:-<none>} (want 0x1)"
    fi
    if [[ -n $pll ]] && (( pll == 0 )); then
        ok "coef 0x1f = $pll (PLL locked)"
    else
        bad "coef 0x1f = ${pll:-<none>} (want 0x0 - clock latch; try resume_recover.sh)"
    fi
    if [[ -n ${tag_spk:-} && -n ${tag_hp:-} ]] && (( tag_spk != 0 )) && (( tag_spk == tag_hp )); then
        bad "stream tag collision: 0x0a and 0x02 both on tag $tag_spk (bug 4 regression)"
    else
        ok "stream tags distinct (speaker ${tag_spk:-?}, headphone ${tag_hp:-?})"
    fi
else
    skipit "codec register reads need root, hda-verb and $DEV (sudo bash verify.sh)"
fi

# --- 4. PipeWire routing ----------------------------------------------------
echo
echo "== PipeWire =="
if command -v pactl > /dev/null 2>&1 && as_user pactl info > /dev/null 2>&1; then
    def="$(as_user pactl get-default-sink 2>/dev/null)"
    [[ $def == "input.MacBook_Speaker" ]] && ok "default sink = $def" \
        || bad "default sink = ${def:-<none>} (want input.MacBook_Speaker)"
    sinks="$(as_user pactl list short sinks 2>/dev/null)"
    grep -q "MacBook_Speaker_Raw" <<< "$sinks" && ok "MacBook_Speaker_Raw sink exists" \
        || bad "MacBook_Speaker_Raw sink missing"
    grep -q "input.MacBook_Speaker" <<< "$sinks" && ok "EQ sink input.MacBook_Speaker exists" \
        || bad "EQ sink input.MacBook_Speaker missing (filter-chain not loaded?)"
else
    skipit "PipeWire session not reachable as ${DUSER:-<no user>} (run as the desktop user, or with sudo)"
fi

# --- 5. optional quiet tone -------------------------------------------------
if [[ $tone -eq 1 ]]; then
    echo
    echo "== audible test (quiet) =="
    if ! command -v pw-cat > /dev/null 2>&1; then
        skipit "pw-cat not found; cannot play the tone"
    elif ! as_user pactl info > /dev/null 2>&1; then
        skipit "no PipeWire session for the tone"
    else
        wav="$(mktemp /tmp/mb81-tonetest.XXXXXX.wav)"
        python3 - "$wav" <<'PY'
import math, struct, sys, wave
rate, secs, amp = 44100, 3, 0.10   # ~10% amplitude: quiet on purpose
w = wave.open(sys.argv[1], 'w')
w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
w.writeframes(b''.join(struct.pack('<h', int(amp * 32767 * math.sin(2 * math.pi * 440 * i / rate)))
                       for i in range(rate * secs)))
w.close()
PY
        prev="$(as_user pactl get-sink-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null \
                | sed -n 's/.*front-left: *[0-9]* *\/ *\([0-9]*\)%.*/\1/p')"
        as_user pactl set-sink-volume @DEFAULT_AUDIO_SINK@ 8% > /dev/null 2>&1
        echo "  playing 3 s of 440 Hz at 8% volume..."
        as_user pw-cat --playback --target input.MacBook_Speaker "$wav" > /dev/null 2>&1
        as_user pactl set-sink-volume @DEFAULT_AUDIO_SINK@ "${prev:-100}%" > /dev/null 2>&1
        rm -f "$wav"
        echo "  done (volume restored to ${prev:-100}%)"
    fi
fi

# --- summary ----------------------------------------------------------------
echo
echo "== summary: $pass passed, $fail failed, $skip skipped =="
(( fail == 0 )) || exit 1
