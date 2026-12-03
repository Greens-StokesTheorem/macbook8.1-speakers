#!/bin/bash
# mb81-jack-switch — MacBook8,1 (CS4208) headphone-jack auto-switch.
#
# WHY THIS EXISTS
# ---------------
# Normal PipeWire/WirePlumber jack switching is unavailable here because the card
# runs in raw-PCM mode (api.alsa.use-acp = false) for the custom 4-channel TDM
# speaker device — there are no ACP ports/routes to drive auto-switching.
#
# So this watcher reacts to the ALSA "Headphone Jack" control directly:
#   plugged   -> default sink = headphone analog output
#   unplugged -> default sink = speaker EQ
#
# HISTORY — why unplug no longer restarts WirePlumber
# ---------------------------------------------------
# It used to. The CS4208's headphone DAC (converter 0x02) and the TDM speaker
# converter (0x0a) shared one HDA stream tag: opening the headphone output
# reprogrammed 0x0a with the headphone stream's tag AND its 2-channel format,
# silencing the speakers until the raw speaker PCM was closed and reopened.
# Restarting WirePlumber did that reopen, so it papered over the bug — at the
# cost of bouncing every other stream (Firefox gets corked and needs a tab
# reload).
#
# That bug is FIXED IN THE DRIVER now: the auto-parser had registered converter
# 0x0a as the SPDIF digital output, which is what made the analog (headphone)
# stream "share" it. The MB81 build_pcms() clears multiout.dig_out_nid /
# multiout.share_spdif, so no PCM ever plays through 0x0a except the TDM speaker,
# and its tag/format survive headphone playback untouched. Verified live:
# headphones open -> 0x02 stream=6 while 0x0a keeps stream=5.
# Hence plain sink switching is all that is needed here.
#
# Runs as a systemd --user service (it needs the user's PipeWire/WirePlumber bus).
# Overridable via env: MB81_CARD_ID, MB81_HP_SINK, MB81_SPK_SINK.

set -u

CARD_ID="${MB81_CARD_ID:-PCH}"   # /proc/asound id of the CS4208 controller
HP_SINK="${MB81_HP_SINK:-alsa_output.pci-0000_00_1b.0.playback.0.0}"
SPK_SINK="${MB81_SPK_SINK:-input.MacBook_Speaker}"

log() { printf 'mb81-jack-switch: %s\n' "$*"; }

# ALSA card index for the CS4208 (e.g. "HDA Intel PCH" -> 0).
card_index() {
    awk -v id="$CARD_ID" '$0 ~ ("HDA Intel " id "$") {print $1; exit}' \
        /proc/asound/cards
}

# numid of the "Headphone Jack" boolean control on card $1.
jack_numid() {
    amixer -c "$1" controls 2>/dev/null \
        | sed -n "s/numid=\([0-9]*\).*name='Headphone Jack'.*/\1/p" | head -1
}

# Jack state on card $1, control $2: prints "on" (plugged) or "off" (unplugged).
jack_state() {
    amixer -c "$1" cget numid="$2" 2>/dev/null \
        | sed -n 's/.*: values=\(on\|off\).*/\1/p' | head -1
}

# Set the default audio sink by node.name (same metadata key wpctl writes).
set_default() {
    pw-metadata -n default 0 default.configured.audio.sink \
        "{ \"name\": \"$1\" }" >/dev/null 2>&1
}

apply() {  # $1 = on|off
    if [[ "$1" == on ]]; then
        log "headphones plugged -> $HP_SINK"
        set_default "$HP_SINK"
    else
        # No re-prepare needed any more: the speaker stream was never touched by
        # the headphone output (see HISTORY above), so the pinned raw speaker
        # node is still streaming and only the default sink has to move back.
        log "headphones unplugged -> $SPK_SINK"
        set_default "$SPK_SINK"
    fi
}

CARD="$(card_index)"
[[ -z "$CARD" ]] && { log "CS4208 card ($CARD_ID) not found; exiting"; exit 1; }
NUMID="$(jack_numid "$CARD")"
[[ -z "$NUMID" ]] && { log "Headphone Jack control not found on card $CARD; exiting"; exit 1; }
log "watching card $CARD 'Headphone Jack' (numid=$NUMID)"

# Startup: just align the default sink with the current jack state. Nothing is
# re-prepared or restarted here, so starting this service at login never bounces
# audio. (Plug/unplug transitions are handled below the same way.)
last="$(jack_state "$CARD" "$NUMID")"
case "$last" in
    on) log "startup: headphones present -> $HP_SINK"; set_default "$HP_SINK" ;;
    *)  log "startup: speakers -> $SPK_SINK";          set_default "$SPK_SINK" ;;
esac

# React to control changes. alsactl emits a line on every control event on the
# card; re-read the jack and act only when its state actually changed. (The pipe
# runs the loop in a subshell, which keeps its own copy of $last across events.)
alsactl monitor "hw:$CARD" 2>/dev/null | while read -r _; do
    s="$(jack_state "$CARD" "$NUMID")"
    [[ -z "$s" || "$s" == "$last" ]] && continue
    last="$s"
    apply "$s"
done

# alsactl monitor exited (card gone / suspend); let systemd restart us.
log "alsactl monitor exited"
exit 1
