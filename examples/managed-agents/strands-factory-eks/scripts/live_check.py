# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Checks K8sSandbox on a live cluster. Run by scripts/verify.sh; prints one line per check.

    python scripts/live_check.py sandbox   # boot, mount, exec, files, restart, isolation
    python scripts/live_check.py reaper    # stop at idle, keep the claim, delete at the limit
"""

import asyncio
import os
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "src"))

from kubernetes import client, config  # noqa: E402

from strandly_k8s import k8s  # noqa: E402

NS = os.environ.get("NAMESPACE", "strands-factory")
SC = os.environ.get("STORAGE_CLASS", "strands-factory-gp3")
CTX = os.environ.get("KUBE_CONTEXT") or None
FAILED = []


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  [{detail}]" if detail else ""), flush=True)
    if not ok:
        FAILED.append(name)


def new_client():
    config.load_kube_config(context=CTX)
    return client.ApiClient()


def sandbox(key, **kw):
    kw.setdefault("storage_size", "40Gi")
    return k8s.K8sSandbox(key, namespace=NS, storage_class=SC, api_client_factory=new_client, **kw)


def pod_exists(core, name):
    try:
        core.read_namespaced_pod(name, NS)
        return True
    except client.ApiException as e:
        if e.status == 404:
            return False
        raise


def claim_exists(core, name):
    try:
        core.read_namespaced_persistent_volume_claim(k8s.claim_name(name), NS)
        return True
    except client.ApiException as e:
        if e.status == 404:
            return False
        raise


async def sandbox_checks():
    sb = sandbox(f"verify-{int(time.time())}")
    core = client.CoreV1Api(new_client())
    t0 = time.monotonic()
    await sb.wake()
    check("pod boots and becomes Ready", sb.ready, f"{time.monotonic() - t0:.0f}s, first wake incl. volume")

    pod = core.read_namespaced_pod(sb.name, NS)
    check("pod uses the isolated-sandbox RuntimeClass", pod.spec.runtime_class_name == "isolated-sandbox")
    r = await sb.execute("uname -r; df -P /mnt/workspace | tail -1; mount | grep ' /mnt/workspace '")
    check("PVC mounted at /mnt/workspace (40 GiB gp3)", r.exit_code == 0 and "/mnt/workspace" in r.stdout, r.stdout.strip().replace("\n", " | ")[:160])
    pvc = core.read_namespaced_persistent_volume_claim(k8s.claim_name(sb.name), NS)
    check("claim is ReadWriteOncePod, 40Gi, tagged", pvc.spec.access_modes == ["ReadWriteOncePod"] and pvc.spec.resources.requests["storage"] == "40Gi" and pvc.metadata.labels["project"] == "strands-factory-demo")

    r = await sb.execute("echo out; echo err >&2; exit 7")
    check("exec: stdout, stderr and exit code 7", (r.exit_code, r.stdout, r.stderr) == (7, "out\n", "err\n"), repr((r.exit_code, r.stdout, r.stderr)))
    r = await sb.execute("head -c 65536 /dev/zero | tr '\\0' D")
    check("exec: 64 KiB of output", r.exit_code == 0 and len(r.stdout) == 65536)
    r = await sb.execute("sleep 3; echo late", timeout=1)
    check("exec: timeout ends the command (exit 124)", r.exit_code == 124 and "late" not in r.stdout, f"exit {r.exit_code}")
    try:
        await sb.execute("x=" + "A" * 70000)
        check("exec: a 70 KB command line is refused", False)
    except ValueError:
        check("exec: a 70 KB command line is refused", True)

    data = os.urandom(300_000)
    await sb.write_file("/mnt/workspace/proj/data.bin", data)
    check("write_file/read_file round-trip, 300 KB binary", await sb.read_file("/mnt/workspace/proj/data.bin") == data)
    await sb.write_text("/mnt/workspace/proj/app.py", "x = 1\n")
    await sb.write_text("/mnt/workspace/proj/app.py", (await sb.read_text("/mnt/workspace/proj/app.py")).replace("1", "2"))
    r = await sb.execute("cat proj/app.py; python3 proj/app.py && echo ran")
    check("edit (read then write) and run", r.stdout == "x = 2\nran\n", repr(r.stdout))

    stamp = f"marker-{time.time()}"
    await sb.write_text("/mnt/workspace/marker.txt", stamp)
    await sb.stop()
    check("stop deletes the pod and keeps the claim", not pod_exists(core, sb.name) and claim_exists(core, sb.name))
    t0 = time.monotonic()
    await sb.wake()
    check("PVC survives the restart", await sb.read_text("/mnt/workspace/marker.txt") == stamp, f"rewake {time.monotonic() - t0:.0f}s")
    # A second object for the same key must find the same pod and volume (a new process, same session).
    again = sandbox(sb.session_key)
    r = await again.execute("cat /mnt/workspace/marker.txt")
    check("same session key reaches the same pod and volume", again.name == sb.name and r.stdout == stamp)

    r = await sb.execute("find /var/run/secrets -type f 2>/dev/null | wc -l; env | grep -c '^AWS_' || true; ls -d ~/.aws 2>&1 | head -1")
    lines = r.stdout.split("\n")
    check("no service account token, no AWS_ variables, no ~/.aws", lines[0].strip() == "0" and lines[1].strip() == "0" and "No such file" in lines[2], r.stdout.strip().replace("\n", " | "))
    r = await sb.execute(
        "pip install -q --user boto3 >/dev/null 2>&1; python3 -c \"import boto3,sys\n"
        "try:\n boto3.client('sts',region_name='us-west-2').get_caller_identity(); print('HAS-CREDENTIALS')\n"
        "except Exception as e:\n print(type(e).__name__)\"",
        timeout=180,
    )
    check("AWS SDK finds no credentials (get_caller_identity fails)", r.stdout.strip() == "NoCredentialsError", r.stdout.strip() or r.stderr.strip()[-120:])

    # With no token the pod cannot sign in to the Kubernetes API. The address is reachable (this
    # blueprint ships no network policy); an anonymous request is refused.
    r = await sb.execute("curl -sk -o /dev/null -m 8 -w '%{http_code}' https://kubernetes.default.svc/api/v1/namespaces")
    check("Kubernetes API refuses a request with no token", r.stdout.strip() in ("401", "403"), r.stdout.strip())
    r = await sb.execute("curl -s -o /dev/null -m 10 -w '%{http_code}' https://checkip.amazonaws.com")
    check("internet is reachable", r.stdout.strip() == "200", r.stdout.strip())
    if os.environ.get("VERIFY_IMDS") == "1":
        r = await sb.execute("curl -s -o /dev/null -m 6 -w '%{http_code}' http://169.254.169.254/latest/meta-data/iam/security-credentials/")
        check("instance metadata gives no credentials", r.stdout.strip() in ("000", "404"), r.stdout.strip())
    out = await sb.execute("rm -rf /mnt/workspace/*; true")
    await sb.delete()
    end = time.monotonic() + 90  # the claim leaves once the volume detaches
    while claim_exists(core, sb.name) and time.monotonic() < end:
        time.sleep(3)
    check("delete removes pod and claim", not pod_exists(core, sb.name) and not claim_exists(core, sb.name))
    return out


async def reaper_checks():
    idle, ttl = int(os.environ["IDLE_SECONDS"]), int(os.environ["TTL_SECONDS"])
    sb = sandbox(f"reaper-{int(time.time())}")
    core = client.CoreV1Api(new_client())
    await sb.wake()
    await sb.write_text("/mnt/workspace/keep.txt", "kept")
    start = time.monotonic()
    print(f"sandbox {sb.name} created; idle limit {idle}s, delete limit {ttl}s", flush=True)
    while pod_exists(core, sb.name) and time.monotonic() - start < idle + 180:
        time.sleep(10)
    gone_at = time.monotonic() - start
    check("reaper stops the idle pod", not pod_exists(core, sb.name), f"after {gone_at:.0f}s idle")
    check("reaper keeps the claim at that point", claim_exists(core, sb.name))
    await sb.wake()
    check("the next command wakes the same volume", await sb.read_text("/mnt/workspace/keep.txt") == "kept")
    await sb.stop()
    start = time.monotonic()  # the wake above set last-used; time the delete from there
    while claim_exists(core, sb.name) and time.monotonic() - start < ttl + 240:
        time.sleep(10)
    check("reaper deletes the claim past the limit", not claim_exists(core, sb.name), f"after {time.monotonic() - start:.0f}s")


KERNEL_CMD = (
    "uname -r; echo uptime-s $(cut -d. -f1 /proc/uptime); "
    "echo virtio-devices $(ls /sys/bus/virtio/devices 2>/dev/null | wc -l); "
    "echo vd-disks $(ls /sys/block | grep -c '^vd')"
)


async def kernel_checks():
    """The same command in a new sandbox pod and in the controller's ordinary pod."""
    sb = sandbox(f"kernel-{int(time.time())}", storage_size="1Gi")
    print("# in a new sandbox pod")
    print((await sb.execute(KERNEL_CMD)).stdout.strip())
    await sb.delete()
    import subprocess

    print("\n# in an ordinary pod in the same namespace (the controller)")
    out = subprocess.run(
        ["kubectl", *(["--context", CTX] if CTX else []), "-n", NS, "exec", "deploy/sandbox-reaper", "--", "sh", "-c", KERNEL_CMD],
        capture_output=True, text=True, check=True,
    ).stdout
    print(out.strip())


if __name__ == "__main__":
    asyncio.run({"sandbox": sandbox_checks, "reaper": reaper_checks, "kernel": kernel_checks}[sys.argv[1]]())
    print("FAILED: " + ", ".join(FAILED) if FAILED else "ALL CHECKS PASSED")
    sys.exit(1 if FAILED else 0)
