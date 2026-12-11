"""The grader accepts the right answer and rejects near misses: python -m unittest test_tasks"""
import unittest

from tasks import grade


class Grade(unittest.TestCase):
    def test_service_and_count(self):
        self.assertTrue(grade("big", 0, "**ledger** had the most P1 incidents with **7** P1 incidents."))
        self.assertTrue(grade("big", 0, "- payments: 4\n- ledger: 7\n- pricing: 5"))
        self.assertFalse(grade("big", 0, "ledger: 4, payments had 7"))
        self.assertFalse(grade("big", 0, "pricing 5, ledger 6"))
        self.assertFalse(grade("big", 0, "ledger: 7; payments: 7"))
        self.assertFalse(grade("big", 0, "ledger had 4 incidents, then ledger had 7"))
        self.assertFalse(grade("big", 0, "4 was the count for ledger, but ledger had 7"))
        self.assertTrue(grade("big", 0, "Across the 12 services, ledger had the most with 7 P1 incidents"))
        self.assertTrue(grade("big", 0, "There were 7 P1 incidents for ledger, more than any other."))
        self.assertTrue(grade("big", 0, "**7** P1 incidents for **ledger**"))
        self.assertFalse(grade("big", 0, "**4** P1 incidents for **ledger**, and ledger had 7"))

    def test_latest_incident(self):
        right = "INC-0208, root cause upstream dependency timed out"
        self.assertTrue(grade("big", 1, right))
        self.assertFalse(grade("big", 1, "INC-0393 bad deploy rolled back, not " + right))

    def test_one_record(self):
        self.assertTrue(grade("small", 0, "INC-0042 is closed and belongs to ledger"))
        self.assertFalse(grade("small", 0, "INC-0042 is open and belongs to ledger"))
        self.assertFalse(grade("small", 0, "INC-0042 is closed and also open, and belongs to ledger"))


if __name__ == "__main__":
    unittest.main()
