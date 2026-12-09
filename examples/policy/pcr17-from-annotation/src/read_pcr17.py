"""Print what a pod can see of its sandbox, and the PCR17 in its own attestation document.

Python 3 standard library only. setup.sh puts this file's text in the pod's `python3 -c`
argument, so there is no image to build. It runs as an unprivileged user.

The Nitro Secure Module (NSM) is the device at /dev/nsm. A request is CBOR in one buffer,
the answer is CBOR in another, and one ioctl carries both (the open-source Nitro Enclaves
NSM API, https://github.com/aws/aws-nitro-enclaves-nsm-api). The answer to an Attestation
request is a COSE_Sign1 structure [protected, unprotected, payload, signature]; the payload
is a CBOR map with the register values under "pcrs". This script only reads the value out
of the document its own pod's NSM returned. It does not verify the signature: a relying
party such as AWS KMS does that.
"""

import ctypes
import fcntl
import os
import re
import socket
import struct
import time

# _IOWR(0x0A, 0, struct nsm_message): two iovecs, so 32 bytes on a 64-bit kernel.
NSM_IOCTL = 0xC0200A00
RESPONSE_MAX = 0x3000

# {"Attestation": {"user_data": null, "nonce": null, "public_key": null}} in CBOR.
REQUEST = (
    b"\xa1\x6bAttestation\xa3"
    b"\x69user_data\xf6\x65nonce\xf6\x6apublic_key\xf6"
)


def decode(data, i=0):
    """Decode one CBOR item. Returns (value, next index). Enough for an attestation document."""
    head = data[i]
    major, info = head >> 5, head & 31
    i += 1
    if info == 31:  # indefinite length: the items run until a 0xff "break" byte
        items = []
        while data[i] != 0xFF:
            item, i = decode(data, i)
            items.append(item)
        if major == 5:
            items = dict(zip(items[::2], items[1::2]))
        return items, i + 1
    if info < 24:
        arg = info
    else:
        size = {24: 1, 25: 2, 26: 4, 27: 8}[info]
        arg = int.from_bytes(data[i : i + size], "big")
        i += size
    if major in (0, 1):
        return (arg if major == 0 else -1 - arg), i
    if major in (2, 3):
        raw = data[i : i + arg]
        return (raw if major == 2 else raw.decode()), i + arg
    if major == 4:
        items = []
        for _ in range(arg):
            item, i = decode(data, i)
            items.append(item)
        return items, i
    if major == 5:
        pairs = {}
        for _ in range(arg):
            key, i = decode(data, i)
            pairs[key], i = decode(data, i)
        return pairs, i
    if major == 6:  # a tag, such as COSE_Sign1's 18: the tagged item follows
        return decode(data, i)
    return {20: False, 21: True, 22: None}.get(arg), i


def attestation_document():
    request = ctypes.create_string_buffer(REQUEST, len(REQUEST))
    response = (ctypes.c_uint8 * RESPONSE_MAX)()
    # struct nsm_message { struct iovec request; struct iovec response; }
    message = bytearray(
        struct.pack(
            "PNPN",
            ctypes.addressof(request),
            len(REQUEST),
            ctypes.addressof(response),
            RESPONSE_MAX,
        )
    )
    with open("/dev/nsm", "r+b", buffering=0) as device:
        fcntl.ioctl(device, NSM_IOCTL, message)
    length = struct.unpack("PNPN", bytes(message))[3]
    answer, _ = decode(bytes(response[:length]))
    return answer["Attestation"]["document"]


def pcr(document, index):
    cose, _ = decode(document)
    payload, _ = decode(cose[2])
    return payload["pcrs"][index].hex()


print("kernel:  %s %s" % (os.uname().release, os.uname().version), flush=True)
print("disks:   %s" % " ".join(sorted(os.listdir("/sys/block"))), flush=True)
print("ifaces:  %s" % " ".join(sorted(os.listdir("/sys/class/net"))), flush=True)
addrs = sorted(set(re.findall(r"\d+\.\d+\.\d+\.\d+", open("/proc/net/fib_trie").read())) - {"0.0.0.0"})
print("addrs:   %s" % " ".join(a for a in addrs if not a.startswith("127.")), flush=True)
print("routes:  %d" % (len(open("/proc/net/route").read().splitlines()) - 1), flush=True)
try:
    socket.gethostbyname("aws.amazon.com")
    print("dns:     answer", flush=True)
except OSError:
    print("dns:     no answer", flush=True)
if os.path.exists("/dev/nsm"):
    print("PCR17:   %s" % pcr(attestation_document(), 17), flush=True)
else:
    print("PCR17:   no /dev/nsm in this pod", flush=True)
print("pcr17-reader-done", flush=True)
time.sleep(3600)
