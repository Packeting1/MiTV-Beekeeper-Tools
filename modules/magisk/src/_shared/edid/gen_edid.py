"""Build patched copies of the TV's GPro EDID files.

HDMI stock EDIDs already advertise HDR10, HLG and HDR10+; HDMI patches are the LLDV bit
and, on the FreeSync variants, the cs_eotf capability bits.

DP stock EDIDs have no Dolby or HDR10+ block and only advertise HDR10 (no HLG), so the
patches below can add each of them independently:

  l = LLDV            HDMI: set the Dolby VSVDB LLDV bit.  DP: insert the Dolby VSVDB.
  a = DP audio        DP: copy the audio descriptors of the HDMI 2.1 ports.
  p = DP HDR10+       DP: insert the HDR10+ VSVDB used by the HDMI EDIDs.
  g = DP HLG          DP: add the HLG EOTF bit to the HDR Static Metadata block.
  c = cs_eotf         Files with an AMD VSDB: add the FreeSync 2 HDR EOTF / local
                      dimming capability bits (0x60 -> 0x6F, 0x24 -> 0x2F).
  v = DP video modes  DP: add the HDMI-only 1080p24/25/30 and 4K24/25/30 VICs.
  x = DP xvYCC        DP: add xvYCC601/709 to the Colorimetry block.
  f = FreeSync/VRR    HDMI non-FreeSync: add the AMD VSDB + HDMI Forum VRR.
                      DP Standard: add an AMD VSDB (48-120 Hz).
  m = HDR10 peak      All files: raise the HDR Static Metadata max luminance from 1015 to the
                      1600 nits of the Dolby VSVDB (max CV 139 -> 160).
  v22 = HDR Vivid 2022  HDMI: insert the 2022 VS-VDB (length 14).
  v25 = HDR Vivid 2025  HDMI: insert the 2025 VS-VDB (length 27).

States are numbered by a feature bitmask (files are s<mask>_<name>):
  bit0 LLDV, bit1 DP audio, bit2 DP HDR10+, bit3 DP HLG, bit4 cs_eotf,
  bit5 DP video modes, bit6 DP xvYCC, bit7 FreeSync/VRR,
  bit8 HDR Vivid 2022, bit9 HDR Vivid 2025 (8 and 9 are mutually exclusive),
  bit10 HDR10 peak luminance.
Each Magisk module moves files by toggling its own bit, see edid_lib.sh.

The old LLDV module wrote LLDV+HDR10+ into the DP EDIDs.  That content is exactly s5
(s7 with DP audio), so installing the split modules over the old one is recognized as
"already applied" and needs no migration.
"""

import hashlib
import os
import sys

OUT = os.path.dirname(os.path.abspath(__file__))

DV_HDR = bytes([0xEB, 0x01, 0x46, 0xD0, 0x00])
DV_BLOCK = bytes.fromhex("eb0146d0004d0a9f5898aa5c")
# 50 * 2^(160/32) = 1600 nits; the Dolby VSVDB target max (v2 index 19, PQ 3290) is 1604.7 nits
PEAK_CV = 0xA0
HDR10P_BLOCK = bytes.fromhex("e5018b849001")
HDR10P_OUI = bytes.fromhex("8b8490")
AMD_OUI = bytes.fromhex("1a0000")

STATE_COUNT = 2048  # 11 feature bits, see edid_lib.sh
VIC_EXTRA = (32, 33, 34, 93, 94, 95, 97)
HF_OUI = bytes.fromhex("d85dc4")
AMD_DP_STANDARD_BLOCK = bytes.fromhex("6f1a0000030b307800608b0473047800")
VIVID_OUI = bytes.fromhex("037504")
VIVID_2022 = bytes.fromhex("ee0103750401010024f4000100c000")
VIVID_2025 = bytes.fromhex("fb0103750401010024f4000100c000" + "00" * 13)


def fix_sum(blk):
    blk[127] = (-sum(blk[:127])) & 0xFF


def cta_blocks(d):
    for b in range(1, len(d) // 128):
        if d[b * 128] == 0x02:
            yield b


def insert_in_block(d, bi, add):
    """Insert `add` before the DTDs of CTA block `bi`; padding absorbs the growth."""
    d = bytearray(d)
    blk = d[bi * 128 : (bi + 1) * 128]
    assert blk[0] == 0x02
    off = blk[2]
    n = len(add)
    assert not any(blk[127 - n : 127]), "not enough free space"
    new = bytearray(blk[:off]) + add + blk[off : 127 - n] + b"\x00"
    new[2] = off + n
    fix_sum(new)
    assert len(new) == 128 and sum(new) % 256 == 0
    d[bi * 128 : (bi + 1) * 128] = new
    return bytes(d)


def insert_at(d, bi, pos, add):
    """Insert `add` at an arbitrary position inside CTA block `bi`."""
    d = bytearray(d)
    blk = d[bi * 128 : (bi + 1) * 128]
    off = blk[2]
    n = len(add)
    assert not any(blk[127 - n : 127]), "not enough free space"
    new = bytearray(blk[:pos]) + add + blk[pos : 127 - n] + b"\x00"
    new[2] = off + n
    fix_sum(new)
    d[bi * 128 : (bi + 1) * 128] = new
    return bytes(d)


def insert_block(d, add):
    return insert_in_block(d, 1, add)


def patch_lldv_hdmi(d):
    d = bytearray(d)
    hits = 0
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if bytes(blk[i : i + 5]) == DV_HDR:
                assert ln == 11
                p = i + 5 + 2
                assert blk[p] in (0x9E, 0x9A), hex(blk[p])
                blk[p] |= 1
                fix_sum(blk)
                d[b * 128 : (b + 1) * 128] = blk
                hits += 1
            i += 1 + ln
    assert hits == 1, hits
    return bytes(d)


def patch_lldv_dp(d):
    return insert_block(d, DV_BLOCK)


def sad_block(d):
    """The Short Audio Descriptor data block (tag 1) of the first CTA block, header byte included."""
    blk = d[128:256]
    i = 4
    while i < blk[2]:
        ln = blk[i] & 31
        if blk[i] >> 5 == 1:
            return bytes(blk[i : i + 1 + ln])
        i += 1 + ln
    raise AssertionError("no SAD block")


def patch_audio(d, sads):
    """Replace the SAD block with `sads`, shifting everything after it; the freed padding absorbs the growth."""
    d = bytearray(d)
    blk = d[128:256]
    assert blk[0] == 0x02
    off = blk[2]
    ndtd = blk[3] & 0x0F
    blocks, i = [], 4
    while i < off:
        ln = blk[i] & 31
        b = bytes(blk[i : i + 1 + ln])
        blocks.append(sads if b[0] >> 5 == 1 else b)
        i += 1 + ln
    data = b"".join(blocks)
    dtds = bytes(blk[off : off + 18 * ndtd])
    assert not any(blk[off + 18 * ndtd : 127]), "unexpected data after the DTDs"
    body = bytes(blk[:4]) + data + dtds
    assert len(body) <= 127, "not enough free space"
    new = bytearray(body.ljust(128, b"\x00"))
    new[2] = 4 + len(data)
    fix_sum(new)
    d[128:256] = new
    return bytes(d)


def patch_hdr10plus(d):
    return insert_block(d, HDR10P_BLOCK)


def has_hdr10plus(d):
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if blk[i] >> 5 == 7 and bytes(blk[i + 1 : i + 4]) == HDR10P_OUI:
                return True
            i += 1 + ln
    return False


def ext_block(d, ext_tag):
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if blk[i] >> 5 == 7 and i + 1 < blk[2] and blk[i + 1] == ext_tag:
                return b, i, ln
            i += 1 + ln
    raise AssertionError("no extended tag %d block" % ext_tag)


def hdr_eotf(d):
    try:
        b, i, _ = ext_block(d, 6)
    except AssertionError:
        return None
    return d[b * 128 + i + 2]


def patch_hlg(d):
    d = bytearray(d)
    b, i, _ = ext_block(d, 6)
    assert d[b * 128 + i + 2] & 0x08 == 0, "HLG is already advertised"
    d[b * 128 + i + 2] |= 0x08
    blk = d[b * 128 : (b + 1) * 128]
    fix_sum(blk)
    d[b * 128 : (b + 1) * 128] = blk
    return bytes(d)


def hdr_peak(d):
    try:
        b, i, ln = ext_block(d, 6)
    except AssertionError:
        return None
    return d[b * 128 + i + 4] if ln >= 4 else None


def patch_peak(d):
    d = bytearray(d)
    b, i, _ = ext_block(d, 6)
    d[b * 128 + i + 4] = PEAK_CV
    blk = d[b * 128 : (b + 1) * 128]
    fix_sum(blk)
    d[b * 128 : (b + 1) * 128] = blk
    return bytes(d)


def video_block(d):
    blk = d[128:256]
    i = 4
    while i < blk[2]:
        ln = blk[i] & 31
        if blk[i] >> 5 == 2:
            return i, ln
        i += 1 + ln
    raise AssertionError("no video block")


def vics_for(name):
    return () if "DualMode" in name else VIC_EXTRA


def video_vics(d):
    blk = d[128:256]
    i, ln = video_block(d)
    return {v & 0x7F for v in blk[i + 1 : i + 1 + ln]}


def patch_video_modes(d, vics):
    i, ln = video_block(d)
    have = video_vics(d)
    add = bytes(v for v in sorted(vics) if v not in have)
    if not add:
        return d
    assert ln + len(add) <= 31
    d = bytearray(d)
    blk = d[128:256]
    off = blk[2]
    n = len(add)
    assert not any(blk[127 - n : 127]), "not enough free space"
    new = bytearray(blk[: i + 1 + ln]) + add + blk[i + 1 + ln : 127 - n] + b"\x00"
    new[2] = off + n
    new[i] = (new[i] & 0xE0) | (ln + n)
    fix_sum(new)
    d[128:256] = new
    return bytes(d)


def color_flags(d):
    try:
        b, i, _ = ext_block(d, 5)
    except AssertionError:
        return None
    return d[b * 128 + i + 2]


def patch_colorimetry(d):
    d = bytearray(d)
    b, i, ln = ext_block(d, 5)
    assert ln >= 3
    d[b * 128 + i + 2] |= 0x03
    blk = d[b * 128 : (b + 1) * 128]
    fix_sum(blk)
    d[b * 128 : (b + 1) * 128] = blk
    return bytes(d)


def find_amd(d):
    """The first AMD VSDB (tag 3, OUI 00-00-1A) in the CTA blocks, if present."""
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if blk[i] >> 5 == 3 and bytes(blk[i + 1 : i + 4]) == AMD_OUI:
                return b, i, ln
            i += 1 + ln
    return None


def cs_eotf(d, hit):
    b, i, _ = hit
    return d[b * 128 + i + 9]


def patch_cs_eotf(d):
    """OR the FreeSync 2 HDR EOTF / local-dimming bits into the AMD VSDB."""
    d = bytearray(d)
    hit = find_amd(d)
    assert hit
    b, i, ln = hit
    assert ln >= 9, ln
    blk = d[b * 128 : (b + 1) * 128]
    blk[i + 9] |= 0x0F
    fix_sum(blk)
    d[b * 128 : (b + 1) * 128] = blk
    return bytes(d)


def missing_vics(d, vics):
    have = video_vics(d)
    return any(v not in have for v in vics)


def find_hf_vsdb(d):
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if blk[i] >> 5 == 3 and bytes(blk[i + 1 : i + 4]) == HF_OUI:
                return b, i, ln
            i += 1 + ln
    return None


def patch_hf_vrr(d, vmin, vmax):
    b, i, ln = find_hf_vsdb(d)
    assert b == 1
    if ln >= 10:
        d = bytearray(d)
        blk = d[b * 128 : (b + 1) * 128]
        blk[i + 9] = vmin
        blk[i + 10] = vmax
        fix_sum(blk)
        d[b * 128 : (b + 1) * 128] = blk
        return bytes(d)
    d = bytearray(insert_at(d, b, i + 1 + ln, bytes([vmin, vmax])))
    blk = d[b * 128 : (b + 1) * 128]
    blk[i] = (blk[i] & 0xE0) | (ln + 2)
    fix_sum(blk)
    d[b * 128 : (b + 1) * 128] = blk
    return bytes(d)


def freesync_source(name):
    if "_DualMode_" in name:
        return name.replace("_DualMode_", "_DualMode_FreeSync_", 1)
    if "_Enhanced_" in name:
        return name.replace("_Enhanced_", "_FreeSync_", 1)
    return None


def patch_freesync(d, name, amd_blocks):
    if find_amd(d):
        return d
    if name == "GPro_DP_Standard_ver6.0.bin":
        return insert_in_block(d, 1, AMD_DP_STANDARD_BLOCK)
    src = freesync_source(name)
    assert src in amd_blocks, src
    d = insert_in_block(d, 2, amd_blocks[src])
    vmin, vmax = (0x70, 0x40) if "DualMode" in name else (0x30, 0xA0)
    return patch_hf_vrr(d, vmin, vmax)


def has_vivid(d):
    for b in cta_blocks(d):
        blk = d[b * 128 : (b + 1) * 128]
        i = 4
        while i < blk[2]:
            ln = blk[i] & 31
            if blk[i] >> 5 == 7 and bytes(blk[i + 1 : i + 4]) == VIVID_OUI:
                return True
            i += 1 + ln
    return False


def patch_hdr_vivid(d, block):
    if has_vivid(d):
        return d
    return insert_in_block(d, 2, block)


def supported(name, d):
    """The feature bits that make sense for this file."""
    is_dp = name.startswith("GPro_DP")
    amd = find_amd(d)
    free = amd is None and (
        name == "GPro_DP_Standard_ver6.0.bin"
        or (name.startswith("GPro_HDMI") and "Standard" not in name and "FreeSync" not in name)
    )
    bits = 1  # LLDV is available for every HDMI/DP file
    if is_dp:
        bits |= 2  # audio can always be copied to DP
        if not has_hdr10plus(d):
            bits |= 4
        eotf = hdr_eotf(d)
        if eotf is not None and eotf & 0x08 == 0:
            bits |= 8
        if missing_vics(d, vics_for(name)):
            bits |= 32
        flags = color_flags(d)
        if flags is not None and flags & 0x03 != 0x03:
            bits |= 64
    if amd and amd[2] >= 9 and cs_eotf(d, amd) & 0x0F != 0x0F:
        bits |= 16
    elif free:
        bits |= 16
    if free:
        bits |= 128
    if name.startswith("GPro_HDMI") and "Standard" not in name and not has_vivid(d):
        bits |= 256 | 512
    peak = hdr_peak(d)
    if peak is not None and peak != PEAK_CV:
        bits |= 1024
    return bits


def build_state(d, mask, name, sads, amd_blocks):
    x = d
    if mask & 1:
        x = patch_lldv_dp(x) if name.startswith("GPro_DP") else patch_lldv_hdmi(x)
    if mask & 2:
        x = patch_audio(x, sads)
    if mask & 4:
        x = patch_hdr10plus(x)
    if mask & 8:
        x = patch_hlg(x)
    if mask & 32:
        x = patch_video_modes(x, vics_for(name))
    if mask & 64:
        x = patch_colorimetry(x)
    if mask & 128:
        x = patch_freesync(x, name, amd_blocks)
    if mask & 16:
        x = patch_cs_eotf(x)
    if mask & 256:
        x = patch_hdr_vivid(x, VIVID_2022)
    elif mask & 512:
        x = patch_hdr_vivid(x, VIVID_2025)
    if mask & 1024:
        x = patch_peak(x)
    return x


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: gen_edid.py <directory with the TV's stock GPro_HDMI*/GPro_DP* EDID files>")
    src = sys.argv[1]
    files = sorted(f for f in os.listdir(src) if f.startswith(("GPro_HDMI", "GPro_DP")))
    # DP gets the audio capabilities of the HDMI 2.1 ports (ver6.0, identical in all their files);
    # HDMI 3/4 are HDMI 2.0 ports with stereo LPCM only
    hdmi_sads = {
        sad_block(open(os.path.join(src, f), "rb").read()) for f in files if f.startswith(("GPro_HDMI1", "GPro_HDMI2"))
    }
    assert len(hdmi_sads) == 1
    sads = hdmi_sads.pop()
    amd_blocks = {}
    for f in files:
        d0 = open(os.path.join(src, f), "rb").read()
        hit = find_amd(d0)
        if hit:
            b, i, ln = hit
            amd_blocks[f] = d0[b * 128 + i : b * 128 + i + 1 + ln]
    stale = {"o", "n", "a", "b"} | {"s%d" % i for i in range(STATE_COUNT)}
    for old in os.listdir(OUT):
        if old.endswith(".bin") and old.split("_", 1)[0] in stale:
            os.remove(os.path.join(OUT, old))
    rows = []
    for f in files:
        d = open(os.path.join(src, f), "rb").read()
        amd = find_amd(d)
        valid = supported(f, d)
        states = {}
        for mask in range(STATE_COUNT):
            if mask & ~valid:
                continue
            if (mask & 256) and (mask & 512):
                continue
            if (mask & 16) and amd is None and not (mask & 128):
                continue
            states[mask] = build_state(d, mask, f, sads, amd_blocks)
            assert len(states[mask]) == len(d)
            for blk in range(len(states[mask]) // 128):
                assert sum(states[mask][blk * 128 : (blk + 1) * 128]) % 256 == 0, (f, mask, blk)
            open(os.path.join(OUT, "s%d_%s" % (mask, f)), "wb").write(states[mask])
        rows.append([f] + [hashlib.sha256(states[m]).hexdigest() if m in states else "-" for m in range(STATE_COUNT)])
    with open(os.path.join(OUT, "list"), "w", newline="\n") as fh:
        for r in rows:
            fh.write(" ".join(r) + "\n")
    print(len(rows), "files")


if __name__ == "__main__":
    main()
