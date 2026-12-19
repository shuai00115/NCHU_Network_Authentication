#!/usr/bin/env python3
"""HISTORICAL: extract a captured Srun CHAP Name for pre-2026-12-18 validation.

The old fixed-token/411/43-byte interpretation is superseded by docs/09.
Do not use this helper to generate current names or publish captured secrets.
"""

import argparse
import base64
import hashlib
import json
import re
import struct
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent


def u16(b, o=0):
    return struct.unpack_from("<H", b, o)[0]


def u32(b, o=0):
    return struct.unpack_from("<I", b, o)[0]


def be16(b, o=0):
    return struct.unpack_from(">H", b, o)[0]


def parse_pcapng(path):
    data = Path(path).read_bytes()
    off = 0
    packets = []
    tsres = 6
    while off + 12 <= len(data):
        btype = u32(data, off)
        blen = u32(data, off + 4)
        if blen < 12 or off + blen > len(data):
            raise ValueError("bad pcapng block at offset %d" % off)
        body = data[off + 8:off + blen - 4]
        if btype == 1:  # Interface Description Block
            q = 8
            while q + 4 <= len(body):
                code, length = struct.unpack_from("<HH", body, q)
                q += 4
                if code == 0:
                    break
                value = body[q:q + length]
                q += (length + 3) & ~3
                if code == 9 and value:
                    tsres = value[0]
        elif btype == 6:  # Enhanced Packet Block
            iid = u32(body, 0)
            tsh, tsl = struct.unpack_from("<II", body, 4)
            caplen = u32(body, 12)
            packets.append((iid, tsh, tsl, body[20:20 + caplen]))
        off += blen
    return packets, tsres


def ethernet(pkt):
    if len(pkt) < 14:
        return None
    pos = 14
    etype = be16(pkt, 12)
    while etype in (0x8100, 0x88A8, 0x9100) and len(pkt) >= pos + 4:
        etype = be16(pkt, pos + 2)
        pos += 4
    return pkt, pos, etype


def ppp_payload(pkt):
    parsed = ethernet(pkt)
    if not parsed:
        return None
    raw, pos, etype = parsed
    if etype != 0x8864 or pos + 6 > len(raw):
        return None
    _vt, _code, _sid, plen = struct.unpack_from(">BBHH", raw, pos)
    pos += 6
    if pos >= len(raw):
        return None
    if raw[pos] & 1:  # Protocol Field Compression
        proto = raw[pos]
        pos += 1
    else:
        if pos + 2 > len(raw):
            return None
        proto = be16(raw, pos)
        pos += 2
    payload = raw[pos:pos + max(0, plen - 2)]
    return proto, payload, _sid


def find_chap_response(path):
    packets, tsres = parse_pcapng(path)
    responses = []
    successes = set()
    failures = set()
    for idx, (_iid, tsh, tsl, pkt) in enumerate(packets, 1):
        r = ppp_payload(pkt)
        if not r:
            continue
        proto, payload, sid = r
        if proto != 0xC223 or len(payload) < 5:
            continue
        code, pid, length = struct.unpack_from(">BBH", payload, 0)
        if code == 3:  # Success
            successes.add((sid, pid))
        elif code == 4:  # Failure
            failures.add((sid, pid))
        elif code == 2:  # Response
            value_size = payload[4]
            if value_size + 5 > length:
                continue
            name = payload[5 + value_size:length]
            epoch = ((tsh << 32) | tsl) * (10 ** (9 - tsres)) / 1e9
            responses.append({
                "frame": idx,
                "sid": sid,
                "id": pid,
                "name": name,
                "epoch": epoch,
            })
    if not responses:
        return None

    # Prefer a Response whose (session, id) later gets a Success.
    good = [r for r in responses
            if (r["sid"], r["id"]) in successes
            and (r["sid"], r["id"]) not in failures]
    if good:
        chosen = good[-1]
        chosen["matched_success"] = True
        return chosen

    chosen = responses[-1]
    chosen["matched_success"] = False
    return chosen


def main():
    default_pcap = SCRIPT_DIR.parent / "抓包02.pcapng"
    ap = argparse.ArgumentParser(description="Extract Srun CHAP Response Name")
    ap.add_argument("pcap", nargs="?", default=str(default_pcap))
    ap.add_argument("--out-dir", default=str(SCRIPT_DIR / ".secrets"))
    args = ap.parse_args()

    found = find_chap_response(args.pcap)
    if not found:
        print("ERROR: no CHAP Response found", file=sys.stderr)
        return 2

    if not found.get("matched_success"):
        print("WARNING: no matching CHAP Success found; using the last response.", file=sys.stderr)

    name = found["name"]
    try:
        text = name.decode("ascii")
    except UnicodeDecodeError:
        print("ERROR: CHAP Name is not ASCII", file=sys.stderr)
        return 3

    m = re.fullmatch(r"\{S4\}([0-9a-f]{5})\r\n([0-9a-f]{16})@(.+)", text)
    if not m:
        print("ERROR: CHAP Name does not match the S4 pattern", file=sys.stderr)
        print("length=%d hex=%s" % (len(name), name.hex()), file=sys.stderr)
        return 4

    counter, token, realm = m.groups()
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    b64_path = out_dir / "name.b64"
    b64_path.write_text(base64.b64encode(name).decode("ascii"), encoding="ascii")

    meta = {
        "source_pcap": str(Path(args.pcap).resolve()),
        "frame": found["frame"],
        "session_id": found["sid"],
        "chap_id": found["id"],
        "matched_success": found.get("matched_success", False),
        "name_len": len(name),
        "counter": counter,
        "token_len": len(token),
        "token_sha256_8": hashlib.sha256(token.encode("ascii")).hexdigest()[:8],
        "realm": realm,
    }
    (out_dir / "name.meta.json").write_text(
        json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    masked = "{S4}*****\r\n<16-hex-token>@" + realm
    print("OK")
    print("  source      : %s" % Path(args.pcap).name)
    print("  frame       : %d" % found["frame"])
    print("  session id  : %d" % found["sid"])
    print("  chap id     : %d" % found["id"])
    print("  success     : %s" % found.get("matched_success", False))
    print("  name length : %d (must be 43)" % len(name))
    print("  counter     : %s" % counter)
    print("  token length: %d" % len(token))
    print("  realm       : %s" % realm)
    print("  name        : %s" % masked)
    print("  wrote       : %s" % b64_path)
    print("  wrote       : %s" % (out_dir / "name.meta.json"))
    print()
    print("Next:")
    print("  .\\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode exact")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
