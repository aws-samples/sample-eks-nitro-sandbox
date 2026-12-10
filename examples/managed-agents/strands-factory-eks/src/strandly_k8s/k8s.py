# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""A Strands sandbox that runs each session in a Nitro Sandbox pod on Amazon EKS.

Drop this file in as ``strandly/sandbox/k8s.py`` in the Strands Factory
(``strands-agents/devtools``, ``strands-factory/harness``); ``patch/factory.patch``
adds the one ``build_sandbox()`` branch that builds it. The class stands alone: it
needs ``strands-agents`` and ``kubernetes`` and imports nothing from the factory,
except an optional prune script (see ``prune``).

One session key maps to one pod and one volume claim. ``stop`` deletes the pod and
keeps the claim, so the workspace survives; ``delete`` removes both. The reaper in
``reaper.py`` calls the same two operations on a timer, from the last-used
annotation that this class keeps on the claim.

shortcut: a command line is capped at 64 KiB. ``write_file`` sends a large file in
chunked appends, but ``execute_code`` sends its code in one command, so code over about
48 KiB is refused. Upgrade to a stdin stream once the Kubernetes Python client closes
exec stdin cleanly (it needs the v5 protocol).
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import logging
import shlex
import tempfile
import threading
import time
import uuid
from collections.abc import AsyncGenerator, Callable
from datetime import datetime, timezone
from typing import Any

from kubernetes import client as k8s
from kubernetes.client.rest import ApiException
from kubernetes.stream import stream
from strands.sandbox.errors import SandboxAbortError, SandboxTimeoutError
from strands.sandbox.posix_shell import PosixShellSandbox, build_shell_env_prefix
from strands.sandbox.types import ExecutionResult, StreamChunk

logger = logging.getLogger(__name__)

MANAGED_BY = "strands-factory-eks"
LABEL_MANAGED_BY = "app.kubernetes.io/managed-by"
LABEL_SESSION = f"{MANAGED_BY}/session"
ANNOTATION_LAST_USED = f"{MANAGED_BY}/last-used"
ANNOTATION_SESSION_KEY = f"{MANAGED_BY}/session-key"
PROJECT_TAG = {"project": "strands-factory-demo"}

WORKDIR = "/mnt/workspace"
MAX_COMMAND_BYTES = 64 * 1024  # the shipped AgentCore sandbox has the same cap
MAX_TIMEOUT_SECONDS = 3600
WRITE_CHUNK_BYTES = 32 * 1024  # raw bytes per append; base64 makes it about 43 KiB
MAX_READ_BYTES = 16 * 1024 * 1024
TOUCH_INTERVAL_SECONDS = 30


def session_name(session_key: str) -> str:
    """The pod name for a session key. The same key always gives the same name."""
    return "sbx-" + hashlib.sha256(session_key.encode()).hexdigest()[:20]


def claim_name(pod_name: str) -> str:
    return f"{pod_name}-ws"


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _labels(name: str) -> dict[str, str]:
    return {LABEL_MANAGED_BY: MANAGED_BY, LABEL_SESSION: name, **PROJECT_TAG}


def build_claim(name: str, *, size: str, storage_class: str, session_key: str) -> dict[str, Any]:
    """The volume claim for a session. Mirrors ``deploy/sandbox-pod.yaml``."""
    return {
        "apiVersion": "v1",
        "kind": "PersistentVolumeClaim",
        "metadata": {
            "name": claim_name(name),
            "labels": _labels(name),
            "annotations": {ANNOTATION_LAST_USED: now_iso(), ANNOTATION_SESSION_KEY: session_key[:240]},
        },
        "spec": {
            "accessModes": ["ReadWriteOncePod"],
            "storageClassName": storage_class,
            "resources": {"requests": {"storage": size}},
        },
    }


def build_pod(name: str, *, image: str, cpu: str, memory: str, runtime_class: str = "isolated-sandbox") -> dict[str, Any]:
    """The sandbox pod for a session. Mirrors ``deploy/sandbox-pod.yaml``.

    No service account token, no service links, no Pod Identity association: nothing in
    the pod can sign in to the Kubernetes API or to AWS.
    """
    return {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {"name": name, "labels": {**_labels(name), "app": "sandbox"}},
        "spec": {
            "runtimeClassName": runtime_class,
            "automountServiceAccountToken": False,
            "enableServiceLinks": False,
            "terminationGracePeriodSeconds": 2,
            "restartPolicy": "Always",
            "securityContext": {"runAsUser": 1000, "runAsGroup": 1000, "fsGroup": 1000},
            "containers": [
                {
                    "name": "sandbox",
                    "image": image,
                    "command": ["sleep", "infinity"],
                    "env": [{"name": "HOME", "value": WORKDIR}],
                    "workingDir": WORKDIR,
                    "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
                    "resources": {"requests": {"cpu": cpu, "memory": memory}, "limits": {"cpu": cpu, "memory": memory}},
                    "volumeMounts": [{"name": "workspace", "mountPath": WORKDIR}],
                }
            ],
            "volumes": [{"name": "workspace", "persistentVolumeClaim": {"claimName": claim_name(name)}}],
        },
    }


def _pod_gone(e: ApiException) -> bool:
    """True when the API says the pod is missing or not ready. The exec websocket reports a
    failed handshake as status 0, with the HTTP status inside the reason text."""
    return e.status in (404, 409) or any(f"Handshake status {c}" in str(e.reason) for c in (404, 409))


class SandboxWakeError(RuntimeError):
    """The pod did not become ready in time. The message says why Kubernetes thinks so."""


class K8sSandbox(PosixShellSandbox):
    """One Nitro Sandbox pod and one EBS-backed volume claim per session key."""

    def __init__(
        self,
        session_key: str | None,
        *,
        namespace: str = "strands-factory",
        image: str = "public.ecr.aws/docker/library/python:3.12-bookworm",
        storage_class: str = "strands-factory-gp3",
        storage_size: str = "40Gi",
        cpu: str = "1",
        memory: str = "2Gi",
        wake_timeout: float = 300.0,
        api_client_factory: Callable[[], k8s.ApiClient] | None = None,
        exec_factory: Callable[[list[str]], Any] | None = None,
    ) -> None:
        # A sessionless invoke gets a fresh, unshared sandbox, as the AgentCore sandbox does.
        self.session_key = session_key or f"anon-{uuid.uuid4().hex}"
        self.name = session_name(self.session_key)
        self.namespace = namespace
        self._image, self._cpu, self._memory = image, cpu, memory
        self._storage_class, self._storage_size = storage_class, storage_size
        self._wake_timeout = wake_timeout
        self._api_client_factory = api_client_factory or k8s.ApiClient
        self._exec_factory = exec_factory
        self._core = k8s.CoreV1Api(self._api_client_factory())
        self._lock = threading.Lock()
        self._ready = False
        self._last_touch = 0.0

    @property
    def ready(self) -> bool:
        return self._ready

    # ---- lifecycle -------------------------------------------------------------------------

    async def wake(self) -> None:
        """Create the claim and pod when absent, and wait until the pod is Ready."""
        await asyncio.to_thread(self._wake_sync)

    def _wake_sync(self) -> None:
        with self._lock:
            if self._ready:
                return
            self._ensure_claim()
            self._touch(force=True)  # before the wait, so the reaper does not stop a pod that is still starting
            self._ensure_pod()
            self._wait_ready()
            self._ready = True
            self._touch(force=True)

    def _ensure_claim(self) -> None:
        try:
            self._core.read_namespaced_persistent_volume_claim(claim_name(self.name), self.namespace)
        except ApiException as e:
            if e.status != 404:
                raise
            body = build_claim(self.name, size=self._storage_size, storage_class=self._storage_class, session_key=self.session_key)
            self._core.create_namespaced_persistent_volume_claim(self.namespace, body)

    def _ensure_pod(self) -> None:
        try:
            pod = self._core.read_namespaced_pod(self.name, self.namespace)
        except ApiException as e:
            if e.status != 404:
                raise
            pod = None
        if pod is not None and pod.metadata.deletion_timestamp is None and pod.status.phase not in ("Succeeded", "Failed"):
            return
        if pod is not None:
            self._delete_pod_and_wait()
        self._core.create_namespaced_pod(
            self.namespace, build_pod(self.name, image=self._image, cpu=self._cpu, memory=self._memory)
        )

    def _wait_ready(self) -> None:
        deadline = time.monotonic() + self._wake_timeout
        why = "no status yet"
        while time.monotonic() < deadline:
            pod = self._core.read_namespaced_pod(self.name, self.namespace)
            why = self._why_not_ready(pod)
            if pod.status.phase == "Running" and any(c.type == "Ready" and c.status == "True" for c in pod.status.conditions or []):
                return
            time.sleep(1.5)
        raise SandboxWakeError(f"pod {self.namespace}/{self.name} was not Ready after {self._wake_timeout:.0f}s: {why}")

    @staticmethod
    def _why_not_ready(pod: Any) -> str:
        parts = [f"phase={pod.status.phase}"]
        for c in pod.status.conditions or []:
            if c.status != "True" and c.message:
                parts.append(f"{c.type}: {c.message}")
        for cs in pod.status.container_statuses or []:
            w = cs.state.waiting if cs.state else None
            if w and w.reason:
                parts.append(f"waiting: {w.reason} {w.message or ''}".strip())
        return "; ".join(parts)

    def _delete_pod_and_wait(self, timeout: float = 60.0) -> None:
        try:
            self._core.delete_namespaced_pod(self.name, self.namespace, grace_period_seconds=2)
        except ApiException as e:
            if e.status != 404:
                raise
            return
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                self._core.read_namespaced_pod(self.name, self.namespace)
            except ApiException as e:
                if e.status == 404:
                    return
                raise
            time.sleep(1)
        raise SandboxWakeError(f"pod {self.name} is still terminating after {timeout:.0f}s")

    async def stop(self) -> None:
        """Delete the pod and keep the volume claim. The next ``wake`` mounts the same volume."""

        def _go() -> None:
            with self._lock:  # taken in the worker thread, so the event loop never waits on it
                self._delete_pod_and_wait()
                self._ready = False

        await asyncio.to_thread(_go)

    async def delete(self) -> None:
        """Delete the pod and the volume claim. The volume goes with the claim."""

        def _go() -> None:
            with self._lock:
                self._delete_pod_and_wait()
                try:
                    self._core.delete_namespaced_persistent_volume_claim(claim_name(self.name), self.namespace)
                except ApiException as e:
                    if e.status != 404:
                        raise
                self._ready = False

        await asyncio.to_thread(_go)

    async def prune(self, threshold_percent: int = 85) -> ExecutionResult:
        """Free cache space when the workspace is more than ``threshold_percent`` full.

        Uses the factory's own prune script when it is importable, so a deployment prunes
        the way the AgentCore sandbox does; otherwise it removes common caches only.
        """
        try:
            from strandly.sandbox.scripts import workspace_prune_script  # type: ignore[import-not-found]

            body = workspace_prune_script(WORKDIR)
        except ImportError:
            body = (
                f"find {WORKDIR} -xdev -type d \\( -name __pycache__ -o -name .pytest_cache -o -name .cache \\) "
                "-prune -exec rm -rf {} + 2>/dev/null; true"
            )
        check = f"used=$(df -P {WORKDIR} | awk 'NR==2 {{gsub(\"%\",\"\",$5); print $5}}'); "
        return await self.execute(f"{check}if [ \"$used\" -ge {int(threshold_percent)} ]; then {body}; fi; df -P {WORKDIR} | tail -1")

    # ---- exec ------------------------------------------------------------------------------

    def _touch(self, force: bool = False) -> None:
        """Record use on the claim, so the reaper can tell idle from busy."""
        now = time.monotonic()
        if not force and now - self._last_touch < TOUCH_INTERVAL_SECONDS:
            return
        self._last_touch = now
        body = {"metadata": {"annotations": {ANNOTATION_LAST_USED: now_iso()}}}
        try:
            self._core.patch_namespaced_persistent_volume_claim(claim_name(self.name), self.namespace, body)
        except ApiException as e:
            logger.warning("could not record last use of %s: %s", self.name, e.reason)

    def _open_exec(self, argv: list[str]) -> Any:
        if self._exec_factory is not None:
            return self._exec_factory(argv)
        # `stream` swaps a method on the client it is given, so every exec gets its own client.
        core = k8s.CoreV1Api(self._api_client_factory())
        return stream(
            core.connect_get_namespaced_pod_exec,
            self.name,
            self.namespace,
            container="sandbox",
            command=argv,
            stdin=False,
            stdout=True,
            stderr=True,
            tty=False,
            _preload_content=False,
        )

    def _kill(self, marker: str) -> None:
        try:
            ws = self._open_exec(["pkill", "-TERM", "-f", "--", marker])
            end = time.monotonic() + 5
            while ws.is_open() and time.monotonic() < end:
                ws.update(timeout=0.5)
            ws.close()
        except Exception as e:  # noqa: BLE001 - best effort; stopping the pod is the backstop
            logger.warning("could not kill %s in %s: %s", marker, self.name, e)

    def _run_sync(self, argv: list[str], marker: str, emit: Callable[[str, str], None], cancel: threading.Event | None, abandon: threading.Event, deadline: float) -> int | str:
        """Run one exec to the end. Returns the exit code, or "cancelled" or "deadline"."""
        ws = self._open_exec(argv)
        try:
            while ws.is_open():
                if abandon.is_set() or (cancel is not None and cancel.is_set()):
                    self._kill(marker)
                    return "cancelled"
                if time.monotonic() > deadline:
                    self._kill(marker)
                    return "deadline"
                ws.update(timeout=0.5)
                while ws.peek_stdout():
                    emit("stdout", ws.read_stdout())
                while ws.peek_stderr():
                    emit("stderr", ws.read_stderr())
                self._touch()
            # drain what arrived with the close
            while ws.peek_stdout():
                emit("stdout", ws.read_stdout())
            while ws.peek_stderr():
                emit("stderr", ws.read_stderr())
            rc = ws.returncode
            return int(rc) if rc is not None else 255
        finally:
            ws.close()

    async def execute_streaming(
        self,
        command: str,
        *,
        timeout: float | None = None,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        cancel_signal: threading.Event | None = None,
        **kwargs: Any,
    ) -> AsyncGenerator[StreamChunk | ExecutionResult, None]:
        if cancel_signal is not None and cancel_signal.is_set():
            raise SandboxAbortError()
        seconds = MAX_TIMEOUT_SECONDS if timeout is None else max(1, min(int(timeout + 0.999), MAX_TIMEOUT_SECONDS))
        marker = f"strands-cmd-{uuid.uuid4().hex[:12]}"
        script = f": {marker}; cd {shlex.quote(cwd or WORKDIR)} && {build_shell_env_prefix(env)}{command}"
        if len(script.encode()) > MAX_COMMAND_BYTES:
            raise ValueError(f"command is {len(script.encode())} bytes; the limit is {MAX_COMMAND_BYTES}. Write it to a file in smaller parts.")
        argv = ["timeout", "-k", "5", str(seconds), "bash", "-c", script]

        await self.wake()
        loop = asyncio.get_running_loop()
        queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue()

        def emit(kind: str, data: str) -> None:
            loop.call_soon_threadsafe(queue.put_nowait, (kind, data))

        abandon = threading.Event()

        def work() -> None:
            deadline = time.monotonic() + seconds + 30
            seen = False

            def emit_seen(kind: str, data: str) -> None:
                nonlocal seen
                seen = True
                emit(kind, data)

            try:
                try:
                    outcome = self._run_sync(argv, marker, emit_seen, cancel_signal, abandon, deadline)
                except ApiException as e:
                    # The pod is gone (stopped, or reaped between two calls). A command that
                    # never reached it is safe to send again, once, after waking the pod.
                    if not _pod_gone(e) or seen:
                        raise
                    self._ready = False
                    self._wake_sync()
                    outcome = self._run_sync(argv, marker, emit_seen, cancel_signal, abandon, deadline)
                loop.call_soon_threadsafe(queue.put_nowait, ("done", outcome))
            except ApiException as e:
                self._ready = False
                loop.call_soon_threadsafe(queue.put_nowait, ("error", RuntimeError(f"exec in {self.name} failed: {e.status} {e.reason}")))
            except Exception as e:  # noqa: BLE001
                loop.call_soon_threadsafe(queue.put_nowait, ("error", e))

        task = asyncio.create_task(asyncio.to_thread(work))
        out: list[str] = []
        err: list[str] = []
        outcome: Any = None
        try:
            while True:
                kind, data = await queue.get()
                if kind in ("stdout", "stderr"):
                    (out if kind == "stdout" else err).append(data)
                    yield StreamChunk(data=data, stream_type=kind)
                elif kind == "error":
                    raise data
                else:
                    outcome = data
                    break
        finally:
            abandon.set()  # a consumer that stops early also stops the exec
            await task
        if outcome == "cancelled":
            raise SandboxAbortError("".join(out), "".join(err))
        if outcome == "deadline":
            raise SandboxTimeoutError(seconds, "".join(out), "".join(err))
        yield ExecutionResult(exit_code=outcome, stdout="".join(out), stderr="".join(err))

    # ---- files -----------------------------------------------------------------------------

    async def write_file(self, path: str, content: bytes, **kwargs: Any) -> None:
        """Write bytes in chunks: each chunk is one exec, so no command passes the size cap."""
        quoted = shlex.quote(path)
        tmp = shlex.quote(f"{path}.part-{uuid.uuid4().hex[:8]}")
        first = await self.execute(f'mkdir -p "$(dirname -- {quoted})" && : > {tmp}')
        if first.exit_code != 0:
            raise OSError(first.stderr or f"Failed to write file: {path}")
        for i in range(0, max(len(content), 1), WRITE_CHUNK_BYTES):
            piece = base64.b64encode(content[i : i + WRITE_CHUNK_BYTES]).decode("ascii")
            r = await self.execute(f"printf %s {piece} | base64 -d >> {tmp}")
            if r.exit_code != 0:
                await self.execute(f"rm -f {tmp}")
                raise OSError(r.stderr or f"Failed to write file: {path}")
        r = await self.execute(f"mv -f -- {tmp} {quoted}")
        if r.exit_code != 0:
            raise OSError(r.stderr or f"Failed to write file: {path}")

    async def read_file(self, path: str, **kwargs: Any) -> bytes:
        size = await self.execute(f"stat -L -c %s -- {shlex.quote(path)} 2>/dev/null || true")
        if size.stdout.strip().isdigit() and int(size.stdout) > MAX_READ_BYTES:
            raise OSError(f"{path} is {size.stdout.strip()} bytes; the limit is {MAX_READ_BYTES}")
        return await super().read_file(path, **kwargs)


def eks_api_client_factory(cluster_name: str, region: str, role_arn: str | None = None) -> Callable[[], k8s.ApiClient]:
    """A client factory for a cluster that is reached with IAM, not a kubeconfig.

    Use it where the agent runs outside the cluster. With ``role_arn`` it first assumes
    that role (the narrow controller role the cluster's access entry names); without,
    it signs with the credentials it already has. A token lives 15 minutes, so every
    client the factory builds shares one configuration whose ``refresh_api_key_hook``
    signs a new token once the current one is 10 minutes old.
    """
    import boto3
    from botocore.signers import RequestSigner

    if not cluster_name:
        raise ValueError("cluster_name is required")
    base = boto3.session.Session(region_name=region)

    def session_for_cluster() -> boto3.session.Session:
        # Every EKS and STS call after this point runs as role_arn, never as the agent's own role:
        # the agent's role is allowed to assume the controller role and nothing else on the cluster.
        if not role_arn:
            return base
        c = base.client("sts").assume_role(RoleArn=role_arn, RoleSessionName="strands-factory-sandbox")["Credentials"]
        return boto3.session.Session(
            aws_access_key_id=c["AccessKeyId"], aws_secret_access_key=c["SecretAccessKey"], aws_session_token=c["SessionToken"], region_name=region
        )

    info = session_for_cluster().client("eks").describe_cluster(name=cluster_name)["cluster"]
    ca_file = tempfile.NamedTemporaryFile(prefix="eks-ca-", suffix=".crt", delete=False)
    ca_file.write(base64.b64decode(info["certificateAuthority"]["data"]))
    ca_file.close()

    def token() -> str:
        sess = session_for_cluster()
        sts = sess.client("sts", region_name=region)
        signer = RequestSigner(sts.meta.service_model.service_id, region, "sts", "v4", sess.get_credentials(), sess.events)
        url = signer.generate_presigned_url(
            {"method": "GET", "url": f"https://sts.{region}.amazonaws.com/?Action=GetCallerIdentity&Version=2011-06-15",
             "body": {}, "headers": {"x-k8s-aws-id": cluster_name}, "context": {}},
            region_name=region, expires_in=60, operation_name="",
        )
        return "k8s-aws-v1." + base64.urlsafe_b64encode(url.encode()).decode().rstrip("=")

    # None means "never signed". A 0.0 start would skip the first token on a host up under
    # 600 s, because time.monotonic() counts from boot (a fresh AgentCore microVM).
    signed_at: list[float | None] = [None]

    def refresh(cfg: k8s.Configuration) -> None:
        if signed_at[0] is None or time.monotonic() - signed_at[0] > 600:
            cfg.api_key = {"authorization": f"Bearer {token()}"}
            signed_at[0] = time.monotonic()

    cfg = k8s.Configuration()
    cfg.host = info["endpoint"]
    cfg.ssl_ca_cert = ca_file.name
    cfg.refresh_api_key_hook = refresh
    refresh(cfg)
    return lambda: k8s.ApiClient(cfg)


__all__ = ["K8sSandbox", "SandboxWakeError", "build_claim", "build_pod", "claim_name", "eks_api_client_factory", "session_name"]
