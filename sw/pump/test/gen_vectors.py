#!/usr/bin/env python3
"""Reference packets for sw/pump's host test (make pump-test), built independently of the C code
with Python's struct module and its own Internet checksum. Writes a C header of byte arrays:
requests the PC would send, and the exact replies pump must produce for them.

  gen_vectors.py OUT.h
"""
import struct
import sys

BOARD_MAC = bytes.fromhex("025a31000001")
BOARD_IP = "192.168.2.254"
PC_MAC = bytes.fromhex("00e04c680a0b")
PC_IP = "192.168.2.100"
BCAST = b"\xff" * 6


def ip4(s):
    return bytes(int(x) for x in s.split("."))


def csum(data):
    if len(data) % 2:
        data += b"\0"
    s = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


def eth(dst, src, etype, payload, pad=True):
    f = dst + src + struct.pack("!H", etype) + payload
    if pad and len(f) < 60:
        f += b"\0" * (60 - len(f))
    return f


def arp(op, sha, spa, tha, tpa):
    return struct.pack("!HHBBH", 1, 0x0800, 6, 4, op) + sha + ip4(spa) + tha + ip4(tpa)


def ipv4(src, dst, proto, payload, ident, ttl=64, flags=0x4000, fix_csum=True):
    h = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), ident, flags, ttl, proto, 0,
                    ip4(src), ip4(dst))
    if fix_csum:
        h = h[:10] + struct.pack("!H", csum(h)) + h[12:]
    return h + payload


def icmp_echo(typ, ident, seq, data):
    m = struct.pack("!BBHHH", typ, 0, 0, ident, seq) + data
    return m[:2] + struct.pack("!H", csum(m)) + m[4:]


def udp(src, dst, sport, dport, data, with_csum=True):
    h = struct.pack("!HHHH", sport, dport, 8 + len(data), 0)
    if with_csum:
        ph = ip4(src) + ip4(dst) + struct.pack("!BBH", 0, 17, 8 + len(data))
        c = csum(ph + h + data) or 0xFFFF
        h = h[:6] + struct.pack("!H", c)
    return h + data


def tput_payload(seq, off, t_us, plen):
    hdr = struct.pack("!IIII", 0x504D5031, seq, off, t_us)
    words = [((off // 4 + i) * 0x9E3779B1) & 0xFFFFFFFF for i in range((plen + 3) // 4)]
    return hdr + struct.pack("<%dI" % len(words), *words)[:plen]


def fnv1a64(b):
    h = 0xcbf29ce484222325
    for x in b:
        h ^= x
        h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


def main():
    v = {}
    # ARP: who-has 192.168.2.254 tell 192.168.2.100 -> reply
    v["arp_req"] = eth(BCAST, PC_MAC, 0x0806, arp(1, PC_MAC, PC_IP, b"\0" * 6, BOARD_IP))
    v["arp_rep"] = eth(PC_MAC, BOARD_MAC, 0x0806, arp(2, BOARD_MAC, BOARD_IP, PC_MAC, PC_IP))
    # ARP for another host: no reply
    v["arp_other"] = eth(BCAST, PC_MAC, 0x0806, arp(1, PC_MAC, PC_IP, b"\0" * 6, "192.168.2.1"))
    # our own gratuitous ARP / request for the PC (board ip_id irrelevant)
    v["arp_who_pc"] = eth(BCAST, BOARD_MAC, 0x0806, arp(1, BOARD_MAC, BOARD_IP, b"\0" * 6, PC_IP))

    # ping (Linux style: 56 data bytes), PC ip id 0x1234; board answers with ip id 0x0101
    data = bytes(range(0x10, 0x10 + 56))
    v["ping_req"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                        ipv4(PC_IP, BOARD_IP, 1, icmp_echo(8, 0x4D2, 7, data), 0x1234))
    v["ping_rep"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                        ipv4(BOARD_IP, PC_IP, 1, icmp_echo(0, 0x4D2, 7, data), 0x0101))
    # short ping with Ethernet padding beyond the IP length (must still be answered)
    d4 = b"abcd"
    v["ping_pad_req"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                            ipv4(PC_IP, BOARD_IP, 1, icmp_echo(8, 1, 1, d4), 0x55, flags=0) +
                            b"\xee" * 10, pad=False)
    v["ping_pad_rep"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                            ipv4(BOARD_IP, PC_IP, 1, icmp_echo(0, 1, 1, d4), 0x0102))
    # ping with a broken IP header checksum / to another IP / as a fragment / to broadcast
    good = ipv4(PC_IP, BOARD_IP, 1, icmp_echo(8, 2, 2, d4), 0x66)
    v["ping_badcsum"] = eth(BOARD_MAC, PC_MAC, 0x0800, good[:10] + b"\x12\x34" + good[12:])
    v["ping_otherip"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                            ipv4(PC_IP, "192.168.2.253", 1, icmp_echo(8, 2, 2, d4), 0x66))
    v["ping_frag"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                         ipv4(PC_IP, BOARD_IP, 1, icmp_echo(8, 2, 2, d4), 0x66, flags=0x2000))
    v["ping_bcast"] = eth(BCAST, PC_MAC, 0x0800,
                          ipv4(PC_IP, "192.168.2.255", 1, icmp_echo(8, 2, 2, d4), 0x66))
    bad_icmp = icmp_echo(8, 2, 2, d4)
    v["ping_badicmp"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                            ipv4(PC_IP, BOARD_IP, 1, bad_icmp[:2] + b"\0\1" + bad_icmp[4:], 0x67))
    v["ipv6"] = eth(BOARD_MAC, PC_MAC, 0x86DD, b"\x60" + b"\0" * 39)
    v["tcp_syn"] = eth(BOARD_MAC, PC_MAC, 0x0800, ipv4(PC_IP, BOARD_IP, 6, b"\0" * 20, 0x77))

    # control port: "start 6000\n" from 192.168.2.100:40000 -> "ok start 192.168.2.100:6000 ts"
    v["ctl_start"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                         ipv4(PC_IP, BOARD_IP, 17, udp(PC_IP, BOARD_IP, 40000, 5000, b"start 6000\n"),
                              0x88))
    msg = b"ok start 192.168.2.100:6000 ts"
    v["ctl_start_rep_sw"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                                ipv4(BOARD_IP, PC_IP, 17, udp(BOARD_IP, PC_IP, 5000, 40000, msg),
                                     0x0201))
    v["ctl_start_rep_hw"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                                ipv4(BOARD_IP, PC_IP, 17,
                                     udp(BOARD_IP, PC_IP, 5000, 40000, msg, with_csum=False),
                                     0x0201))
    u = udp(PC_IP, BOARD_IP, 40000, 5000, b"status")
    v["ctl_badudp"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                          ipv4(PC_IP, BOARD_IP, 17, u[:6] + b"\xde\xad" + u[8:], 0x89))
    v["ctl_nocsum"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                          ipv4(PC_IP, BOARD_IP, 17,
                               udp(PC_IP, BOARD_IP, 40001, 5000, b"status", with_csum=False), 0x8A))
    v["udp_closed"] = eth(BOARD_MAC, PC_MAC, 0x0800,
                          ipv4(PC_IP, BOARD_IP, 17, udp(PC_IP, BOARD_IP, 40000, 9999, b"x"), 0x8B))

    # stream datagram: headers + test header as pump builds them (UDP checksum 0, IP id 0x0301),
    # and the whole datagram with a software UDP checksum for the build_udp check
    seq, off, t_us, plen = 41, 1456 * 3, 0xDEADBEEF, 1456
    pay = tput_payload(seq, off, t_us, plen)
    v["tput_hdrs"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                         ipv4(BOARD_IP, PC_IP, 17, udp(BOARD_IP, PC_IP, 5004, 5004, pay,
                                                       with_csum=False), 0x0301))[:58]
    v["tput_full_sw"] = eth(PC_MAC, BOARD_MAC, 0x0800,
                            ipv4(BOARD_IP, PC_IP, 17, udp(BOARD_IP, PC_IP, 5004, 5004, pay), 0x0301))

    # Wikipedia's IPv4 header checksum example: checksum 0xb861
    v["wiki_iphdr"] = bytes.fromhex("450000730000400040110000c0a80001c0a800c7")

    seed = bytes(range(0xA0, 0xB0))
    h = fnv1a64(seed)
    mac = bytearray(((h >> (8 * (5 - i))) & 0xFF) for i in range(6))
    mac[0] = (mac[0] & 0xFC) | 2
    v["laa_seed"] = seed
    v["laa_mac"] = bytes(mac)

    out = ["/* generated by sw/pump/test/gen_vectors.py: do not edit */"]
    for k, b in v.items():
        out.append("static const unsigned char v_%s[%d] = {%s};" % (
            k, len(b), ",".join("0x%02x" % x for x in b)))
    out.append("#define TPUT_SEQ %du\n#define TPUT_OFF %du\n#define TPUT_TUS 0x%08Xu\n"
               "#define TPUT_PLEN %du" % (seq, off, t_us, plen))
    with open(sys.argv[1], "w") as f:
        f.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
