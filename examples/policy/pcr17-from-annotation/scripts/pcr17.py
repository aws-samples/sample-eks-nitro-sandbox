#!/usr/bin/env python3
"""Compute the PCR17 a Nitro sandbox measures from a sandbox.amazonaws.com/policy value.

Needs no cluster and no AWS access: Python 3 and its standard library only.

    ./pcr17.py "$(kubectl get pod NAME -o jsonpath='{.metadata.annotations.sandbox\\.amazonaws\\.com/policy}')"
    ./pcr17.py --file annotation.b64
    ./pcr17.py --no-annotation                  # an isolated pod with no annotation
    ./pcr17.py --file annotation.b64 --expect <96 hex characters>   # exit 0 on match, 1 on mismatch
    ./pcr17.py --file annotation.b64 --explain  # show each step

What it reproduces, step by step, from the Nitro sandbox runtime source:

1. The shim base64-decodes the annotation (standard alphabet, padding required, no
   whitespace, no stray trailing bits), and gunzips the result when it starts with the gzip
   magic bytes 1f 8b (the gzip stream must be complete). Otherwise it uses the decoded bytes
   as they are. The result must be valid UTF-8. An empty result is the permit-all envelope.
2. The guest agent parses that text as the policy envelope (a version that is an unsigned
   32-bit integer, an admission_policy and a runtime_policy, without a duplicate of those
   keys), and
   refuses the pod when it does not parse. The agent also checks
   that both policies are valid Cedar; this script does not, so it can print a value for an
   envelope the agent would refuse.
   It measures the text exactly as received: it does not re-serialize it.
3. The extend data is SHA-384 of the envelope JSON (the bytes after steps 1 and 2). The
   register's contents before the extend are 48 bytes of 0x00, and an extend sets
   register = SHA-384(register || extend data), so
   PCR17 = SHA-384(48 bytes of 0x00 || SHA-384(envelope JSON)).

An isolated pod with no annotation is measured as one fixed envelope (PERMIT_ALL below).
A confidential pod with no annotation is refused, so it has no PCR17 to compute.

shortcut: this script is stricter than the agent in a few corners (an envelope in array form,
a duplicate key or lone surrogate inside an unknown field); it refuses those, so it never
prints a value for a pod that cannot start. Loosen it if you need to compute those.
shortcut: this reproduces the measurement of one extend. Nothing in the runtime extends
PCR17 a second time, so the value read from an attestation document is this value; if a
future runtime extends more, this script's output stops matching and the test below says so.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import json
import sys
import zlib

# The envelope the guest agent substitutes for an empty one (isolated pods with no policy
# annotation). Byte for byte.
PERMIT_ALL = (
    '{"version":1,'
    '"admission_policy":"permit(principal, action, resource);",'
    '"runtime_policy":"permit(principal, action, resource);"}'
)
# The shim refuses a policy that decompresses to more than this.
MAX_DECOMPRESSED = 4 * 1024 * 1024
REGISTER_START = bytes(48)


class PolicyError(ValueError):
    """The annotation is one the sandbox would refuse, so no PCR17 is measured."""


def _no_duplicates(pairs: list[tuple[str, object]]) -> dict:
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise PolicyError("policy envelope has a duplicate key")
    return dict(pairs)


def _no_constant(name: str) -> None:
    raise PolicyError(f"policy envelope has {name}, which is not JSON")


def _parse_int(token: str) -> int | float:
    # serde_json reads "-0" as a float, which a u32 refuses; 11 or more characters is past a u32
    # anyway, and int() refuses more than 4300 digits. A float is never a valid version.
    return -0.0 if token == "-0" or len(token) > 10 else int(token)


def envelope_from_annotation(annotation: str) -> str:
    """The exact envelope text the agent measures for an annotation value."""
    try:
        raw = base64.b64decode(annotation, validate=True)
    except (binascii.Error, ValueError) as err:
        raise PolicyError(f"annotation is not valid base64: {err}") from err
    if base64.b64encode(raw).decode("ascii") != annotation:
        raise PolicyError("annotation is not canonical base64 (non-zero trailing bits)")
    if raw.startswith(b"\x1f\x8b"):
        decoder = zlib.decompressobj(wbits=31)
        try:
            raw = decoder.decompress(raw, MAX_DECOMPRESSED + 1)
        except zlib.error as err:
            raise PolicyError(f"annotation is not valid gzip: {err}") from err
        if not decoder.eof:
            raise PolicyError("annotation is a truncated gzip stream")
        if len(raw) > MAX_DECOMPRESSED:
            raise PolicyError(f"policy is larger than {MAX_DECOMPRESSED} bytes once decompressed")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as err:
        raise PolicyError(f"policy envelope is not valid UTF-8: {err}") from err
    if text == "":
        return PERMIT_ALL
    try:
        envelope = json.loads(text, object_pairs_hook=_no_duplicates, parse_constant=_no_constant, parse_int=_parse_int)
        json.dumps(envelope, ensure_ascii=False).encode("utf-8")  # refuses a lone surrogate escape
    except (json.JSONDecodeError, UnicodeEncodeError, RecursionError) as err:
        raise PolicyError(f"policy envelope is not valid JSON: {err}") from err
    if not (
        isinstance(envelope, dict)
        and type(envelope.get("version")) is int
        and 0 <= envelope["version"] <= 0xFFFFFFFF
        and isinstance(envelope.get("admission_policy"), str)
        and isinstance(envelope.get("runtime_policy"), str)
    ):
        raise PolicyError("policy envelope needs a numeric version and string admission_policy and runtime_policy")
    return text


def pcr17_from_envelope(envelope: str) -> bytes:
    extend_data = hashlib.sha384(envelope.encode("utf-8")).digest()
    return hashlib.sha384(REGISTER_START + extend_data).digest()


def pcr17_from_annotation(annotation: str) -> str:
    return pcr17_from_envelope(envelope_from_annotation(annotation)).hex()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("annotation", nargs="?", help="the annotation value")
    source.add_argument("--file", help="read the annotation value from a file ('-' for stdin)")
    source.add_argument(
        "--no-annotation",
        action="store_true",
        help="an isolated pod with no policy annotation (the fixed permit-all envelope)",
    )
    parser.add_argument("--expect", help="compare with this PCR17 (hex); exit 1 on mismatch")
    parser.add_argument("--explain", action="store_true", help="print each step")
    args = parser.parse_args(argv)

    try:
        if args.no_annotation:
            envelope = PERMIT_ALL
        else:
            value = args.annotation
            if args.file is not None:
                value = sys.stdin.read() if args.file == "-" else open(args.file, encoding="utf-8").read()
                # A file or a pipe ends in a newline the annotation does not carry.
                value = value.strip("\r\n")
            envelope = envelope_from_annotation(value or "")
    except (ValueError, OSError) as err:  # PolicyError and UnicodeDecodeError are ValueErrors
        print(f"error: {err}", file=sys.stderr)
        return 2

    extend_data = hashlib.sha384(envelope.encode("utf-8")).digest()
    pcr17 = pcr17_from_envelope(envelope).hex()
    if args.explain:
        print(f"envelope JSON bytes:   {len(envelope.encode('utf-8'))}")
        print(f"envelope JSON sha384:  {extend_data.hex()}")
        print(f"register before:       {REGISTER_START.hex()}")
        print(f"PCR17:                 {pcr17}")
    else:
        print(pcr17)
    sys.stdout.flush()
    if args.expect is not None:
        if args.expect.strip().lower() == pcr17:
            print("match", file=sys.stderr)
            return 0
        print(f"MISMATCH: the value above is not {args.expect.strip().lower()}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
