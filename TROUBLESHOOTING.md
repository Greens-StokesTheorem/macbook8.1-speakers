# Troubleshooting — MacBook8,1 CS4208 speakers

Work top to bottom. Each step is a command you can paste and a value you can
compare.

The examples use `hwC1D0` (codec on card 1). If your card numbering differs, get
it first:

```bash
CARD=$(grep -l "Cirrus Logic CS4208" /proc/asound/card*/codec#0 \
       | sed -n 's|.*card\([0-9]*\)/codec#0|\1|p')
echo "CS4208 is card $CARD -> hwC${CARD}D0, /proc/asound/card$CARD"
```

For a PASS/FAIL summary instead of reading values, run `sudo bash verify.sh`.

**First, always:** if the sinks and streams look right but nothing plays, reload
the page/tab. Firefox and Chrome stay **corked** across any audio restart and
will play silence while the system is perfectly healthy. (Check with
`pactl list sink-inputs | grep -E "Corked|application"`.)

---

## 1. Is it the driver at all? — the 30-second triage

```bash
# a) both PCM devices present, no bogus "Digital" device?
ls /proc/asound/card1/ | grep pcm          # want: pcm0c  pcm0p  pcm2p
aplay -l | grep CS4208                     # want: device 0 (Analog) and device 2 (Speaker)

# b) the patched modules actually loaded (not the stock in-tree ones)?
modinfo -n snd-hda-codec-cs420x            # want: .../updates/dkms/snd-hda-codec-cs420x.ko*
cat /sys/module/snd_hda_codec_cs420x/srcversion
sudo dmesg | grep "attaching to running EFI link without reset"

# c) the speaker stream is real
cat /proc/asound/card1/pcm2p/sub0/status   # want: state: RUNNING
cat /proc/asound/card1/pcm2p/sub0/hw_params # want: S16_LE / 4 ch / 44100

# d) the default sink is the EQ sink
pactl get-default-sink                     # want: input.MacBook_Speaker
```

If **(b)** shows the module coming from `/lib/modules/.../kernel/...` (not
`.../updates/dkms/...`), the patched modules are not the ones loaded — see
[Stale or clashing modules](#stale-or-clashing-modules).

---

## 2. The two silent-bug signatures

These are the checks that separate "looks perfect, is silent" from a healthy
codec. Both are cheap.

```bash
# stream tags: the speaker converter and the headphone converter must NEVER match
sudo hda-verb /dev/snd/hwC1D0 0x0a 0xa00 0     # STREAM_FORMAT  -> want 0x4013
sudo hda-verb /dev/snd/hwC1D0 0x0a 0xf2d 0     # CVT_CHAN_COUNT -> want 0x0003

grep -A3 "^Node 0x0a" /proc/asound/card1/codec#0 | grep -E "Converter|Digital"
grep -A3 "^Node 0x02" /proc/asound/card1/codec#0 | grep "Converter"
```

| Reading | Meaning |
|---|---|
| `STREAM_FORMAT = 0x31` (or anything ending in `0x1`/2-channel) | something reprogrammed `0x0a` as a stereo stream — the headphone/digital-sharing bug (cause 4). `0x4013` = 44.1 kHz/16-bit/4-channel = correct |
| `CVT_CHAN_COUNT = 0x0` | the converter was never told it carries 4 channels (cause 5). Want `0x3` |
| `Node 0x0a Converter: stream=N` equals `Node 0x02 Converter: stream=N` | the same tag collision, visible at runtime |
| `Node 0x0a Digital: Disabled` or missing | the converter lost its EFI digital-config state |
| `coef 0x1f = 0x400` | **latched clock fault** — a different failure (causes 1/3). Cannot be cleared by the driver; use the heal |

`sudo python3 tools/coefcheck.py` prints the whole picture, including every
coefficient diffed against the EFI image, with a SUMMARY line.

---

## 3. Known-good state (compare against this)

```
/devices        pcm0c (mic, disabled), pcm0p (CS4208 Analog = headphones),
                pcm2p (CS4208 Speaker = 4ch TDM)      <- no pcm1p: no S/PDIF device
default sink    input.MacBook_Speaker
sinks           input.MacBook_Speaker                  2ch, the EQ sink you control
                MacBook_Speaker_Raw                    s16le 4ch 44100
                alsa_output.pci-0000_00_1b.0.playback.0.0   headphones
TDM stream      S16_LE / 44100 / 4 ch, state RUNNING, owner = pipewire
node 0x0a       Converter: stream=5, "Digital: Enabled Non-Copyright", Power D0
node 0x02       stream=0 while headphones are closed; takes its own tag when open
registers       0x0a STREAM_FORMAT = 0x4013
                0x0a CVT_CHAN_COUNT (0x72D) = 0x3
                0x24 TDM_ENABLE = 0x1
                0x1d PIN_WIDGET_CTRL = 0x40
coef 0x1f       0x0   (= PLL locked)
coef image      == the EFI image (0 mismatches in tools/coefcheck.py)
mixer           only card-level "Headphone Jack", "Mic Jack", phantom jacks.
                There are NO IEC958 controls any more - if you see them, the
                digital-out PCM is back (cause 4 regression)
```

---

## 4. Failure → cause

| What you see | Cause | Do |
|---|---|---|
| Silent, all state above correct, `coef 0x1f = 0x0` | cause 4 or 5 not applied (old module?) | check §1(b), rebuild: `sudo bash dkms.sh` then reboot |
| Silent, `coef 0x1f = 0x400` | clock latch (cause 1/3) | `sudo bash resume_recover.sh` (heal) |
| `0x0a` and `0x02` share a stream tag | cause 4 | pull in the current `patch_cirrus/cs420x.c` |
| `CVT_CHAN_COUNT = 0x0` | cause 5 | pull in the current `patch_cirrus_a1534_pcm.h` |
| Sound dies exactly when headphones are plugged/unplugged | cause 4 | as above; also check the jack watcher unit is running |
| Card present but **no** CS4208 codec / "no codecs initialized" | enumeration wedge (cause 2) | confirm `single_cmd=1` is in the initramfs, reboot |
| `disagrees about version of symbol snd_hda_gen_spec_init` in dmesg | stale initramfs / clashing modules | see below |
| Works, then dies after a few minutes with the mic in use | ADC clock-domain disturbance | the mic is disabled for this reason; stop whatever opened `pcm0c` (`cat /proc/asound/card1/pcm0c/sub0/status`) |
| Works until suspend, silent after resume | S3 re-latches the clock | `mb81-resume-recover.service`; by hand `sudo bash resume_recover.sh` |
| Sinks and streams perfect, one app silent | the app is corked | reload the tab / restart the app |

---

## Stale or clashing modules

The patched modules must come from `/lib/modules/$(uname -r)/updates/dkms/`, and
the **initramfs must have been rebuilt** — both the modules and the
`mb81-singlecmd.conf` softdep are baked in, and DKMS does not refresh the initrd
by itself.

```bash
modinfo -n snd-hda-codec-cs420x snd-hda-codec-generic snd-hda-intel
ls -la /lib/modules/$(uname -r)/updates/dkms/
# stale standalone copies in updates/ shadow updates/dkms/ - remove them:
ls /lib/modules/$(uname -r)/updates/*.ko* 2>/dev/null

# rebuild + reinstall everything, then reboot
cd macbook8.1-speakers && sudo bash dkms.sh
```

If `snd_hda_codec_generic` wins the bind instead of the patched `cs420x`, the card
still appears and looks healthy but the speaker is silent — the softdep in
`mb81-singlecmd.conf` (baked into the initramfs) is what prevents that.

---

## The heal (when nothing else applies)

```bash
sudo bash resume_recover.sh
```

Unbinds the controller, unloads the HDA stack, replays the EFI codec state
driverlessly via PCI MMIO (`efi_recover.py`, which also does a D3hot→D0 cycle to
clear a latched clock fault), re-attaches the patched driver, prints
`coef 0x1f` (want `0x0000`), restarts PipeWire and sets the default sink. Takes
~15 s. **Restart the browser afterwards** — it restarts PipeWire.

Use it for: `coef 0x1f = 0x400`, unknown failures, and as the manual form of the
suspend/resume recovery.

---

## Expected, harmless messages

Do not chase these:

- **`snd_hda_intel ... spurious response`** — normal with `single_cmd=1`. The
  CS4208 returns a stray response during enumeration and `hda-verb` reads; the
  values returned are still correct.
- **`spa.alsa: hw:1,0p: Channels doesn't match (requested 64, got 2)`** — SPA
  probing the raw PCM; harmless.
- **`Failed to sign module`** — DKMS could not sign for Secure Boot (usually a
  `sign-file`/OpenSSL mismatch). Modules load with Secure Boot off; with it on
  they will be rejected. See `PORTING.md`.
- **`Deprecated feature: CLEAN`** in old DKMS versions — this repo no longer
  uses a `CLEAN=` key, so this only appears with a stale DKMS package.

---

## Do NOT do these

They all blew up in this project's history; each one either writes to the
speaker converter `0x0a` or replaces good EFI state with saved state:

- **`amixer cset` on IEC958 / `hda-verb … 0x0a SET_DIGI_CONVERT_*`.** This is
  what an old udev workaround (from upstream issue #8, about the *stock* parser)
  did at every boot: it glitched the TDM serializer into silence. With the fix
  applied those controls do not even exist — if you see them again, the digital
  PCM is back.
- **Unmasking `alsa-restore.service` / restoring `/var/lib/alsa/asound.state`.**
  Saved mixer state written on top of the codec is what put the machine here in
  the first place. `install.sh` masks `alsa-restore`, `alsa-state` and
  `alsa-utils` and deletes the state file; `install.sh -r` puts them back.
- **Adding extra "fix-up" writes to converter `0x0a`.** The only writes that
  belong there are the ones EFI makes (see `efi_recover.py replay_regs()`); the
  channel-count write added by the driver is the one exception, and it mirrors
  EFI. Extra writes have latched bad state before.
- **Re-enabling the microphone** and expecting no consequences. The ADC shares
  the clock domain the TDM path uses. Untested; the heal is the likely answer.

---

## Reference: what EFI writes to the codec

For background, the sequence that `efi_recover.py` replays (i.e. EFI's own
working state) ends with the speaker converter like this:

```
0x70D = 0x11      DIGI_CONVERT_1
0x70E = 0x01      DIGI_CONVERT_2
0x72D = 0x03      CVT_CHAN_COUNT = 4 channels   <- the driver used to never write this
STREAM_FORMAT = 0x4013                          <- 44.1 kHz / 16-bit / 4 channels
0x24 TDM_ENABLE = 0x1
pin 0x1d -> OUT
```

Replay it by hand with `sudo bash resume_recover.sh`; read it with
`sudo python3 tools/coefcheck.py`.
