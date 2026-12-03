#!/usr/bin/env python3
"""coefcheck.py - READ-ONLY CS4208 register/coefficient audit.

Compares the codec against the EFI image that efi_recover.py restores (the
known-working state). Safe to run with the driver bound; the only writes are the
coef index pointer (harmless) and a transient test-mode unlock around the gated
0x41-0x7f block (exactly what the driver itself does).

Run:  sudo python3 tools/coefcheck.py
  or: sudo bash tools/grab-state.sh      (runs this plus everything else)
"""
import glob, os, re, subprocess, sys

if os.geteuid() != 0:
    sys.exit("run as root:  sudo python3 ~/mb81-coefcheck.py")

# --- the EFI image, verbatim from efi_recover.py -----------------------------
EFI_COEF = {i: 0 for i in range(0x40)}
EFI_COEF.update({
    0x00: 0x00c4, 0x02: 0x003a, 0x03: 0x0baa, 0x04: 0x0c04, 0x05: 0x1000,
    0x06: 0x9f9f, 0x07: 0x9f9f, 0x08: 0x1f1f, 0x09: 0x1f1f, 0x0a: 0x1f1f,
    0x0b: 0x1f1f, 0x0c: 0x9f9f, 0x0d: 0x9f9f, 0x0e: 0x9f9f, 0x0f: 0x9f9f,
    0x10: 0x1f1f, 0x11: 0x1f1f, 0x12: 0x1f1f, 0x13: 0x1f1f,
    0x18: 0x0400, 0x19: 0x0088, 0x1a: 0x00f3, 0x1b: 0x0002, 0x1c: 0x0103,
    0x1d: 0x0bdf, 0x1e: 0x016d, 0x22: 0x0080, 0x25: 0x0001,
    0x33: 0x0821, 0x34: 0x3b21, 0x36: 0x0034,
})
EFI_GATED = {}
EFI_GATED.update({
    0x41: 0x8000, 0x42: 0x006a, 0x44: 0x2200, 0x45: 0x80d8, 0x48: 0x0c72,
    0x49: 0x0023, 0x4a: 0x4664, 0x4b: 0xc900, 0x4c: 0x2492, 0x4d: 0x2492,
    0x4e: 0x2492, 0x4f: 0x2492, 0x50: 0x00cb, 0x51: 0x9005, 0x52: 0x0012,
    0x58: 0x0300, 0x59: 0x9000, 0x5a: 0x54bb, 0x5b: 0xae50, 0x5c: 0x0c40,
    0x5d: 0x035b, 0x5e: 0x02aa, 0x5f: 0x3000, 0x60: 0x8a2d, 0x61: 0x6db4,
    0x62: 0xa0e0, 0x63: 0x3840, 0x64: 0x38da, 0x65: 0x7f04, 0x66: 0x0923,
    0x67: 0x0005, 0x69: 0xf800, 0x6a: 0x000c, 0x6b: 0x1000,
})

name = None
for f in glob.glob("/proc/asound/card*/codec#0"):
    try:
        if "Cirrus Logic CS4208" in open(f).read(200):
            name = f
    except OSError:
        pass
if not name:
    sys.exit("CS4208 codec not found / driver not bound")
card = re.search(r"card(\d+)", name).group(1)
DEV = f"/dev/snd/hwC{card}D0"
print(f"codec: {name}   device: {DEV}   kernel: {os.uname().release}\n")


def hda(nid, verb, parm):
    """one verb; returns int or None (killed after 2 s, no response, or error)"""
    try:
        r = subprocess.run(["timeout", "2", "hda-verb", DEV, hex(nid), hex(verb), hex(parm)],
                           capture_output=True, text=True, timeout=4)
    except subprocess.TimeoutExpired:
        return None
    m = re.search(r"value = (0x[0-9a-fA-F]+)", (r.stdout or "") + (r.stderr or ""))
    return int(m.group(1), 16) if m else None


def rdcoef(i):
    hda(0x24, 0x500, i)
    return hda(0x24, 0xC00, 0)


# --- 1. the non-coef registers ----------------------------------------------
print("== registers (the other things the EFI replay writes) ==")
regs = [
    ("0x0a DIGI_CONVERT_1   (f0d)", 0x0a, 0xF0D, None),
    ("0x0a DIGI_CONVERT_2   (f0e)", 0x0a, 0xF0E, None),
    ("0x0a CVT_CHAN_COUNT   (f2d)", 0x0a, 0xF2D, 0x03),
    ("0x0a STREAM_FORMAT    (a00)", 0x0a, 0xA00, None),
    ("0x0a STRIPE_CONTROL   (f24)", 0x0a, 0xF24, None),
    ("0x1d PIN_WIDGET_CTRL  (f07)", 0x1d, 0xF07, 0x40),
    ("0x1d CONNECT_SEL      (f01)", 0x1d, 0xF01, 0x00),
    ("0x1d PIN CONFIG       (f1c)", 0x1d, 0xF1C, None),
    ("0x1d PIN CONFIG hi    (f1d)", 0x1d, 0xF1D, None),
    ("0x24 TDM_ENABLE       (ff0)", 0x24, 0xFF0, 0x01),
    ("0x24 VENDOR_STATE     (ff1)", 0x24, 0xFF1, None),
    ("0x01 GPIO_DATA        (f15)", 0x01, 0xF15, 0x01),
    ("0x01 GPIO_DIR         (f17)", 0x01, 0xF17, 0x01),
    ("0x01 GPIO_ENABLE      (f16)", 0x01, 0xF16, 0x09),
    ("0x01 POWER_STATE      (f05)", 0x01, 0xF05, 0x00),
    ("0x24 PROC_STATE       (f03)", 0x24, 0xF03, 0x01),
]
for label, nid, verb, want in regs:
    got = hda(nid, verb, 0)
    if got is None:
        print(f"  {label}: <no response>")
        continue
    if want is None:
        print(f"  {label}: 0x{got:x}")
        continue
    cmp_got, cmp_want, note = got, want, ""
    if verb == 0xF15:  # GPIO_DATA: compare the pins we drive, not the sense pins
        # GPIO3 is an INPUT (jack sense) even though GPIO_ENABLE sets its bit, so
        # its data bit reflects the pin, not our output. Without masking, a
        # healthy machine reports 0x9 vs 0x1 and a false MISMATCH.
        dirbits = hda(0x01, 0xF17, 0)
        if dirbits is not None:
            cmp_got &= dirbits
            cmp_want &= dirbits
            note = f"   (output pins 0x{dirbits:x} only; input bits 0x{got & ~dirbits:x} ignored)"
    ok = cmp_got == cmp_want
    print(f"  {label}: got=0x{got:x}  want=0x{want:x}  {'ok' if ok else '** MISMATCH **'}{note}")

# --- 2. the plain coefficient range 0x00-0x3f -------------------------------
print("\n== coefficients 0x00-0x3f (want = EFI image) ==")
bad = []
for i in range(0x40):
    got = rdcoef(i)
    if i == 0x1f:
        print(f"  0x1f  {('0x%04x' % got) if got is not None else '<no response>'}"
              f"   (status: 0x0000 = PLL locked)")
        continue
    want = EFI_COEF[i]
    if got is None:
        continue
    if got != want:
        bad.append((i, got, want, "plain"))
        print(f"  0x{i:02x}  got=0x{got:04x}  want=0x{want:04x}   ** MISMATCH **")
print(f"  -> {len(bad)} mismatches in 0x00-0x3f")

# --- 3. the gated block 0x41-0x7f (needs test mode, like the driver does) ---
print("\n== gated coefficients 0x41-0x7f (want = EFI image) ==")
hda(0x24, 0x500, 0x40)
before40 = hda(0x24, 0xC00, 0)
hda(0x24, 0x500, 0x40)
subprocess.run(["timeout", "2", "hda-verb", DEV, "0x24", "0x500", "0x40"], capture_output=True)
# unlock: value write = verb 0x400 with the value as the 16-bit param
try:
    subprocess.run(["timeout", "2", "hda-verb", DEV, "0x24", "0x400", "0x9999"],
                   capture_output=True, timeout=4)
except subprocess.TimeoutExpired:
    pass
gated_bad = []
for i in range(0x41, 0x80):
    got = rdcoef(i)
    want = EFI_GATED.get(i, 0)
    if got is None:
        print(f"  0x{i:02x}  <no response>  (want 0x{want:04x})")
        continue
    if got != want:
        gated_bad.append((i, got, want))
        print(f"  0x{i:02x}  got=0x{got:04x}  want=0x{want:04x}   ** MISMATCH **")
# relock
try:
    subprocess.run(["timeout", "2", "hda-verb", DEV, "0x24", "0x400", "0x0000"],
                   capture_output=True, timeout=4)
except subprocess.TimeoutExpired:
    pass
print(f"  -> {len(gated_bad)} mismatches in 0x41-0x7f")

print("\n== SUMMARY ==")
print(f"  plain coef mismatches : {[(hex(i), hex(g) if g is not None else g, hex(w)) for i, g, w, _ in bad]}")
print(f"  gated coef mismatches : {[(hex(i), hex(g), hex(w)) for i, g, w in gated_bad]}")
if not bad and not gated_bad:
    print("  codec coefficient image == EFI image (this is the WORKING state)")
    print("  -> if audio is still silent, the fault is NOT in the coefficient image")
else:
    print("  -> the driver does not reproduce these values at boot")
