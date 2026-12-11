# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Tests for the percentile and ratio helpers. Run: python3.12 -m unittest discover -s load"""

import unittest

from summarize import fmt, percentile, ratio


class SummarizeTest(unittest.TestCase):
    def test_percentile_interpolates(self) -> None:
        values = [10.0, 20.0, 30.0, 40.0]
        self.assertEqual(percentile(values, 0), 10.0)
        self.assertEqual(percentile(values, 50), 25.0)
        self.assertEqual(percentile(values, 100), 40.0)

    def test_percentile_of_nothing(self) -> None:
        self.assertIsNone(percentile([], 50))

    def test_ratio_and_fmt(self) -> None:
        self.assertEqual(ratio(80.0, 100.0), "0.80")
        self.assertEqual(ratio(None, 100.0), "n/a")
        self.assertEqual(fmt(12.345), "12.3")
        self.assertEqual(fmt(None), "n/a")


if __name__ == "__main__":
    unittest.main()
