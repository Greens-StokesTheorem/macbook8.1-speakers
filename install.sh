#!/bin/bash
# install.sh — one-shot installer for the MacBook8,1 (CS4208) built-in speaker fix.
#
# Installs, as a DKMS package that rebuilds on every kernel upgrade:
#   (A) snd-hda-intel     — no-reset attach to the live EFI link
#   (C) snd-hda-codec-cs420x — EFI coef image + TDM prepare sync-dance fix
#   (D) snd-hda-codec-generic — CS4208 input-path + init_digital skip (clock latch)
# plus the three runtime config files:
#   (B) mb81-singlecmd.conf  -> /etc/modprobe.d/   (single_cmd=1, reliable enum)
#       51-macbook81-speaker.conf -> ~/.config/pipewire/pipewire.conf.d/  (EQ chain)
#       51-mb81-rawpcm-speaker.conf -> ~/.config/wireplumber/wireplumber.conf.d/
#           (raw-PCM mode: WirePlumber creates MacBook_Speaker_Raw for device 2
#            event-driven so it survives the cold-boot timing race)
# plus the suspend/resume recovery (S3 resume re-latches the codec clock; a bound
# driver cannot clear it, so audio returns silent):
#       resume_recover.sh + efi_recover.py -> /usr/local/bin/
#       mb81-resume-recover.service -> /etc/systemd/system/ (runs on every resume)
#
# plus system hygiene, so nothing overwrites the codec state afterwards:
#   masks alsa-restore.service / alsa-state.service / alsa-utils.service and
#   deletes /var/lib/alsa/asound.state — saved mixer state (IEC958 switches off,
#   wrong stream formats) written back over the codec is what originally sent
#   this machine silent
#   installs /etc/tlp.d/99-mb81-speaker.conf when TLP is present, so TLP cannot
#   re-enable HDA runtime PM (a D3 cycle drops the class-D amp rails)
#
# Run:  sudo bash install.sh
# Remove: sudo bash install.sh -r
set -eu

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$here"

action='install'
[[ "${1:-}" == "-r" || "${1:-}" == "-u" || "${1:-}" == "--remove" ]] && action='remove'

[[ $EUID -ne 0 ]] && { echo "must be root: sudo bash $0 ${1:-}"; exit 1; }

# Resolve the invoking (non-root) user so the PipeWire/WirePlumber configs land
# in their per-user config dirs, not root's.
real_user="${SUDO_USER:-$USER}"
real_home="$(getent passwd "$real_user" | cut -d: -f6)"
real_uid="$(id -u "$real_user")"
pw_dir="$real_home/.config/pipewire/pipewire.conf.d"
wp_dir="$real_home/.config/wireplumber/wireplumber.conf.d"

# Run `systemctl --user` as the invoking user, against their session bus.
user_systemctl() {
    sudo -u "$real_user" \
        XDG_RUNTIME_DIR="/run/user/$real_uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$real_uid/bus" \
        systemctl --user "$@"
}

# Fail early with something actionable, instead of dying halfway through a
# kernel-source build with a compiler error nobody can act on.
preflight() {
    local missing=() cmd
    for cmd in gcc make dkms wget depmod; do
        command -v "$cmd" > /dev/null 2>&1 || missing+=("$cmd")
    done
    [[ -d "/lib/modules/$(uname -r)/build" ]] || missing+=("linux-headers-$(uname -r)")
    if ((${#missing[@]})); then
        echo "ERROR: missing prerequisites:" >&2
        printf '  - %s\n' "${missing[@]}" >&2
        echo >&2
        echo "On Debian/Ubuntu:" >&2
        echo "  sudo apt install gcc make dkms wget linux-headers-$(uname -r)" >&2
        exit 1
    fi
    if ! command -v hda-verb > /dev/null 2>&1; then
        echo "NOTE: hda-verb (package alsa-tools) not installed."
        echo "      Only needed for the diagnostics in TROUBLESHOOTING.md; install is unaffected."
    fi
}

# Rebuild the initramfs. Both the patched modules and mb81-singlecmd.conf (the
# cs420x softdep) are baked into it, and neither `dkms install` nor a plain
# `cp` into /etc/modprobe.d updates it — Ubuntu's DKMS defaults REMAKE_INITRD
# to "no". Skipping this leaves the machine booting a stale initrd: an old
# generic linking against a new cs420x ("disagrees about version of symbol
# snd_hda_gen_spec_init", err -22) and no softdep, so generic wins the codec
# bind and the speaker is silent even though the card looks healthy.
# Kept identical to dkms.sh's copy; install.sh runs it once at the end, with
# MB81_SKIP_INITRAMFS=1 suppressing the nested one.
refresh_initramfs() {
    echo "=== refreshing initramfs (so new modules + softdep reach boot) ==="
    if command -v update-initramfs > /dev/null; then
        update-initramfs -u -k all
    else
        echo "WARNING: no update-initramfs found. Refresh the initramfs by hand,"
        echo "         or the installed modules will NOT be the ones used at boot."
    fi
}

if [[ $action == 'remove' ]]; then
    echo "=== removing suspend/resume recovery service ==="
    systemctl disable --now mb81-resume-recover.service 2>/dev/null || true
    rm -f /etc/systemd/system/mb81-resume-recover.service \
          /usr/local/bin/mb81-resume-recover /usr/local/bin/efi_recover.py
    systemctl daemon-reload 2>/dev/null || true
    echo "=== removing headphone jack-switch service ==="
    user_systemctl disable --now mb81-jack-switch.service 2>/dev/null || true
    rm -f /etc/systemd/user/mb81-jack-switch.service /usr/local/bin/mb81-jack-switch
    user_systemctl daemon-reload 2>/dev/null || true
    echo "=== removing DKMS package ==="
    # Defer the initramfs refresh: the modprobe.d conf is still on disk here,
    # and refreshing now would bake it back in. Done once at the end instead.
    MB81_SKIP_INITRAMFS=1 bash dkms.sh -r || true
    echo "=== removing config files ==="
    rm -f /etc/modprobe.d/mb81-singlecmd.conf
    rm -f "$pw_dir/51-macbook81-speaker.conf"
    rm -f "$wp_dir/51-mb81-rawpcm-speaker.conf"
    rm -f "$wp_dir/51-mb81-disable-iec958.conf"   # legacy name (pre raw-PCM)
    echo "=== restoring system defaults (alsa state restore, TLP) ==="
    # Undo what this installer masked/installed. Saved mixer state is safe again
    # once the stock drivers are back.
    systemctl unmask alsa-restore.service alsa-state.service alsa-utils.service 2>/dev/null || true
    rm -f /etc/tlp.d/99-mb81-speaker.conf
    depmod -a
    refresh_initramfs
    echo "DONE. Reboot to fall back to the stock in-tree drivers."
    exit 0
fi

preflight

echo "=== (B) modprobe.d: single_cmd=1 ==="
install -m 0644 mb81-singlecmd.conf /etc/modprobe.d/mb81-singlecmd.conf

echo "=== system hygiene: saved mixer state must never be replayed onto the codec ==="
# alsa-restore/alsa-utils replay /var/lib/alsa/asound.state at boot. State saved
# from a *broken* boot (IEC958 switches off, a 2-channel format left on the TDM
# converter) is what originally sent this machine silent, so it must not come
# back. `install.sh -r` unmasks these again.
systemctl mask alsa-restore.service alsa-state.service alsa-utils.service 2>/dev/null || true
rm -f /var/lib/alsa/asound.state
echo "    masked alsa-restore/alsa-state/alsa-utils; removed /var/lib/alsa/asound.state"

echo "=== TLP: keep HDA runtime PM off the class-D amp ==="
if [[ -d /etc/tlp.d ]]; then
    # TLP defaults SOUND_POWER_SAVE_ON_AC/BAT to 1 and re-applies it at runtime,
    # which would override the `power_save=0` module option and let a D3 cycle
    # drop the amp rails. Applies the next time TLP starts (a reboot does it).
    install -m 0644 mb81-tlp.conf /etc/tlp.d/99-mb81-speaker.conf
    echo "    installed /etc/tlp.d/99-mb81-speaker.conf"
else
    echo "    TLP not present; power_save=0 in modprobe.d already covers runtime PM."
fi

echo "=== PipeWire EQ sink + WirePlumber raw-PCM speaker (user: $real_user) ==="
install -d -o "$real_user" -g "$real_user" "$pw_dir" "$wp_dir"
install -m 0644 -o "$real_user" -g "$real_user" \
    51-macbook81-speaker.conf "$pw_dir/51-macbook81-speaker.conf"
install -m 0644 -o "$real_user" -g "$real_user" \
    51-mb81-rawpcm-speaker.conf "$wp_dir/51-mb81-rawpcm-speaker.conf"
# Remove the legacy iec958-disable rule if a previous install left it (its job
# is now folded into 51-mb81-rawpcm-speaker.conf, which disables device 1).
rm -f "$wp_dir/51-mb81-disable-iec958.conf"

echo "=== headphone jack auto-switch (user service) ==="
install -m 0755 mb81-jack-switch.sh /usr/local/bin/mb81-jack-switch
install -m 0644 mb81-jack-switch.service /etc/systemd/user/mb81-jack-switch.service
if [[ -d "/run/user/$real_uid" ]]; then
    user_systemctl daemon-reload || true
    user_systemctl enable --now mb81-jack-switch.service || true
    echo "    jack-switch service enabled for $real_user"
else
    echo "    NOTE: no active session for $real_user; enable it after next login with:"
    echo "          systemctl --user enable --now mb81-jack-switch.service"
fi

echo "=== suspend/resume recovery (re-heals the codec clock latch on every wake) ==="
install -m 0755 resume_recover.sh /usr/local/bin/mb81-resume-recover
# efi_recover.py is invoked from the same dir as the script; keep them co-located.
install -m 0755 efi_recover.py /usr/local/bin/efi_recover.py
install -m 0644 mb81-resume-recover.service /etc/systemd/system/mb81-resume-recover.service
systemctl daemon-reload || true
systemctl enable mb81-resume-recover.service || true
echo "    mb81-resume-recover.service enabled (runs on every resume)"

echo "=== clearing stale standalone module copies (so DKMS's updates/dkms wins) ==="
# Earlier manual install.*.driver.sh runs put these directly in updates/, which
# would shadow the DKMS-managed copies in updates/dkms/. Remove them; DKMS
# reinstalls all three under updates/dkms/.
for kdir in /lib/modules/*/updates; do
    rm -f "$kdir"/snd-hda-codec-cs420x.ko* \
          "$kdir"/snd-hda-codec-generic.ko* \
          "$kdir"/snd-hda-intel.ko* 2>/dev/null || true
done

echo "=== (A/C/D) building + installing the three modules via DKMS ==="
# Defer dkms.sh's own refresh so the initramfs is rebuilt exactly once, below,
# after both the modules and mb81-singlecmd.conf are in place.
MB81_SKIP_INITRAMFS=1 bash dkms.sh
depmod -a
refresh_initramfs

echo
echo "================================================================"
echo "DONE. The patched snd-hda-intel autoloads at a normal boot and"
echo "attaches to the live EFI link without reset; CS4208 enumerates"
echo "via single_cmd, and the speaker plays through input.MacBook_Speaker."
echo "Reboot to activate."
echo "================================================================"
