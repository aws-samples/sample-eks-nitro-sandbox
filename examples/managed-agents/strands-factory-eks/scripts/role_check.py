# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Run K8sSandbox as the agent's IAM role, and check what the role is refused.

Uses the kubeconfig the page makes with `aws eks update-kubeconfig --role-arn`, whose token comes
from `aws eks get-token`, so the AWS CLI assumes the role.

Prints only names, results and exit codes. No key, token or credential is printed or written.
"""

import asyncio
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src"))
from kubernetes import client
from kubernetes import config as kconfig

from strandly_k8s import k8s

NS = os.environ.get("NAMESPACE", "strands-factory")
FAILED = []


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  [{detail}]" if detail else ""), flush=True)
    if not ok:
        FAILED.append(name)


def status_of(fn):
    try:
        fn()
        return "allowed"
    except client.ApiException as e:
        return f"{e.status} {e.reason}"


async def main():
    kcfg = os.environ.get("ROLE_KUBECONFIG", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "..", "tmp", "kubeconfig-sandbox-client"))
    factory = lambda: kconfig.new_client_from_config(config_file=kcfg, context="sandbox-client")
    api = factory()
    who = client.AuthenticationV1Api(api).create_self_subject_review(
        {"apiVersion": "authentication.k8s.io/v1", "kind": "SelfSubjectReview"}
    )
    user = who.status.user_info
    arn = (user.extra or {}).get("arn", [""])[0]
    check("API sees the assumed role", "assumed-role/strands-factory-sandbox-client/" in arn, f"{arn.rsplit('/', 1)[0]}/<session>")
    check("API puts it in the sandbox-client group", "strands-factory-eks:sandbox-client" in (user.groups or []), ",".join(g for g in user.groups or [] if not g.startswith("system:")))

    core = client.CoreV1Api(api)
    check("refused: list secrets in strands-factory", status_of(lambda: core.list_namespaced_secret(NS)).startswith("403"), status_of(lambda: core.list_namespaced_secret(NS)))
    check("refused: list pods in kube-system", status_of(lambda: core.list_namespaced_pod("kube-system")).startswith("403"), status_of(lambda: core.list_namespaced_pod("kube-system")))
    check("refused: create a pod in default", status_of(lambda: core.create_namespaced_pod("default", k8s.build_pod("iam-probe", image="public.ecr.aws/docker/library/python:3.12-slim", cpu="100m", memory="64Mi"))).startswith("403"))
    check("refused: list namespaces", status_of(lambda: core.list_namespace()).startswith("403"), status_of(lambda: core.list_namespace()))

    sb = k8s.K8sSandbox(f"iam-live-{int(time.time())}", namespace=NS, storage_class="strands-factory-gp3", storage_size="1Gi", api_client_factory=factory)
    t0 = time.monotonic()
    await sb.wake()
    check("wake: claim and pod created through the role", sb.ready, f"{time.monotonic() - t0:.0f}s")
    r = await sb.execute("echo out; echo err >&2; exit 7")
    check("exec through the role: stdout, stderr, exit 7", (r.exit_code, r.stdout, r.stderr) == (7, "out\n", "err\n"))
    await sb.write_text("/mnt/workspace/m.txt", "via-role")
    check("write and read through the role", await sb.read_text("/mnt/workspace/m.txt") == "via-role")
    await sb.stop()
    await sb.wake()
    check("stop and wake keep the file", await sb.read_text("/mnt/workspace/m.txt") == "via-role")
    await sb.delete()
    end = time.monotonic() + 90
    def gone():
        try:
            core.read_namespaced_persistent_volume_claim(k8s.claim_name(sb.name), NS)
            return False
        except client.ApiException as e:
            return e.status == 404
    while not gone() and time.monotonic() < end:
        time.sleep(3)
    check("delete through the role removes pod and claim", gone())


asyncio.run(main())
print("FAILED: " + ", ".join(FAILED) if FAILED else "ALL CHECKS PASSED")
sys.exit(1 if FAILED else 0)
