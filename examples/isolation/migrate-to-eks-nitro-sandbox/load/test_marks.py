# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Tests for the mark checks of bench.py and disk_test.py. A stub replaces kubectl.
Run: python3.12 -m unittest discover -s load"""

import sys
import unittest
from pathlib import Path
from unittest import mock

import bench

sys.path.insert(0, str(Path(__file__).resolve().parent / "disk-test"))
import disk_test


def reply(code: int, out: str = "", err: str = "") -> bench.Completed:
    return bench.Completed([], code, out, err)


class RequireMarkTest(unittest.TestCase):
    def test_accepts_the_marked_namespace(self) -> None:
        with mock.patch.object(bench, "kubectl", return_value=reply(0, bench.MARK)):
            bench.require_mark("tool-runner")

    def test_rejects_a_namespace_without_the_mark(self) -> None:
        stub = mock.patch.object(bench, "kubectl", return_value=reply(0, ""))
        with stub, self.assertRaises(SystemExit):
            bench.require_mark("tool-runner")

    def test_rejects_a_failed_lookup(self) -> None:
        stub = mock.patch.object(bench, "kubectl", return_value=reply(1, "", "Forbidden"))
        with stub, self.assertRaises(SystemExit):
            bench.require_mark("tool-runner")


class StorageClassTest(unittest.TestCase):
    def test_reuses_a_marked_class_and_creates_nothing(self) -> None:
        with (
            mock.patch.object(disk_test, "k", return_value=reply(0, bench.MARK)),
            mock.patch.object(bench, "kubectl") as create,
        ):
            disk_test.ensure_storage_class("gvisor")
        create.assert_not_called()

    def test_stops_on_a_class_with_no_mark(self) -> None:
        stub = mock.patch.object(disk_test, "k", return_value=reply(0, ""))
        with stub, self.assertRaises(SystemExit):
            disk_test.ensure_storage_class("gvisor")

    def test_creates_the_class_when_absent(self) -> None:
        absent = reply(1, "", 'Error from server (NotFound): storageclasses "x" not found')
        with (
            mock.patch.object(disk_test, "k", return_value=absent),
            mock.patch.object(bench, "kubectl", return_value=reply(0)) as create,
        ):
            disk_test.ensure_storage_class("gvisor")
        self.assertEqual(create.call_args.args[0], ["create", "-f", "-"])

    def test_stops_when_the_lookup_fails_for_another_reason(self) -> None:
        stub = mock.patch.object(disk_test, "k", return_value=reply(1, "", "Forbidden"))
        with stub, self.assertRaises(SystemExit):
            disk_test.ensure_storage_class("gvisor")

    def test_cleanup_leaves_a_class_with_no_mark(self) -> None:
        calls: list[list[str]] = []

        def fake(args: list[str], **_: object) -> bench.Completed:
            calls.append(args)
            return reply(0, "")

        with mock.patch.object(disk_test, "k", side_effect=fake):
            disk_test.cleanup()
        self.assertFalse(any(a[:2] == ["delete", "storageclass"] for a in calls))
        self.assertTrue(all("-l" not in a for a in calls))


class DirectCellsTest(unittest.TestCase):
    def test_every_direct_cell_ends_with_direct_1(self) -> None:
        cells = [*disk_test.DIRECT_READS, disk_test.DIRECT_WRITE]
        for _, args in cells:
            self.assertEqual(disk_test.direct_options(args)[-1], "--direct=1")
            self.assertNotIn("--direct=0", disk_test.direct_options(args))

    def test_a_buffered_cold_read_is_not_a_direct_cell(self) -> None:
        buffered = ["--rw=read", "--bs=4k", "--io_size=256m", "--invalidate=1"]
        self.assertNotIn("--direct=1", buffered)
        self.assertIn("--direct=1", disk_test.direct_options(buffered))

    def test_the_cells_read_the_regions_of_the_buffered_cold_reads(self) -> None:
        offsets = {
            c: [a for a in args if a.startswith("--offset=")] for c, args in disk_test.DIRECT_READS
        }
        self.assertEqual(offsets["direct-read-4k-qd1"], ["--offset=4g"])
        self.assertEqual(offsets["direct-read-1m-qd1"], ["--offset=5g"])


if __name__ == "__main__":
    unittest.main()
