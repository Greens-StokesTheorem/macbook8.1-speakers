# MacBook8,1 internal speakers on Linux — Cirrus CS4208 TDM amp

Fixes the **built-in speakers of the 12" MacBook (MacBook8,1, A1534, Early
2015)** under Linux, where the CS4208 codec drives the speakers through a
**4-channel TDM link into an external class-D amplifier** instead of the normal
analog DAC.

Everything here is shipped as one DKMS install. After it, a **plain cold boot**
plays through normal PipeWire with no manual steps, no scripts re-arming
anything, and no "run this after every reboot".

Status: works on Debian 13 (kernel 7.2.x), Ubuntu (6.17) and Omarchy/Arch
(kernel 7.2.15-4), the last two with the driver unmodified. It is still a
machine-specific fix, not a distro package: the driver logic is portable, the
packaging is not. If your distro differs, read [`PORTING.md`](PORTING.md) (the
five places to adapt) and [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md). The
installer is reversible (`install.sh -r`), refuses to run on a non-MacBook8,1
unless `--force`, and touches only its own modules and configs.
Suspend/resume is handled by a small recovery service
(see [Suspend / resume](#suspend--resume)).

---

## The symptom

The hard part of this bug is that **nothing looks wrong**. Typical dead state:

```
$ aplay -l
card 1: PCH [HDA Intel PCH], device 0: CS4208 Analog [CS4208 Analog]     # headphones
card 1: PCH [HDA Intel PCH], device 2: CS4208 Speaker [CS4208 Speaker]   # speakers

$ cat /proc/asound/card1/pcm2p/sub0/status
state: RUNNING
owner_pid   : 1234          # pipewire

$ cat /proc/asound/card1/pcm2p/sub0/hw_params
format: S16_LE
channels: 4
rate: 44100

$ pactl get-default-sink
input.MacBook_Speaker       # the EQ sink, playing, linked to the raw node

# and yet: silence.
```

Every register the usual guides tell you to check is **correct**: the driver is
bound, the PCM is running with 4 channels at 44.1 kHz, the DMA is advancing, the
PLL is locked, the codec coefficient image matches the one EFI leaves behind, and
the equalizer chain is passing audio 1:1. The amplifier gets nothing anyway.

Two variants of it:

| Symptom | Cause |
|---|---|
| Silent from cold boot, forever | the codec never gets the write EFI makes at boot (causes 1–6 below) |
| Speakers die when headphones are used | the headphone stream reprogrammes the speaker converter (cause 4) |

---

## The short answer

Six things had to be fixed, all of them in the driver. The last two were the ones
that made everything else look hopeless — both are *register-invisible* failures
where the codec reads perfect and still emits nothing.

| # | Bug | Fix |
|---|---|---|
| 1 | The controller's probe-time **link reset** wipes EFI's clock init and latches a codec clock fault (`coef 0x1f = 0x400`) | `snd-hda-intel`: attach to the live EFI link **without reset** (part A) |
| 2 | An un-reset codec **wedges the CORB/RIRB command ring** and never enumerates | `single_cmd=1`: use the MMIO immediate-command path (part B) |
| 3 | The generic parser's input-path bring-up **re-latches the clock fault** | skip `init_aamix_paths`/`init_analog_input`/`init_input_src`/`init_digital` for this codec (part D) |
| 4 | Converter `0x0a` is also registered as the machine's **S/PDIF output**, so the *headphone* PCM "shares" it and rewrites the speaker converter with its own stream tag and 2-channel format (`STREAM_FORMAT = 0x31`) | drop the digital-out PCM for this machine: clear `multiout.dig_out_nid` / `multiout.share_spdif` (part C) |
| 5 | `SET_CVT_CHAN_COUNT` (`0x72D`) is **never written** by anything, so the converter is told "1 channel" while the DMA feeds it 4 → the TDM serializer maps nothing | write `0x72D = channels − 1` at codec init **and** at every stream prepare (part C) |
| 6 | The TDM `prepare` did a "sync-dance" (format → 0, poke a coefficient, format back) that de-syncs the serializer, and could run at the wrong rate | mirror EFI's chime sequence exactly; lock the device to 44.1 kHz (part C) |

Causes 4 and 5 are the interesting ones: in both cases `coef 0x1f` is `0x0`
(clock fine), the coefficient image matches EFI byte for byte, `TDM_ENABLE = 1`,
the pin is programmed — and the speakers are silent. They are documented in
detail in [`HOW_IT_WORKS.md`](HOW_IT_WORKS.md).

### The two diagnostics that crack it

```bash
# 1. Are the speaker converter and the headphone converter sharing a stream tag?
#    They must NEVER match. (Before the fix, both showed the same tag.)
grep -A2 "^Node 0x0a" /proc/asound/card1/codec#0 | grep Converter
grep -A2 "^Node 0x02" /proc/asound/card1/codec#0 | grep Converter

# 2. The two registers nothing else writes, for a codec in the working state:
#      0x0a 0xa00 (STREAM_FORMAT)    -> 0x4013   (44.1 kHz / 16-bit / 4ch)
#      0x0a 0xf2d (CVT_CHAN_COUNT)   -> 0x0003   (four channels)
hda-verb /dev/snd/hwC1D0 0x0a 0xa00 0
hda-verb /dev/snd/hwC1D0 0x0a 0xf2d 0
```

A **full state capture** is one command — run it *while the speakers are silent*:

```bash
sudo bash tools/grab-state.sh
```

and the coefficient/register audit on its own:

```bash
sudo python3 tools/coefcheck.py
```

`tools/coefcheck.py` compares the live codec against the EFI image that
`efi_recover.py` replays (the known-working state) and prints a SUMMARY. If the
image matches and the speakers are still silent, the fault is *not* in the
coefficients — look at the stream tag and `0x72D` above.

---

## Why EFI is the ground truth

EFI initialises this whole chain at every boot — **the startup chime plays
through these exact speakers**. That gives a known-good reference state. By
talking to the controller's MMIO immediate-command registers *before Linux
touches anything*, the codec can be dumped driverlessly right after the chime and
diffed against what the driver produces. Every fix in here came out of that diff,
including the missing `0x72D = 0x03` — the one write in EFI's sequence that the
driver never reproduced. The same mechanism (`efi_recover.py`) can replay the EFI
state at runtime as a rescue tool.

---

## Install

Requirements: gcc, make, dkms, wget, matching kernel headers, and `hda-verb`
(from `alsa-tools`) if you want the diagnostics. `install.sh` checks these first
and stops with the exact `apt install` line if something is missing.

```bash
sudo apt install gcc make dkms wget alsa-tools
cd macbook8.1-speakers
sudo bash install.sh
sudo reboot
```

`install.sh`:

- registers the DKMS package **`macbook12-audio/0.1`**, which rebuilds the three
  patched modules (`snd-hda-codec-cs420x`, `snd-hda-codec-generic`,
  `snd-hda-intel`) automatically on every kernel upgrade;
- installs `/etc/modprobe.d/mb81-singlecmd.conf` (`single_cmd=1 power_save=0`);
- **masks `alsa-restore`/`alsa-state`/`alsa-utils` and deletes
  `/var/lib/alsa/asound.state`** — saved mixer state (IEC958 switches off, a
  stereo format left on the TDM converter) written back over the codec is what
  originally sent this machine silent, so it must never be replayed;
- installs `/etc/tlp.d/99-mb81-speaker.conf` **when TLP is present**, so TLP
  cannot re-enable HDA runtime PM and drop the amplifier rails;
- installs the two per-user runtime configs (PipeWire EQ sink + WirePlumber
  raw-PCM speaker node) into the invoking user's home;
- installs and enables the headphone jack watcher (user unit) and the
  suspend/resume recovery service;
- rebuilds the initramfs (required: the modules and the modprobe softdep are
  baked in there, and DKMS alone does not do it).

The build prefers a locally installed `/usr/src/linux-source-<version>.tar.*`
(the distro-matched HDA tree); otherwise it downloads the matching tarball from
kernel.org and caches it under `/var/cache/mb81-kernel-src`.

Flags:

| Flag | Effect |
|---|---|
| `--force` | install even if `/sys/class/dmi/id/product_name` is not `MacBook8,1` (the installer replaces three kernel modules system-wide) |
| `-r`, `--remove` | uninstall, unmask `alsa-restore`/`alsa-utils`, restore `asound.state` and the TLP setting |
| `MB81_ENABLE_MIC=1` | also expose the microphone (`sudo -E MB81_ENABLE_MIC=1 bash install.sh`) — untested, the ADC shares a clock domain with the speaker path |

### Uninstall

```bash
sudo bash install.sh -r
sudo reboot
```

Removes the DKMS package, services and config files; the stock in-tree drivers
take over on the next boot.

---

## Verify it worked

```bash
sudo bash verify.sh            # PASS/FAIL summary, exit 0 = all good
sudo bash verify.sh --tone     # same, then a QUIET 3 s tone at 8% volume,
                               # restoring the previous volume afterwards
```

It checks: modules come from `updates/dkms`, the CS4208 is bound, the speaker PCM
exists and the false S/PDIF one does not, the microphone is closed,
`0x0a STREAM_FORMAT = 0x4013`, `CVT_CHAN_COUNT = 0x3`, `TDM_ENABLE = 1`,
`coef 0x1f = 0x0`, distinct stream tags, and the PipeWire default sink / raw node
/ EQ node.

Manual equivalents, if you prefer:

```bash
wpctl status | grep -i speaker
modinfo -n snd-hda-intel snd-hda-codec-cs420x snd-hda-codec-generic
sudo dmesg | grep "attaching to running EFI link without reset"
grep -A3 "^Node 0x0a" /proc/asound/card1/codec#0 | grep -E "Converter|Digital"
sudo hda-verb /dev/snd/hwC1D0 0x0a 0xf2d 0     # want 0x0003
```

Do **not** use a bare `speaker-test -t sine` at full volume unless you want to
startle yourself and everyone nearby - the internal speakers are loud.

If it is silent, work through [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) —
in particular, reload the browser tab: Firefox/Chrome stay *corked* across any
audio restart and will happily play nothing while the system is fine.

---

## Suspend / resume

An S3 resume brings the controller back through a reset that re-latches the codec
clock fault (`coef 0x1f = 0x400`), and a *bound* driver cannot clear it. So
`mb81-resume-recover.service` runs on every wake and performs the driverless
heal: unbind/unload the HDA stack so the codec sits unowned → `efi_recover.py`
does a D3hot→D0 cycle and replays the EFI state → re-attach the patched driver →
restart PipeWire. Roughly 15–25 seconds, then audio is back.

By hand:

```bash
sudo bash resume_recover.sh          # or: sudo /usr/local/bin/mb81-resume-recover
```

This is the same tool to reach for if anything else ever goes wrong; a plain
reboot is always the clean fallback.

---

## Layout

```
install.sh                     one-shot installer (DKMS + configs + services)
dkms.conf / dkms.sh            DKMS package definition + register/remove helper
dkms_build.sh                  PRE_BUILD: builds all 3 modules in BUILD_ONLY mode
install.cirrus.driver.sh       builds patched snd-hda-codec-cs420x   (part C)
install.generic.driver.sh      builds patched snd-hda-codec-generic  (part D)
install.azx.driver.sh          builds patched snd-hda-intel          (part A)
patch_cirrus/                  C sources for all three module patches
   cs420x.c                        -> MB81 build_pcms: drops the false S/PDIF PCM (cause 4)
   patch_cirrus_a1534_pcm.h        -> TDM prepare: channel count + EFI sequence (causes 5, 6)
   patch_cirrus_macbook81_setup.h  -> EFI-chime-state bring-up (causes 5, 6)
Makefile_cs420x / Makefile_cirrus / Makefile_azx   out-of-tree build makefiles
mb81-singlecmd.conf            modprobe.d: single_cmd=1 power_save=0  (part B)
mb81-tlp.conf                  TLP drop-in (only if TLP is installed): keep
                               HDA runtime PM off the amp rails
.github/workflows/checks.yml   CI: shell/python syntax, no home paths, no artifacts
51-macbook81-speaker.conf      PipeWire EQ filter-chain sink (macOS-style speaker EQ)
51-mb81-rawpcm-speaker.conf    WirePlumber: raw-PCM mode, the 4ch speaker node,
                               microphone disabled
mb81-jack-switch.sh/.service   follows the headphone jack, moves the default sink
resume_recover.sh              driverless heal after suspend (-> /usr/local/bin)
efi_recover.py                 D3hot->D0 + EFI replay; also clears the clock latch
mb81-resume-recover.service    runs the heal on every resume
tools/grab-state.sh            one-shot state capture for a silent machine
tools/coefcheck.py             read-only codec vs EFI-image audit
verify.sh                      PASS/FAIL end-to-end check (--tone: quiet test)
HOW_IT_WORKS.md                the long version: every bug, how it was found
TROUBLESHOOTING.md             symptom -> cause checklist and the known-good state
PORTING.md                     the five seams to adapt for another distro
```

`build/` is created during the build (kernel source extraction) and is
git-ignored.

---

## Known rough edges

- **Microphone is disabled by default** by the WirePlumber rule. The ADC shares
  clock domains with the TDM speaker path and is known to de-sync it; it is not
  wanted on this setup. `MB81_ENABLE_MIC=1` turns it on (untested — expect to
  need the heal if you then open a capture stream).
- **Jack switching is done by a small user unit** rather than ACP, because the
  card runs in raw-PCM mode (`api.alsa.use-acp = false`) for the custom 4-channel
  speaker device, so there are no ACP ports for PipeWire to switch. Plugging in
  headphones only moves the default sink; it no longer disturbs the speaker
  converter at all.
- The class-D amplifier's power rails are set up by EFI and deliberately never
  re-driven by the driver, which is why `power_save=0` is pinned: a runtime-PM D3
  cycle would drop the amp and nothing would bring it back.

---

## Credits

Built on [davidjo/snd_hda_macbookpro](https://github.com/davidjo/snd_hda_macbookpro)
and [leifliddy/macbook12-audio-driver](https://github.com/leifliddy/macbook12-audio-driver),
extended for MacBook8,1's TDM speaker path and EFI clock-state quirks.

This was done by someone with no prior driver experience, mostly by symptom
chasing and register diffing, with a lot of help from Claude. Expect the code to
be pragmatic rather than idiomatic; `HOW_IT_WORKS.md` tries to explain the
reasoning behind every write so it can be checked rather than trusted.

## License

GPL-2.0 — see [`LICENSE`](LICENSE). The driver sources under `patch_cirrus/` are
derived from the Linux kernel's HDA code and keep the kernel's license.
