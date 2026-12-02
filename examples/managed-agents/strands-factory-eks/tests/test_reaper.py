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


def pod(session, created="2026-12-10T11:59:00Z"):
    return {"metadata": {"name": session, "labels": {LABEL: session}, "creationTimestamp": created}}


def run(claims, pods, dry=False):
    kube = FakeKube(claims, pods)
    return reaper.reap(kube, NOW, HOUR, 5 * DAY, dry), kube.deleted


def test_busy_sandbox_is_left_alone():
    done, deleted = run([claim("a", "2026-12-10T11:30:00Z")], [pod("a")])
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
