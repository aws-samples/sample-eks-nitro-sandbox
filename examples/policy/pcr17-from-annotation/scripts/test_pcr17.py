#!/usr/bin/env python3
"""Offline tests for pcr17.py: python3 -m unittest scripts/test_pcr17.py (or run this file).

The reference values come from openssl, not from pcr17.py's own hashing, so a mistake in
the script's transcript (the order, the register start, the hash) fails here. Each check
has an input it must accept and an input it must refuse.
"""

from __future__ import annotations

import base64
import gzip
import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pcr17  # noqa: E402

ENVELOPE = json.dumps(
    {"version": 1, "admission_policy": "permit(principal, action, resource);", "runtime_policy": "forbid(principal, action, resource);"},
    separators=(",", ":"),
)


def openssl_pcr17(envelope: bytes) -> str:
    """SHA-384(48 bytes of 0x00 || SHA-384(envelope)), computed by openssl."""
    inner = subprocess.run(["openssl", "dgst", "-sha384", "-binary"], input=envelope, capture_output=True, check=True).stdout
    out = subprocess.run(["openssl", "dgst", "-sha384", "-hex"], input=bytes(48) + inner, capture_output=True, check=True).stdout
    return out.decode().split("= ")[1].strip()


def annotation(envelope: str, level: int = 9) -> str:
    return base64.b64encode(gzip.compress(envelope.encode(), compresslevel=level)).decode()


def run_cli(*argv: str) -> tuple[int, str, str]:
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = pcr17.main(list(argv))
    return code, out.getvalue(), err.getvalue()


@unittest.skipUnless(shutil.which("openssl"), "openssl is the independent reference")
class Pcr17Test(unittest.TestCase):
    def test_matches_openssl(self) -> None:
        self.assertEqual(pcr17.pcr17_from_annotation(annotation(ENVELOPE)), openssl_pcr17(ENVELOPE.encode()))

    def test_no_annotation_is_the_permit_all_envelope(self) -> None:
        self.assertEqual(pcr17.pcr17_from_envelope(pcr17.PERMIT_ALL).hex(), openssl_pcr17(pcr17.PERMIT_ALL.encode()))
        code, out, _ = run_cli("--no-annotation")
        self.assertEqual((code, out.strip()), (0, openssl_pcr17(pcr17.PERMIT_ALL.encode())))

    def test_compression_is_transport_only(self) -> None:
        plain = base64.b64encode(ENVELOPE.encode()).decode()
        values = {pcr17.pcr17_from_annotation(a) for a in (plain, annotation(ENVELOPE, 1), annotation(ENVELOPE, 9))}
        self.assertEqual(len(values), 1)

    def test_changed_policy_changes_pcr17(self) -> None:
        changed = ENVELOPE.replace("forbid", "permit")
        self.assertNotEqual(pcr17.pcr17_from_annotation(annotation(ENVELOPE)), pcr17.pcr17_from_annotation(annotation(changed)))

    def test_same_policy_with_other_bytes_changes_pcr17(self) -> None:
        # The agent hashes the text as it received it, so key order and whitespace count.
        reordered = json.dumps(json.loads(ENVELOPE), sort_keys=True, separators=(",", ":"))
        spaced = json.dumps(json.loads(ENVELOPE))
        self.assertEqual(json.loads(reordered), json.loads(ENVELOPE))
        base = pcr17.pcr17_from_annotation(annotation(ENVELOPE))
        self.assertNotEqual(base, pcr17.pcr17_from_annotation(annotation(reordered)))
        self.assertNotEqual(base, pcr17.pcr17_from_annotation(annotation(spaced)))

    def test_expect_accepts_a_match_and_refuses_a_mismatch(self) -> None:
        value = annotation(ENVELOPE)
        good = openssl_pcr17(ENVELOPE.encode())
        code, _, err = run_cli(value, "--expect", good.upper())
        self.assertEqual((code, err.strip()), (0, "match"))
        bad = ("0" if good[0] != "0" else "1") + good[1:]
        code, _, err = run_cli(value, "--expect", bad)
        self.assertEqual(code, 1)
        self.assertIn("MISMATCH", err)

    def test_empty_annotation_is_the_permit_all_envelope(self) -> None:
        want = openssl_pcr17(pcr17.PERMIT_ALL.encode())
        for label, value in {"empty": "", "gzip of nothing": base64.b64encode(gzip.compress(b"")).decode()}.items():
            with self.subTest(label):
                self.assertEqual(pcr17.pcr17_from_annotation(value), want)

    def test_refuses_what_the_runtime_parser_refuses(self) -> None:
        def b64(text: str) -> str:
            return base64.b64encode(text.encode()).decode()

        # An envelope whose length leaves four spare bits in the last base64 group.
        padded = ENVELOPE
        while len(padded.encode()) % 3 != 1:
            padded += " "
        good = b64(padded)
        self.assertEqual(pcr17.pcr17_from_annotation(good), openssl_pcr17(padded.encode()))
        stem = good.rstrip("=")
        alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        dirty = stem[:-1] + alphabet[alphabet.index(stem[-1]) + 1] + good[len(stem):]
        refused = {
            "non-zero trailing base64 bits": dirty,
            "truncated gzip": base64.b64encode(gzip.compress(ENVELOPE.encode())[:-8]).decode(),
            "version true": b64(ENVELOPE.replace('"version":1', '"version":true')),
            "version -1": b64(ENVELOPE.replace('"version":1', '"version":-1')),
            "version -0": b64(ENVELOPE.replace('"version":1', '"version":-0')),
            "version 5000 digits": b64(ENVELOPE.replace('"version":1', '"version":' + "9" * 5000)),
            "version 2^32": b64(ENVELOPE.replace('"version":1', '"version":4294967296')),
            "duplicate key": b64(ENVELOPE.replace('"version":1', '"version":1,"version":1')),
            "NaN in an extra field": b64(ENVELOPE.replace('"version":1', '"version":1,"x":NaN')),
            "lone surrogate": b64(ENVELOPE.replace("permit(", "\\ud800permit(", 1)),
        }
        for label, value in refused.items():
            with self.subTest(label):
                self.assertEqual(run_cli(value)[0], 2)
        self.assertEqual(run_cli(b64(ENVELOPE.replace('"version":1', '"version":4294967295')))[0], 0)
        # An extra field is ignored by the agent, so a huge number in one is not a refusal.
        self.assertEqual(run_cli(b64(ENVELOPE.replace('"version":1', '"version":1,"x":' + "9" * 5000 + ',"y":-0')))[0], 0)

    def test_unreadable_file_exits_2_not_1(self) -> None:
        self.assertEqual(run_cli("--file", "/nonexistent/annotation.b64")[0], 2)

    def test_refuses_what_the_sandbox_refuses(self) -> None:
        refused = {
            "not base64": "not*base64",
            "whitespace in base64": annotation(ENVELOPE)[:8] + " " + annotation(ENVELOPE)[8:],
            "base64 of text that is not JSON": base64.b64encode(b"permit(principal, action, resource);").decode(),
            "base64 of a JSON array": base64.b64encode(b"[]").decode(),
            "base64 of an envelope with no runtime_policy": base64.b64encode(b'{"version":1,"admission_policy":"x"}').decode(),
            "base64 of invalid UTF-8": base64.b64encode(b"\xff\xfe").decode(),
            "gzip magic, broken stream": base64.b64encode(b"\x1f\x8bnot gzip").decode(),
        }
        for label, value in refused.items():
            with self.subTest(label):
                code, out, err = run_cli(value)
                self.assertEqual((code, out), (2, ""))
                self.assertIn("error:", err)

    def test_file_input_ignores_the_trailing_newline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "annotation.b64"
            path.write_text(annotation(ENVELOPE) + "\n")
            code, out, _ = run_cli("--file", str(path))
        self.assertEqual((code, out.strip()), (0, openssl_pcr17(ENVELOPE.encode())))


if __name__ == "__main__":
    unittest.main()
