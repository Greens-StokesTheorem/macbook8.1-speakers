#!/bin/bash
# grab-state.sh - one-shot capture of the CS4208 speaker state, for diagnosis.
#
# Run as root:
#     sudo bash tools/grab-state.sh [output-file]
#
# Default output is ./cs4208-state.txt in the current directory (world readable
# so it can be read without root). It is read-only apart from the coefficient
# audit's transient test-mode unlock, which is exactly what the driver does
# itself; it does not change any audio state.
#
# Use it while the speakers are SILENT. (The interesting question is how a dead
# codec differs from a working one - see TROUBLESHOOTING.md.)

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${1:-$PWD/cs4208-state.txt}"
K="$(uname -r)"

# The CS4208 usually lands on card 1 (card 0 is HDMI), but don't assume it.
card=""
for f in /proc/asound/card*/codec#0; do
    [ -e "$f" ] || continue
    if head -c 200 "$f" 2>/dev/null | grep -q "Cirrus Logic CS4208"; then
        card="$(echo "$f" | sed 's|/proc/asound/card\([0-9]*\)/codec#0|\1|')"
        break
    fi
done

{
    echo "### host/time : $(date)"
    echo "### kernel    : $K"
    echo "### CS4208 card: ${card:-<not found>}"
    echo "### module srcversion (loaded)   : $(cat /sys/module/snd_hda_codec_cs420x/srcversion 2>/dev/null)"
    echo "### module srcversion (installed): $(modinfo -F srcversion /lib/modules/$K/updates/dkms/snd-hda-codec-cs420x.ko.xz 2>/dev/null)"
    echo
    echo "=============== 1. coefficient / register audit ==============="
    python3 "$here/coefcheck.py" 2>&1

    echo
    echo "=============== 2. extra register reads ==============="
    DEV=""
    [ -n "$card" ] && DEV="/dev/snd/hwC${card}D0"
    [ -e "$DEV" ] || DEV="$(ls /dev/snd/hwC*D0 2>/dev/null | head -1)"
    if [ -z "$DEV" ]; then
        echo "  no /dev/snd/hwC*D0 - is hda-verb installed? (apt install alsa-tools)"
    else
        echo "  using $DEV"
        # hda-verb prints a line like: value = 0x4013
        read_reg() { # nid verb label
            local v
            v=$(timeout 2 hda-verb "$DEV" "$1" "$2" 0x0 2>/dev/null | sed -n 's/.*value = //p')
            printf '  %-36s = %s\n' "$3" "${v:-<no response>}"
        }
        read_reg 0x0a 0xf01 "0x0a CONNECT_SEL (f01)"
        read_reg 0x0a 0xf05 "0x0a POWER_STATE (f05)"
        read_reg 0x0a 0xa00 "0x0a STREAM_FORMAT (a00)   want 0x4013"
        read_reg 0x0a 0xf2d "0x0a CVT_CHAN_COUNT (f2d)  want 0x3"
        read_reg 0x0a 0xf24 "0x0a STRIPE_CONTROL (f24)"
        read_reg 0x0a 0xf0d "0x0a DIGI_CONVERT_1 (f0d)"
        read_reg 0x0a 0xf0e "0x0a DIGI_CONVERT_2 (f0e)"
        read_reg 0x1d 0xf07 "0x1d PIN_WIDGET_CTRL (f07) want 0x40"
        read_reg 0x1d 0xf01 "0x1d CONNECT_SEL (f01)"
        read_reg 0x1d 0xf1c "0x1d PIN CONFIG (f1c)"
        read_reg 0x02 0xa00 "0x02 STREAM_FORMAT (a00)   (headphone)"
        read_reg 0x24 0xff0 "0x24 TDM_ENABLE (ff0)      want 0x1"
        read_reg 0x24 0xff1 "0x24 VENDOR_STATE (ff1)"
        read_reg 0x01 0xf15 "0x01 GPIO_DATA (f15)"
        read_reg 0x01 0xf17 "0x01 GPIO_DIR (f17)"
        read_reg 0x01 0xf16 "0x01 GPIO_ENABLE (f16)"
        read_reg 0x01 0xf05 "0x01 AFG POWER_STATE (f05)"
    fi

    echo
    echo "=============== 3. kernel log (this boot) ==============="
    echo "--- what to look for: 'MB81 ...' driver messages, and any hda error ---"
    journalctl -k -b --no-pager 2>/dev/null \
        | grep -iE "MB81|TDM|cs420|hda-intel|speaker|attaching to running EFI" | tail -150

    echo
    echo "=============== 4. ALSA / PipeWire state ==============="
    echo "--- /proc/asound/card${card:-1} ---"
    ls -la "/proc/asound/card${card:-1}/" 2>/dev/null
    for d in pcm2p pcm0p pcm0c; do
        echo "--- $d status ---"
        cat "/proc/asound/card${card:-1}/$d/sub0/status" 2>/dev/null
        echo "--- $d hw_params ---"
        cat "/proc/asound/card${card:-1}/$d/sub0/hw_params" 2>/dev/null
    done
    echo "--- aplay -l ---"
    aplay -l 2>/dev/null
    echo "--- default sink ---"
    sudo -u "${SUDO_USER:-root}" pactl get-default-sink 2>/dev/null || echo "  (run as your user: pactl get-default-sink)"
    echo "--- mixer controls mentioning jackets/iec958 ---"
    amixer -c "${card:-1}" controls 2>/dev/null | grep -iE "jack|iec958|phono|spdif"
    echo "--- codec#0 (first 300 lines) ---"
    sed -n '1,300p' "/proc/asound/card${card:-1}/codec#0" 2>/dev/null
} > "$out" 2>&1

chmod 644 "$out" 2>/dev/null || true
echo "=== written: $out ($(wc -l < "$out") lines) ==="
