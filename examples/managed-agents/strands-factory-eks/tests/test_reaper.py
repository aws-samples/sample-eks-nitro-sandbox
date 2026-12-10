# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "src"))

import reaper  # noqa: E402

NOW = reaper.parse_time("2026-12-10T12:00:00Z")
HOUR, DAY = 3600, 86400
LABEL = reaper.LABEL_SESSION


class FakeKube:
    def __init__(self, claims, pods):
        self.items = {"persistentvolumeclaims": claims, "pods": pods}
        self.deleted = []

    def list(self, kind):
        return self.items[kind]

    def delete(self, kind, name):
        self.deleted.append((kind, name))


def claim(session, last=None, created="2026-12-10T11:59:00Z"):
    ann = {reaper.ANNOTATION_LAST_USED: last} if last else {}
    return {"metadata": {"name": f"{session}-ws", "labels": {LABEL: session}, "annotations": ann, "creationTimestamp": created}}


def pod(session, created="2026-11-01T00:00:00Z"):  # an old pod unless a test says otherwise
    return {"metadata": {"name": session, "labels": {LABEL: session}, "creationTimestamp": created}}


def run(claims, pods, dry=False):
    kube = FakeKube(claims, pods)
    return reaper.reap(kube, NOW, HOUR, 5 * DAY, dry), kube.deleted


def test_busy_sandbox_is_left_alone():
    done, deleted = run([claim("a", "2026-12-10T11:30:00Z")], [pod("a")])  # busy claim, old pod
    assert deleted == [] and done == {"stopped": [], "deleted": []}


def test_idle_over_one_hour_stops_the_pod_and_keeps_the_claim():
    done, deleted = run([claim("a", "2026-12-10T10:59:00Z")], [pod("a")])
    assert deleted == [("pods", "a")] and done["stopped"] == ["a"]


def test_a_stopped_sandbox_is_not_stopped_again():
    done, deleted = run([claim("a", "2026-12-10T08:00:00Z")], [])
    assert deleted == []


def test_idle_over_five_days_deletes_pod_and_claim():
    done, deleted = run([claim("a", "2026-12-05T11:59:00Z")], [pod("a")])
    assert deleted == [("pods", "a"), ("persistentvolumeclaims", "a-ws")] and done["deleted"] == ["a"]


def test_a_stopped_sandbox_past_five_days_loses_its_claim():
    done, deleted = run([claim("a", "2026-12-01T00:00:00Z")], [])
    assert deleted == [("persistentvolumeclaims", "a-ws")]


def test_missing_annotation_counts_from_creation():
    done, deleted = run([claim("a", None, created="2026-12-10T08:00:00Z")], [pod("a")])
    assert deleted == [("pods", "a")]


def test_pod_without_a_claim_stops_at_the_idle_limit():
    done, deleted = run([], [pod("x", created="2026-12-10T08:00:00Z")])
    assert deleted == [("pods", "x")]


def test_dry_run_reports_and_deletes_nothing():
    done, deleted = run([claim("a", "2026-12-01T00:00:00Z")], [pod("a")], dry=True)
    assert deleted == [] and done["deleted"] == ["a"]


def test_sessions_are_judged_one_by_one():
    done, deleted = run(
        [claim("old", "2026-12-01T00:00:00Z"), claim("new", "2026-12-10T11:55:00Z")], [pod("old"), pod("new")]
    )
    assert ("pods", "new") not in deleted and ("persistentvolumeclaims", "old-ws") in deleted


def test_one_bad_annotation_does_not_stop_the_pass():
    done, deleted = run([claim("bad", "2026-12-10T11:00:00.123Z"), claim("old", "2026-12-01T00:00:00Z")], [])
    assert ("persistentvolumeclaims", "old-ws") in deleted and ("persistentvolumeclaims", "bad-ws") not in deleted


def test_a_pod_newer_than_the_annotation_counts_as_use():
    # The claim looks old, but a wake just made the pod: leave both alone.
    done, deleted = run([claim("a", "2026-12-01T00:00:00Z")], [pod("a", created="2026-12-10T11:59:55Z")])
    assert deleted == []


def test_an_annotation_in_the_future_does_not_exempt_a_session():
    done, deleted = run([claim("a", "2099-01-01T00:00:00Z", created="2026-12-01T00:00:00Z")], [])
    assert deleted == []  # clamped to now: idle 0 s, so nothing to do yet
