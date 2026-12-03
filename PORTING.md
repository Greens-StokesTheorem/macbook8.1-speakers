# Porting to another distro, kernel or boot setup

The driver logic is **not** distro-specific — it is a CS4208 conversation. What
differs between systems is packaging: where the kernel source comes from, which
tool builds the initramfs, and where PipeWire/WirePlumber read configs. Those are
the five seams below; changing them is usually a few lines.

Verified so far on:

| Machine | Distro | Kernel | Result |
|---|---|---|---|
| MacBook8,1 | Debian 13 | 7.2.6 | works, cold boot + headphone switching |
| MacBook8,1 | Ubuntu | 6.17 | works |
| MacBook8,1 | Omarchy (Arch) | 7.2.15-4 | works, unmodified driver, live heal tested |

---

## 1. Kernel source

`install.cirrus.driver.sh` tries, in order:

1. a **local** `/usr/src/linux-source-<version>.tar.{xz,bz2}` (or the
   `major.minor` one) — prefer this: it is the distro-patched, ABI-matched tree
   and needs no download;
2. `https://cdn.kernel.org/pub/linux/kernel/vN.x/linux-<version>.tar.xz`
   (cached under `/var/cache/mb81-kernel-src`);
3. the Ubuntu `linux-source-<version>` package.

The build needs the HDA sources for the kernel **you are running**, not the
running kernel's *headers* only. If your distro patches HDA heavily, a local
source tarball is the safest choice.

**Known seam:** the branch between the new source layout
(`sound/hda/codecs/cirrus`, kernel ≥ 6.17) and the old one (`sound/pci/hda`) is
still chosen by version number. Detecting the directory in the tarball would be
more robust; if you port to a kernel where the version check picks wrongly, that
is the line to change (`install.cirrus.driver.sh`, `major_version`/`minor_version`
comparisons).

## 2. Initramfs

`refresh_initramfs()` (in `install.sh` and `dkms.sh` — keep them identical)
detects the tool:

| Tool | System |
|---|---|
| `update-initramfs -u -k all` | Debian, Ubuntu |
| `limine-mkinitcpio` | Arch with Limine UKI (Omarchy) |
| `mkinitcpio -P` | Arch, plain |
| `dracut --regenerate-all --force` | Fedora, openSUSE |

Add a branch if yours differs. **Why it matters:** the patched modules and the
`softdep snd_hda_intel pre: snd_hda_codec_cs420x` must be in whatever the boot
actually loads. If your system loads HDA from `/usr/lib/modules` (Omarchy does),
a missing initramfs refresh is survivable but leaves the softdep unapplied; if it
loads from the initramfs, it decides whether the codec binds to the patched
driver at all.

If you boot a UKI, the step must rebuild the UKI, not just the initramfs.

## 3. Package names

| Need | Debian/Ubuntu | Arch | Fedora | openSUSE |
|---|---|---|---|---|
| compiler/make | `gcc make` | `gcc make` | `gcc make` | `gcc make` |
| DKMS | `dkms` | `dkms` | `dkms` | `dkms` |
| downloader | `wget` | `wget` | `wget` | `wget` |
| kernel headers | `linux-headers-$(uname -r)` | `linux-headers` | `kernel-devel` | `kernel-devel` |
| `hda-verb` (diagnostics) | `alsa-tools` | `alsa-utils` | `alsa-tools` | `alsa-utils` |

`preflight()` prints these hints.

## 4. User config paths

`install.sh` installs into the **invoking desktop user's** home:

```
~/.config/pipewire/pipewire.conf.d/51-macbook81-speaker.conf
~/.config/wireplumber/wireplumber.conf.d/51-mb81-rawpcm-speaker.conf
```

Change `pw_dir` / `wp_dir` in `install.sh` if your distro puts them elsewhere.
The user is resolved from `SUDO_USER`, then from `loginctl list-users` (first
uid ≥ 1000) — so a login shell, `su` or a provisioning script works too.

## 5. Bootloader / module signing

**Secure Boot:** DKMS signs modules with the kernel's `sign-file`. If that tool
is broken (for example an OpenSSL ABI mismatch, seen on Omarchy: `libcrypto.so.4`
vs OpenSSL 3.6), DKMS prints `Failed to sign module` and the modules load fine
with Secure Boot **off**, but will be rejected with it **on**. Enrol a MOK or
rebuild `sign-file` before enabling Secure Boot.

**Runtime PM:** the class-D amp rails come from EFI and must not see a codec D3
cycle. `power_save=0` is pinned in modprobe.d, and a TLP drop-in is installed
when TLP exists. Any other power daemon that writes
`/sys/module/snd_hda_intel/parameters/power_save` needs the same treatment.

---

## Expected, harmless messages

- `snd_hda_intel ... spurious response` — normal with `single_cmd=1`; the verb
  values returned are still correct.
- `spa.alsa: hw:1,0p: Channels doesn't match (requested 64, got 2)` — SPA probing
  the raw PCM's channel count; harmless.
- `Failed to sign module` — see §5.

## If your machine is not a MacBook8,1

`install.sh` refuses unless `--force`: it replaces `snd-hda-intel`,
`snd-hda-codec-generic` and `snd-hda-codec-cs420x` system-wide. If you are
adapting this for a related A1534 variant, pass `--force` and read
`TROUBLESHOOTING.md` first — the DMI string is one line in `check_machine()`.
