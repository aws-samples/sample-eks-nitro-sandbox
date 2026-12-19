# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""K8sSandbox against a fake Kubernetes API and a fake exec stream. No cluster needed."""

import asyncio
import base64
import pathlib
import re
import subprocess
import sys
import threading
import types

import pytest
import yaml

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "src"))

from kubernetes.client.rest import ApiException  # noqa: E402
from strands.sandbox.errors import SandboxAbortError, SandboxPathNotFoundError, SandboxTimeoutError  # noqa: E402

from strandly_k8s import k8s  # noqa: E402

DEPLOY = pathlib.Path(__file__).resolve().parents[1] / "deploy"


def ns(**kw):
    return types.SimpleNamespace(**kw)


class FakeCore:
    def __init__(self, ready_after=0):
        self.pods, self.claims, self.patches, self.calls = {}, {}, [], []
        self.reads_until_ready = ready_after

    def read_namespaced_persistent_volume_claim(self, name, namespace):
        if name not in self.claims:
            raise ApiException(status=404)
        return self.claims[name]

    def create_namespaced_persistent_volume_claim(self, namespace, body):
        self.calls.append(("create-claim", body["metadata"]["name"]))
        self.claims[body["metadata"]["name"]] = body

    def patch_namespaced_persistent_volume_claim(self, name, namespace, body):
        self.patches.append(body["metadata"]["annotations"][k8s.ANNOTATION_LAST_USED])

    def delete_namespaced_persistent_volume_claim(self, name, namespace):
        self.calls.append(("delete-claim", name))
        self.claims.pop(name, None)

    def read_namespaced_pod(self, name, namespace):
        if name not in self.pods:
            raise ApiException(status=404)
        self.reads_until_ready -= 1
        ok = self.reads_until_ready <= 0
        return ns(
            metadata=ns(deletion_timestamp=None),
            status=ns(
                phase="Running" if ok else "Pending",
                conditions=[ns(type="Ready", status="True" if ok else "False", message="")],
                container_statuses=[],
            ),
        )

    def create_namespaced_pod(self, namespace, body):
        self.calls.append(("create-pod", body["metadata"]["name"]))
        self.pods[body["metadata"]["name"]] = body

    def delete_namespaced_pod(self, name, namespace, grace_period_seconds=None):
        self.calls.append(("delete-pod", name))
        if name not in self.pods:
            raise ApiException(status=404)
        del self.pods[name]


class FakeWS:
    """The few methods of the Kubernetes exec stream the class uses."""

    def __init__(self, out=b"", err=b"", rc=0, hang=False):
        self._out, self._err, self.returncode, self._hang = [out.decode()] if out else [], [err.decode()] if err else [], rc, hang
        self._open, self.closed = True, False

    def is_open(self):
        return self._open

    def update(self, timeout=0):
        if not self._hang and not self._out and not self._err:
            self._open = False

    def peek_stdout(self):
        return bool(self._out)

    def peek_stderr(self):
        return bool(self._err)

    def read_stdout(self):
        return self._out.pop(0)

    def read_stderr(self):
        return self._err.pop(0)

    def close(self):
        self.closed, self._open = True, False


def make(script=None, core=None, **kw):
    """A sandbox whose exec runs `script(argv)` -> FakeWS, recording every argv."""
    core = core or FakeCore()
    sent = []

    def exec_factory(argv):
        sent.append(argv)
        return script(argv) if script else FakeWS()

    sb = k8s.K8sSandbox("gh-o-r-abc-issue-1", exec_factory=exec_factory, **kw)
    sb._core = core
    sb._wake_timeout = 5
    return sb, core, sent


def run(coro):
    return asyncio.run(coro)


# ---- naming and manifests ----------------------------------------------------------------


def test_same_session_key_gives_the_same_pod_and_a_different_key_another():
    assert k8s.session_name("gh-o-r-abc-issue-1") == k8s.session_name("gh-o-r-abc-issue-1")
    assert k8s.session_name("gh-o-r-abc-issue-1") != k8s.session_name("gh-o-r-abc-issue-2")
    assert re.fullmatch(r"sbx-[0-9a-f]{20}", k8s.session_name("anything at all / with: odd chars"))


def _fill(path, **v):
    text = path.read_text()
    for k, val in v.items():
        text = text.replace(f"<{k}>", val)
    return list(yaml.safe_load_all(text))


def test_code_and_deploy_sandbox_pod_yaml_say_the_same():
    claim_y, pod_y = _fill(DEPLOY / "sandbox-pod.yaml", SESSION="sbx-x", STORAGE_CLASS="sc")
    claim_c = k8s.build_claim("sbx-x", size="40Gi", storage_class="sc", session_key="k")
    pod_c = k8s.build_pod("sbx-x", image="public.ecr.aws/docker/library/python:3.12-bookworm", cpu="1", memory="2Gi")
    claim_c["metadata"].pop("annotations")  # set at run time
    assert claim_c == claim_y
    assert pod_c == pod_y


def test_pod_has_no_token_no_secret_and_the_sandbox_runtime():
    pod = k8s.build_pod("sbx-x", image="i", cpu="1", memory="1Gi")
    spec = pod["spec"]
    assert spec["runtimeClassName"] == "isolated-sandbox"
    assert spec["automountServiceAccountToken"] is False
    assert "secret" not in str(spec).lower() and "serviceAccountName" not in spec


def test_claim_is_one_pod_only_and_tagged():
    c = k8s.build_claim("sbx-x", size="40Gi", storage_class="sc", session_key="k")
    assert c["spec"]["accessModes"] == ["ReadWriteOncePod"]
    assert c["metadata"]["labels"]["project"] == "strands-factory-demo"


# ---- wake, stop, delete ------------------------------------------------------------------


def test_first_command_creates_claim_and_pod_and_waits_for_ready():
    sb, core, _ = make(core=FakeCore(ready_after=2))
    run(sb.wake())
    assert [c[0] for c in core.calls] == ["create-claim", "create-pod"]
    assert sb.ready


def test_second_wake_creates_nothing():
    sb, core, _ = make()
    run(sb.wake())
    n = len(core.calls)
    run(sb.wake())
    assert len(core.calls) == n


def test_wake_times_out_with_the_reason():
    sb, core, _ = make(core=FakeCore(ready_after=10**6), wake_timeout=0.1)
    sb._wake_timeout = 0.1
    with pytest.raises(k8s.SandboxWakeError, match="phase=Pending"):
        run(sb.wake())
    assert not sb.ready


def test_stop_keeps_the_claim_and_wake_reuses_it():
    sb, core, _ = make()
    run(sb.wake())
    run(sb.stop())
    assert core.pods == {} and len(core.claims) == 1 and not sb.ready
    core.calls.clear()
    run(sb.wake())
    assert [c[0] for c in core.calls] == ["create-pod"]  # no second claim


def test_two_stops_at_once_do_not_block_the_event_loop():
    sb, core, _ = make()
    run(sb.wake())

    async def go():
        await asyncio.wait_for(asyncio.gather(sb.stop(), sb.stop()), timeout=5)

    run(go())
    assert core.pods == {}


def test_delete_removes_pod_and_claim():
    sb, core, _ = make()
    run(sb.wake())
    run(sb.delete())
    assert core.pods == {} and core.claims == {}


def test_stop_of_an_absent_pod_is_not_an_error():
    sb, core, _ = make()
    run(sb.stop())


def test_wake_marks_use_on_the_claim():
    sb, core, _ = make()
    run(sb.wake())
    assert core.patches and re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", core.patches[0])


# ---- exec --------------------------------------------------------------------------------


def test_exec_returns_stdout_stderr_and_exit_code():
    sb, _, sent = make(lambda argv: FakeWS(out=b"hi\n", err=b"oops\n", rc=7))
    r = run(sb.execute("echo hi"))
    assert (r.exit_code, r.stdout, r.stderr) == (7, "hi\n", "oops\n")
    assert sent[-1][:5] == ["timeout", "-k", "5", "3600", "bash"]
    assert "cd /mnt/workspace && echo hi" in sent[-1][-1]


def test_exec_streams_chunks_before_the_result():
    sb, _, _ = make(lambda argv: FakeWS(out=b"a", err=b"b"))

    async def go():
        return [type(c).__name__ async for c in sb.execute_streaming("x")]

    assert run(go()) == ["StreamChunk", "StreamChunk", "ExecutionResult"]


def test_timeout_is_clamped_to_1_to_3600_seconds():
    sb, _, sent = make()
    run(sb.execute("x", timeout=0.2))
    run(sb.execute("x", timeout=99999))
    assert sent[-2][3] == "1" and sent[-1][3] == "3600"


def test_env_and_cwd_reach_the_command_and_are_quoted():
    sb, _, sent = make()
    run(sb.execute("env", cwd="/a b", env={"K": "v w;x"}))
    script = sent[-1][-1]
    assert "cd '/a b'" in script and "export K='v w;x'" in script


def test_bad_env_name_is_refused():
    sb, _, _ = make()
    with pytest.raises(ValueError):
        run(sb.execute("x", env={"bad name": "v"}))


def test_command_over_64kib_is_refused_before_anything_is_sent():
    sb, _, sent = make()
    with pytest.raises(ValueError, match="limit"):
        run(sb.execute("x" * (64 * 1024)))
    assert sent == []


def test_a_cancel_signal_already_set_aborts_before_the_command_starts():
    sb, _, sent = make()
    ev = threading.Event()
    ev.set()
    with pytest.raises(SandboxAbortError):
        run(sb.execute("x", cancel_signal=ev))
    assert sent == []


def test_cancel_during_a_command_kills_it_and_aborts():
    ev = threading.Event()
    seen = []

    def script(argv):
        seen.append(argv)
        if argv[0] == "pkill":
            return FakeWS()
        threading.Timer(0.2, ev.set).start()
        return FakeWS(hang=True)

    sb, _, _ = make(script)
    with pytest.raises(SandboxAbortError):
        run(sb.execute("sleep 99", cancel_signal=ev))
    kill = [a for a in seen if a[0] == "pkill"]
    assert kill and kill[0][-1].startswith("strands-cmd-")
    assert kill[0][-1] in seen[0][-1]  # the marker is in the command that was started


def test_a_command_past_its_deadline_is_killed_and_raises_timeout(monkeypatch):
    seen = []

    def script(argv):
        seen.append(argv)
        return FakeWS() if argv[0] == "pkill" else FakeWS(hang=True)

    sb, _, _ = make(script)
    real = k8s.time.monotonic
    start = real()
    monkeypatch.setattr(k8s.time, "monotonic", lambda: start + (real() - start) * 1000)  # run the clock fast
    with pytest.raises(SandboxTimeoutError):
        run(sb.execute("sleep 99", timeout=1))
    assert any(a[0] == "pkill" for a in seen)


def test_a_missing_pod_is_woken_and_the_command_sent_once_more():
    calls = {"n": 0}

    def script(argv):
        calls["n"] += 1
        if calls["n"] == 1:
            raise ApiException(status=404, reason="pod not found")
        return FakeWS(out=b"ok")

    sb, core, _ = make(script)
    sb._ready = True  # a pod the class believes exists
    r = run(sb.execute("x"))
    assert r.stdout == "ok" and calls["n"] == 2 and ("create-pod", sb.name) in core.calls


def test_a_stopped_pod_seen_as_a_websocket_handshake_404_is_woken():
    calls = {"n": 0}

    def script(argv):
        calls["n"] += 1
        if calls["n"] == 1:
            raise ApiException(status=0, reason="Handshake status 404 Not Found -+-+- {}")
        return FakeWS(out=b"ok")

    sb, core, _ = make(script)
    sb._ready = True
    assert run(sb.execute("x")).stdout == "ok" and ("create-pod", sb.name) in core.calls


def test_a_command_that_failed_after_output_is_not_sent_again():
    n = {"c": 0}

    class Dying(FakeWS):
        calls = 0

        def update(self, timeout=0):
            self.calls += 1
            if self.calls > 1:
                raise ApiException(status=404, reason="gone")

        def is_open(self):
            return True

    def script(argv):
        n["c"] += 1
        return Dying(out=b"partial")

    sb, _, _ = make(script)
    with pytest.raises(RuntimeError, match="404"):
        run(sb.execute("x"))
    assert n["c"] == 1


def test_other_api_errors_are_not_retried():
    def script(argv):
        raise ApiException(status=403, reason="Forbidden")

    sb, _, _ = make(script)
    with pytest.raises(RuntimeError, match="403"):
        run(sb.execute("x"))


# ---- files -------------------------------------------------------------------------------


class ShellWS:
    """Runs the command in a real local bash, so file operations are tested for real."""

    def __init__(self, argv, root):
        script = argv[-1].replace("/mnt/workspace", str(root))
        p = subprocess.run(["bash", "-c", script], capture_output=True, text=True, cwd=root)
        self._w = FakeWS(out=p.stdout.encode(), err=p.stderr.encode(), rc=p.returncode)

    def __getattr__(self, n):
        return getattr(self._w, n)


def local(tmp_path):
    return make(lambda argv: FakeWS() if argv[0] == "pkill" else ShellWS(argv, tmp_path))[0]


def test_write_then_read_round_trips_binary_and_large_content(tmp_path):
    sb = local(tmp_path)
    data = bytes(range(256)) * 700  # 179 KB: more than one chunk, more than one command allows
    run(sb.write_file("/mnt/workspace/d/f.bin", data))
    assert (tmp_path / "d" / "f.bin").read_bytes() == data
    assert run(sb.read_file("/mnt/workspace/d/f.bin")) == data
    assert [p.name for p in (tmp_path / "d").iterdir()] == ["f.bin"]  # no scratch file left


def test_write_of_an_empty_file(tmp_path):
    sb = local(tmp_path)
    run(sb.write_file("/mnt/workspace/e", b""))
    assert (tmp_path / "e").read_bytes() == b""


def test_read_of_a_missing_file_raises_not_found(tmp_path):
    with pytest.raises(SandboxPathNotFoundError):
        run(local(tmp_path).read_file("/mnt/workspace/nope"))


def test_edit_is_a_read_then_a_write(tmp_path):
    sb = local(tmp_path)
    run(sb.write_text("/mnt/workspace/a.py", "x = 1\n"))
    run(sb.write_text("/mnt/workspace/a.py", run(sb.read_text("/mnt/workspace/a.py")).replace("1", "2")))
    assert (tmp_path / "a.py").read_text() == "x = 2\n"


def test_remove_and_list(tmp_path):
    sb = local(tmp_path)
    run(sb.write_file("/mnt/workspace/d/a", b"1"))
    assert [f.name for f in run(sb.list_files("/mnt/workspace/d"))] == ["a"]
    run(sb.remove_file("/mnt/workspace/d/a"))
    with pytest.raises(FileNotFoundError):
        run(sb.remove_file("/mnt/workspace/d/a"))


def test_paths_with_a_leading_dash_and_a_symlinked_big_file(tmp_path):
    sb = local(tmp_path)
    run(sb.write_file("/mnt/workspace/-odd name", b"x"))
    assert (tmp_path / "-odd name").read_bytes() == b"x"
    (tmp_path / "big").write_bytes(b"0" * (k8s.MAX_READ_BYTES + 1))
    (tmp_path / "link").symlink_to(tmp_path / "big")
    with pytest.raises(OSError, match="limit"):
        run(sb.read_file("/mnt/workspace/link"))


def test_read_over_the_size_limit_is_refused():
    sb, _, _ = make(lambda argv: FakeWS(out=str(k8s.MAX_READ_BYTES + 1).encode()))
    with pytest.raises(OSError, match="limit"):
        run(sb.read_file("/mnt/workspace/big"))


def test_prune_runs_the_fallback_script_and_df():
    sb, _, sent = make()
    run(sb.prune())
    assert "df -P /mnt/workspace" in sent[-1][-1] and "-ge 85" in sent[-1][-1]


def test_commands_with_binary_safe_base64_chunks_stay_under_the_cap():
    piece = base64.b64encode(b"\xff" * k8s.WRITE_CHUNK_BYTES)
    assert len(piece) + 200 < k8s.MAX_COMMAND_BYTES


def test_the_factory_patch_carries_the_current_class():
    root = pathlib.Path(__file__).resolve().parents[1]
    patch = (root / "patch" / "factory.patch").read_text().splitlines()
    start = patch.index("+++ b/strands-factory/harness/src/strandly/sandbox/k8s.py")
    body = []
    for line in patch[start + 2 :]:
        if line.startswith("diff --git"):
            break
        body.append(line[1:])
    assert "\n".join(body).rstrip("\n") == (root / "src" / "strandly_k8s" / "k8s.py").read_text().rstrip("\n")


def test_eks_client_factory_calls_eks_only_as_the_assumed_role(monkeypatch):
    """The agent's own role may only assume the controller role; DescribeCluster must use the assumed keys."""
    seen = []

    class FakeClient:
        def __init__(self, name, keys):
            self.name, self.keys = name, keys

        def assume_role(self, **kw):
            seen.append(("assume", self.keys, kw["RoleArn"]))
            return {"Credentials": {"AccessKeyId": "ASSUMED", "SecretAccessKey": "s", "SessionToken": "t"}}

        @property
        def meta(self):
            raise RuntimeError("stop before signing")

        def describe_cluster(self, name):
            seen.append(("describe", self.keys))
            return {"cluster": {"certificateAuthority": {"data": base64.b64encode(b"ca").decode()}, "endpoint": "https://x"}}

    class FakeSession:
        def __init__(self, aws_access_key_id=None, **kw):
            self.keys = aws_access_key_id

        def client(self, name, **kw):
            return FakeClient(name, self.keys)

        def get_credentials(self):
            raise RuntimeError("stop before signing")

    import boto3

    monkeypatch.setattr(boto3.session, "Session", FakeSession)
    with pytest.raises(RuntimeError, match="stop before signing"):
        k8s.eks_api_client_factory("c", "us-west-2", "arn:aws:iam::1:role/r")
    assert seen[0] == ("assume", None, "arn:aws:iam::1:role/r")
    assert ("describe", "ASSUMED") in seen and ("describe", None) not in seen


def test_eks_client_factory_signs_a_token_on_a_host_that_just_booted(monkeypatch):
    """time.monotonic() counts from boot; on a fresh microVM it is below the 600 s refresh window."""

    class FakeClient:
        def describe_cluster(self, name):
            return {"cluster": {"certificateAuthority": {"data": base64.b64encode(b"ca").decode()}, "endpoint": "https://x"}}

    class FakeSession:
        def __init__(self, **kw):
            pass

        def client(self, name, **kw):
            return FakeClient()

    import boto3

    monkeypatch.setattr(boto3.session, "Session", FakeSession)
    monkeypatch.setattr(k8s.time, "monotonic", lambda: 42.0)
    signed = []

    import botocore.signers

    class FakeSigner:
        def __init__(self, *a, **kw):
            pass

        def generate_presigned_url(self, *a, **kw):
            signed.append(1)
            return "https://sts.us-west-2.amazonaws.com/?signed"

    monkeypatch.setattr(botocore.signers, "RequestSigner", FakeSigner)

    class StsMeta:
        class service_model:
            service_id = "sts"

    FakeClient.meta = StsMeta
    FakeSession.get_credentials = lambda self: None
    FakeSession.events = None
    factory = k8s.eks_api_client_factory("c", "us-west-2")
    client = factory()
    assert signed, "no token was signed"
    assert client.configuration.api_key["authorization"].startswith("Bearer k8s-aws-v1.")
