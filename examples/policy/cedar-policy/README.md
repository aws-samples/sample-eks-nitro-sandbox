# Generate a Cedar policy and watch the guest enforce it

This blueprint generates a [Cedar](https://github.com/cedar-policy/cedar) policy from a
workload's own pod spec, attaches it to the pod, and shows the confidential sandbox guest
enforce it. The expected container starts, and an operator who is allowed by Kubernetes to
exec into the pod is still refused by the policy inside the guest. The pod runs in a Nitro
sandbox in confidential mode (`runtimeClassName: confidential-sandbox`), which treats the
node as untrusted and needs a Cedar policy that pins what the pod may run.

Cedar is an open-source authorization language. Its policies are separate from application
code, so they can be authored, read and audited on their own, and each request is decided by
explicit `permit` and `forbid` rules ([cedar-policy/cedar](https://github.com/cedar-policy/cedar)).
Here the generated policy is the check that runs inside the guest and decides what the pod
may run.

The workload makes no network connections, so it boots network-isolated
(`sandbox.amazonaws.com/network-isolated: "true"`): the guest comes up with no network device
besides loopback, no route out and no DNS. `kubectl logs` keeps working, because it uses the
VM's internal control channel, not the network.

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. This blueprint swaps
`isolated-sandbox` for `confidential-sandbox`, and like hello sandbox's network-isolated
variant it reads its proof from the pod's logs, because the generated policy refuses exec. The
commands below use files from this repository, so clone it if you have not already, and run
them from this blueprint's folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/policy/cedar-policy
```

This blueprint needs the Cedar policy generator the Amazon EKS User Guide names,
`eks-nitro-sandbox-genpolicy`, on your `PATH`. See the Amazon EKS User Guide,
*Isolated and confidential pods*, *Cedar policies*, for the generator and how to obtain it.
The generator reports no version string of its own; the only pinned artifact is the
workload's base image, resolved to a digest at policy-generation time and shown in the
generated policy. A run creates no AWS resources: one small pod runs while the blueprint is up.

## Overview

The workload is one pod. Its spec sets a confidential runtime class and the container
settings the guest should accept: a pinned image, explicit numeric user and group IDs, a
read-only root filesystem and all capabilities dropped. The policy generator reads that spec
with its confidential profile and emits a Cedar policy that pins those settings and permits
reading the pod's logs, and nothing else. Setup attaches the policy to the pod as the
`sandbox.amazonaws.com/policy` annotation and starts it.

- **A policy generated from the workload's own spec.** The generator resolves the image to a
  digest and pins it, along with the process arguments, the identity, the filesystem and the
  capabilities. The generated policy document is committed next to the manifest, so you can
  read it without running anything.
- **The guest enforces the policy.** The `confidential-sandbox` guest checks the container
  against the admission policy before it starts, and evaluates every later operation against
  the runtime policy. The expected container starts; a changed spec, without a regenerated
  policy, is refused.
- **Two separate decisions for exec.** Kubernetes RBAC decides whether a caller may request
  an exec; the guest's policy decides whether the exec actually runs. The operator passes RBAC
  and is still refused inside the guest, because the generated policy has no exec permit. This
  is enforcement that sits below the operator, not in an admission controller outside the
  sandbox.
- **No network at all.** The pod boots network-isolated, so the guest has no network device
  besides loopback, no route and no DNS. The generator sees the annotation and leaves the
  guest-metadata and credential permits out of the policy. There is no network to restrict and
  so no network policy.

*Figure 1: A Cedar policy generated from the pod spec and enforced inside the confidential
guest. The operator generates the policy from the pod spec with the generator's confidential
profile and attaches it to the pod. The guest admits the expected container, which logs a
ready marker. When the operator runs kubectl exec, Kubernetes RBAC allows the request, and the
guest still denies the Exec action because the policy has no exec permit.*

![An operator on the left generates a Cedar policy from a pod spec with the policy generator's confidential profile, then attaches it to a Nitro sandbox pod inside an Amazon EKS cluster in the AWS Cloud. The pod runs under runtimeClassName confidential-sandbox. The guest Cedar policy admits the expected main container, which starts and logs a ready marker. The operator's kubectl exec reaches Kubernetes RBAC, which allows pods/exec, but the guest policy denies the Exec action, shown as a red dashed refused path, because the policy permits the container and log reads but has no exec permit.](images/figure-1-cedar-policy.png)

This blueprint demonstrates policy enforcement inside the guest only. It makes no attestation and
no key-release decision; those belong to the planned Confidential section's attested-decryption
blueprints. The generator does predict the policy's PCR17 measurement, which an external verifier
such as AWS KMS would check before releasing a secret, but this blueprint does not use it.

## Files

| File | What it is |
|---|---|
| [`deploy/pod.yaml`](deploy/pod.yaml) | The workload: a confidential-sandbox pod with pinned identity, filesystem and capabilities |
| [`deploy/namespace.yaml`](deploy/namespace.yaml) | The `cedar-policy-sample` namespace, labelled as the blueprint's own |
| [`policy/confidential-profile.yaml`](policy/confidential-profile.yaml) | The generator profile: the confidential posture, reduced for the preview guest schema |
| [`policy/policy.generated.yaml`](policy/policy.generated.yaml) | The generated Cedar policy, committed so the page can show it without a run |
| [`scripts/setup.sh`](scripts/setup.sh) | Generate the policy, attach it, apply the pod, wait for Ready |
| [`deploy/deployment.yaml`](deploy/deployment.yaml) | The same workload as a three-replica Deployment, for the replicas section |
| [`scripts/replicas.sh`](scripts/replicas.sh) | Generate one policy from the Deployment and run its replicas under it |
| [`scripts/clean.sh`](scripts/clean.sh) | Delete the pods, the replicas and the namespace, and verify they are gone |

## How it works

**Confidential mode needs a policy.** `confidential-sandbox` protects the pod from the node as
well as from other pods. Unlike `isolated-sandbox`, which applies a permissive built-in default
when a pod carries no policy, confidential mode enforces a strict default-deny posture: a pod
needs a Cedar policy that pins down what it may run (Amazon EKS User Guide, *Cedar policies*).
That policy is the subject of this blueprint.

**A reduced confidential profile.** The generator ships a built-in `confidential` profile, and
the Amazon EKS User Guide also documents custom profiles: a YAML file passed to `--profile`
where omitted fields take their defaults. This blueprint ships a custom profile,
[`policy/confidential-profile.yaml`](policy/confidential-profile.yaml). It pins the container
admission fields (the image digest, process arguments, environment, working directory,
hostname, mounts, identity, capabilities, security settings, masked and read-only paths,
seccomp, AppArmor, namespaces and sysctls) and denies exec and stdin, as the built-in
confidential profile does. It differs from the built-in profile in omitting the fields the
current preview guest schema does not define yet: the OCI-hardening attributes are not pinned,
and encrypted ephemeral-layer enforcement is not required. On this preview guest the built-in
`confidential` profile's policy is rejected at sandbox set-up, before any container starts; the
reduced profile is accepted. When the preview guest schema defines those fields, generate with
`--profile confidential` to pin them too; the exec and admission behaviour this blueprint shows is
unchanged. The workload boots network-isolated, so the guest has no network, no Pod Identity
and no NTP, and the fields the profile omits change nothing it relies on.

**Step 1: Describe the workload.** [`deploy/pod.yaml`](deploy/pod.yaml) chooses the confidential
runtime, the `network-isolated` annotation, and the container settings the guest should accept.
Explicit numeric user and group IDs make the intended identity clear. The exec-refusing policy
means the proof is read from the pod's logs, so the container prints it at start-up: its kernel
build, uptime and disks (that it ran in a sandbox) and its interfaces, routes and a name lookup
(that it has no network).

```yaml
metadata:
  annotations:
    sandbox.amazonaws.com/network-isolated: "true"
spec:
  runtimeClassName: confidential-sandbox
  hostname: cedar-policy-demo
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsUser: 65534
    runAsGroup: 65534
    runAsNonRoot: true
    supplementalGroupsPolicy: Strict
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: main
      image: public.ecr.aws/amazonlinux/amazonlinux:minimal
      imagePullPolicy: IfNotPresent
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
```

The complete manifest requests 1 vCPU and 1 GiB, with requests equal to limits. These
settings become the inputs to the generated admission
policy.

**Step 2: Generate the policy, attach it and start the pod.** `scripts/setup.sh` runs the
generator with the profile above, decodes the policy envelope into a readable form under the
repository's `tmp/`, renders the pod with the encoded policy in its
`sandbox.amazonaws.com/policy` annotation, and applies the pod. It creates the
`cedar-policy-sample` namespace only if it does not already exist, and reuses it only when it
carries this blueprint's managed-by label, so it never adopts a namespace another demo owns. The
pod boots network-isolated, so there is no network policy to apply and no cluster-wide
enforcement to turn on.

```bash
./scripts/setup.sh
```

```text
== 1/4 generate the confidential Cedar policy from deploy/pod.yaml ==
info: wrote base64 envelope to .../tmp/cedar-policy/policy.b64
--- Predicted PCR17 ---
d748a7bde04e75e1f69c3ba4009d3c6831b7f911ae5f49ca7629aa8195869f9496c3aa66ee6fd18b50fc42ad053f5194
== 2/4 decode the policy envelope into readable form ==
== 3/4 render the pod and namespace with the chosen NAMESPACE ==
== 4/4 apply the pod and wait for the guest to admit it ==
namespace/cedar-policy-sample created
pod/cedar-policy-demo created
pod/cedar-policy-demo condition met

cedar-policy-demo is Ready and enforcing its generated Cedar policy.
```

Abridged. The generator prints a predicted PCR17, the measurement an external verifier would
check; this blueprint does not use it. This capture was taken from a fresh run into a namespace
that did not exist, so it shows the `namespace/... created` line; a re-run into an existing
blueprint namespace shows `reusing namespace ...` instead. The policy travels to the guest as the
gzipped, base64-encoded JSON envelope in the annotation, which is not readable by eye, so setup
also leaves a decoded copy under `tmp/` and the blueprint commits a readable copy, shown below.

**Step 3: What the generated policy pins.** The generated admission policy permits creating the
`main` container only when the container matches the settings from the pod spec. Here is the
start of the admission rule from
[`policy/policy.generated.yaml`](policy/policy.generated.yaml), the committed readable copy:

```text
// Container: main
permit(
    principal,
    action == Agent::Action::"CreateContainer",
    resource == Workload::Container::"main"
)
when {
    (context.image_ref == "public.ecr.aws/amazonlinux/amazonlinux@sha256:478c519817ce1c2cdc64700e4395775143446f8706706906b942960f0394ff2e" || ...) &&
    context.run_as_user == 65534 &&
    context.run_as_group == 65534 &&
    context.read_only_rootfs == true &&
    context.capabilities_effective.isEmpty() &&
    context.no_new_privileges == true &&
    ...
};
```

The image tag is resolved to its digest at generation time, so the parent instance cannot
substitute a different image at run time. The runtime policy permits reading logs, stats,
termination logs and the guest's own set-up actions, and has no `Exec` and no stdin permit:

```text
// Runtime: stdin writes are denied (no permit policy)
// Runtime: exec is denied (no permit policy)

// Runtime: allow log reading
permit(
    principal,
    action == Agent::Action::"ReadLogs",
    resource
);
```

The complete policy, admission and runtime, is in
[`policy/policy.generated.yaml`](policy/policy.generated.yaml).

**Step 4: The pod opted into the confidential sandbox, network-isolated.** The pod runs
`runtimeClassName: confidential-sandbox`, carries the `network-isolated` annotation, and holds
the encoded policy in its annotation:

```bash
kubectl -n cedar-policy-sample get pod cedar-policy-demo \
  -o jsonpath='{.spec.runtimeClassName}{"\n"}'
kubectl -n cedar-policy-sample get pod cedar-policy-demo \
  -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/network-isolated}{"\n"}'
kubectl -n cedar-policy-sample get pod cedar-policy-demo \
  -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/policy}' | wc -c
```

```text
confidential-sandbox
true
3240
```

**Step 5: Prove the pod ran in a sandbox, and has no network, from its logs.** The policy
refuses exec, so the proof is read a different way: the container prints its kernel build,
uptime and block devices (that it ran in a sandbox) and its interfaces, route count and a name
lookup (that it has no network) when it starts, and the page reads them with `kubectl logs`,
which the policy permits.

```bash
kubectl -n cedar-policy-sample logs cedar-policy-demo -c main
```

```text
kernel:  6.18.51 #1 SMP PREEMPT_DYNAMIC Thu Oct  1 23:28:07 UTC 2026
uptime:  3.43s
disks:   dm-0 dm-1 dm-2 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc
ifaces:  dummy0 lo
addrs:
routes:  0
dns:     no answer
confidential-policy-ready
```

An ordinary (non-sandbox) pod started on the same cluster shows, instead:

```text
kernel:  6.18.51 #2 SMP PREEMPT_DYNAMIC Wed Oct  7 22:33:11 UTC 2026
uptime:  166.49s
disks:   dm-0 nvme0n1 nvme1n1 zram0
ifaces:  eth0 lo
addrs:   169.254.1.1 192.168.162.177
routes:  2
dns:     answer
```

The kernel version string matches, but the build does not (`#1 ... Oct 1` against
`#2 ... Oct 7`): the guest runs its own kernel. The disk list carries `vda vdb vdc`, the
guest's virtio devices, where the ordinary pod sees the instance's `nvme`; confidential mode's
encrypted overlay adds the `dm-` and `loop` devices. The guest's uptime, about 3 seconds,
matches the just-started pod, because the VM booted with the pod, where an ordinary pod's
`/proc/uptime` reports the uptime of the node it runs on.

The `addrs`, `routes` and `dns` lines are the network-isolation proof. The guest's only
interfaces are `lo` and a `dummy0` placeholder, with no non-loopback IPv4 address (`addrs` is
empty: it lists the non-loopback IPv4 addresses from `/proc/net/fib_trie`), where the ordinary
pod has an `eth0` with its `169.254.1.1` and VPC `192.168.x.x` addresses. `routes: 0` means no
route table entry at all, for any address family, where the ordinary pod has a default route
and its VPC route. And the name lookup gets `no answer` because there is no DNS, where the
ordinary pod resolves. The `dummy0` interface is a stand-in the guest creates so loopback-only
software still finds a non-loopback device; the empty `addrs` line shows it has no IPv4 address,
and `routes: 0` that nothing has a route, so it is not a path off the pod. The last line,
`confidential-policy-ready`, is the marker that shows the expected container started.

**Step 6: An operator's exec is refused inside the guest.** The caller is allowed to
`create pods/exec` in the namespace, so an exec failure is the guest's policy and not RBAC:

```bash
kubectl auth can-i create pods/exec -n cedar-policy-sample
```

```text
yes
```

The exec is still refused, by the guest, with its Cedar decision:

```bash
kubectl -n cedar-policy-sample exec cedar-policy-demo -c main -- /bin/true
```

```text
error: Internal error occurred: Internal error occurred: error executing command in
container: failed to exec in container: failed to create exec "66eb...7dc3d": policy denied
Agent::Action::"Exec" on container "main" reasons=[] errors=[]
```

Kubernetes allowed the request; the guest denied the operation. The message names the exact
Cedar action, `Agent::Action::"Exec"`, so a generic exec failure (RBAC, a dead pod, a network
blip) cannot pass as policy enforcement. This is the whole point of the blueprint: the check runs
inside the guest, below the operator.

**Step 7: A changed spec, without a regenerated policy, is refused.** Change one pinned setting
in the workload, here the container's command, and apply it with the policy generated for the
original spec. The guest refuses to start the container, because it no longer matches the
admission policy:

```bash
# cedar-policy-changed carries the original policy annotation but a changed command.
kubectl -n cedar-policy-sample get pod cedar-policy-changed
kubectl -n cedar-policy-sample get pod cedar-policy-changed \
  -o jsonpath='{.status.containerStatuses[0].state.waiting.message}{"\n"}'
```

```text
NAME                   READY   STATUS               RESTARTS   AGE
cedar-policy-changed   0/1     RunContainerError    3          61s
failed to create containerd task: ... policy denied Agent::Action::"CreateContainer" on
container "main": []
```

The admission policy pins the process arguments, so a container with a different command is a
different container to the policy, and the guest denies `Agent::Action::"CreateContainer"`.
Regenerating the policy from the changed spec would let it start again. The policy and the
workload travel together: change one without the other and the pod does not run.

## No network to reach

The workload makes no network connections, so it needs no network policy. Instead of
restricting egress with a policy, the pod removes the network entirely: it carries one
annotation, and the guest boots with no network device besides loopback.

```yaml
metadata:
  annotations:
    sandbox.amazonaws.com/network-isolated: "true"
```

With the annotation, the guest comes up with no route out, no DNS, no instance metadata and no
Pod Identity credentials (Amazon EKS User Guide, *Isolated and confidential pods*, *Services*).
The annotation works in either runtime class. `kubectl logs`, `cp` and `exec` keep using the
VM's internal control channel, which is why this page can read the proof from the logs even
though the pod has no network, and the generator leaves the guest-metadata and credential
permits out of the policy for a network-isolated pod.

Step 5 shows the proof, read from the logs: the net-isolated guest has `ifaces: dummy0 lo`, an
empty `addrs`, `routes: 0` and `dns: no answer`, where an ordinary pod on the same cluster has
`ifaces: eth0 lo`, `addrs` with its link-local and VPC addresses, `routes: 2` and `dns: answer`.
The only interfaces are loopback and a `dummy0` placeholder with no non-loopback IPv4 address;
there is no route table entry, for any address family, and no name resolution. This is removal
of the network, not a policy over it: there is no `NetworkPolicy`, no `PolicyEndpoint`, and no
cluster-wide network policy enforcement to turn on.

A blueprint whose sandbox does need a network restricts its egress with a network policy instead;
the [coding agent](../../getting-started/coding-agent/README.md) blueprint shows that shape.

## Optional: replicas from a Deployment

The generator also reads controller manifests: a Deployment, StatefulSet, DaemonSet,
ReplicaSet, Job or CronJob (Amazon EKS User Guide, *Cedar policies*). It reads the pod
template and writes one policy, and every replica the controller creates from that template
carries the same policy annotation. The policy is one document, so its predicted PCR17 is one
value for every replica, and a KMS key condition written for it covers them all.

The field that needs thought is the hostname, because the default profile pins it and replica
names are generated. A fixed `spec.hostname` in the template is copied to every replica, so the
policy pins it exactly. Without one, each replica is named after its pod and the policy matches
the controller's name as a prefix.

*Figure 2: One policy for every replica. The operator generates one Cedar policy from the
Deployment's pod template. Every replica carries that policy in its annotation and the same
hostname, and the guest admits each one. A pod started from the same policy with a different
hostname is refused when the guest sets up its sandbox.*

![On the left, a Deployment document with one pod template feeds the policy generator, which produces one Cedar policy with one PCR17 for every replica. Solid arrows run from that policy into an Amazon EKS cluster in the AWS Cloud, to three Nitro sandbox replicas, each labelled admitted with hostname cedar-replicas. A red dashed arrow runs from the same policy to a fourth, dashed replica with hostname other-host, labelled refused because the guest denied SetupSandbox.](images/figure-2-replicas.png)

[`deploy/deployment.yaml`](deploy/deployment.yaml) runs the same confidential
container as `pod.yaml`, as a Deployment with three replicas. Unlike `pod.yaml`, it is not
network-isolated: a confidential workload usually reaches a service such as AWS KMS over the
network, so the replicas boot with one. This page ships no network policy for them; the
[network policy](../../isolation/network-policy/README.md) blueprint shows how to restrict a
sandbox's egress. The policy annotation goes in the
pod template, `spec.template.metadata.annotations`, because the pods are created from the
template:

```yaml
spec:
  replicas: 3
  template:
    metadata:
      annotations:
        karpenter.sh/do-not-disrupt: "true"
    spec:
      runtimeClassName: confidential-sandbox
      hostname: cedar-replicas
```

[`scripts/replicas.sh`](scripts/replicas.sh) generates the policy from that manifest, puts it in
the pod template, applies the workload in the `cedar-policy-sample` namespace and prints, for
each replica, a hash of its policy annotation and the hostname the guest reports in its log.

**Run the replicas with a fixed hostname.** The policy pins `context.hostname ==
"cedar-replicas"`, and all three replicas start under it:

```bash
./scripts/replicas.sh fixed
```

```text
== 1/3 generate one policy from the Deployment (fixed) ==
--- Predicted PCR17 ---
35fb6c1dbf6782e9b758e5e325b37837d495288ad262135fa11b224680256b0a74dc62a8489b4ced5284a8a431de2f09
  the policy pins: context.hostname == "cedar-replicas"
== 2/3 put that policy in the pod template ==
  pod template hostname: cedar-replicas
== 3/3 apply it and read the replicas ==
namespace/cedar-policy-sample created
deployment.apps/cedar-replicas created
...
deployment "cedar-replicas" successfully rolled out

POD                              PHASE    POLICY-SHA256     HOSTNAME-IN-GUEST                IFACES
cedar-replicas-6868bd9c5f-2njxr  Running  41416f2424913d87  cedar-replicas                   dummy0 eth0 lo
cedar-replicas-6868bd9c5f-8cnln  Running  41416f2424913d87  cedar-replicas                   dummy0 eth0 lo
cedar-replicas-6868bd9c5f-v5j47  Running  41416f2424913d87  cedar-replicas                   dummy0 eth0 lo
```

Abridged: the rollout's progress lines are left out. The pod names differ, as Kubernetes
generates them, but the policy annotation is byte for byte the same on every replica, and the
guest of each one reports the template's hostname. The policy holds no pod name, so it does
not change as the controller replaces pods. Each replica also has its own `eth0`: the pods
have a network, so the policy permits egress (`context.deny_all_egress == false`) and the
guest-metadata actions a pod with a network uses.

**Run them without a fixed hostname.** Drop `spec.hostname` and the generator matches the
Deployment's name as a prefix instead, `context.hostname like "cedar-replicas-*"`. Each replica's
hostname is then its own pod name, and each one matches:

```bash
./scripts/replicas.sh prefix
```

```text
== 1/3 generate one policy from the Deployment (prefix) ==
--- Predicted PCR17 ---
3c1a72df5163dd30a6b3390300253322ce1f079ba0915e2eed75a060ae5f6fa304e94b6dc29790359d6f33616203e4b6
  the policy pins: context.hostname like "cedar-replicas-*"
== 2/3 put that policy in the pod template ==
  pod template hostname: <not set>
== 3/3 apply it and read the replicas ==
deployment.apps/cedar-replicas created
...
deployment "cedar-replicas" successfully rolled out

POD                              PHASE    POLICY-SHA256     HOSTNAME-IN-GUEST                IFACES
cedar-replicas-647c5995ff-bk455  Running  f364663274225a1d  cedar-replicas-647c5995ff-bk455  dummy0 eth0 lo
cedar-replicas-647c5995ff-prckx  Running  f364663274225a1d  cedar-replicas-647c5995ff-prckx  dummy0 eth0 lo
cedar-replicas-647c5995ff-qzj6f  Running  f364663274225a1d  cedar-replicas-647c5995ff-qzj6f  dummy0 eth0 lo
```

Abridged as above. This is a different policy from the fixed-hostname one, with its own PCR17,
and it is still one policy for all three replicas. The prefix accepts any hostname that starts
with `cedar-replicas-`, including a pod of another workload whose name starts the same way, so a
fixed `spec.hostname` is the tighter pin.

**A StatefulSet works the same way.** Its pods are named `<name>-0`, `<name>-1` and so on, which
the same prefix matches. The generator writes the same policy for it as for the Deployment of
the same name: the PCR17 and the annotation hash below match the `prefix` run.

```bash
./scripts/replicas.sh statefulset
```

```text
== 1/3 generate one policy from the StatefulSet (statefulset) ==
--- Predicted PCR17 ---
3c1a72df5163dd30a6b3390300253322ce1f079ba0915e2eed75a060ae5f6fa304e94b6dc29790359d6f33616203e4b6
  the policy pins: context.hostname like "cedar-replicas-*"
...
partitioned roll out complete: 3 new pods have been updated...

POD                              PHASE    POLICY-SHA256     HOSTNAME-IN-GUEST                IFACES
cedar-replicas-0                 Running  f364663274225a1d  cedar-replicas-0                 dummy0 eth0 lo
cedar-replicas-1                 Running  f364663274225a1d  cedar-replicas-1                 dummy0 eth0 lo
cedar-replicas-2                 Running  f364663274225a1d  cedar-replicas-2                 dummy0 eth0 lo
```

**A different hostname is refused.** Here the policy is the fixed-hostname one, and the pods are
started with `hostname: other-host`. The guest checks the hostname when it sets up the sandbox,
before any container is created, and denies it:

```bash
./scripts/replicas.sh mismatch
```

```text
== 1/3 generate one policy from the Deployment (mismatch) ==
--- Predicted PCR17 ---
35fb6c1dbf6782e9b758e5e325b37837d495288ad262135fa11b224680256b0a74dc62a8489b4ced5284a8a431de2f09
  the policy pins: context.hostname == "cedar-replicas"
== 2/3 put that policy in the pod template ==
  pod template hostname: other-host
== 3/3 apply it and read the replicas ==
deployment.apps/cedar-replicas created
Waiting for deployment "cedar-replicas" rollout to finish: 0 of 3 updated replicas are available...
error: timed out waiting for the condition
  (not all replicas became Ready)

POD                              PHASE    POLICY-SHA256     HOSTNAME-IN-GUEST                IFACES
cedar-replicas-5dd5657687-5bvl8  Pending  41416f2424913d87  <did not start>
  -> policy denied SetupSandbox
cedar-replicas-5dd5657687-rtmv9  Pending  41416f2424913d87  <did not start>
  -> policy denied SetupSandbox
cedar-replicas-5dd5657687-xdb42  Pending  41416f2424913d87  <did not start>
  -> policy denied SetupSandbox
```

The pods stay in `ContainerCreating`, and their events carry the guest's decision, `policy denied
SetupSandbox`. The same happens with the prefix policy when the template sets a hostname that does
not start with the prefix.

**Values that differ per replica.** Replicas of one template differ in their pod name, and in
this workload the hostname is where that name reaches the policy. A field whose value Kubernetes fills in per pod at run time, such as an
environment variable from the downward API (`valueFrom.fieldRef: metadata.name`), cannot be
predicted, and the generator stops rather than guess it:

```text
error: policy generation failed: manifest contains dynamic env vars (valueFrom) whose values are resolved at runtime and cannot be predicted by genpolicy:
  - container "main": env var "POD_NAME"
Use --allow-dynamic-env (service links disabled) or --allow-additional-env (service links enabled)
```

With `--allow-dynamic-env`, the policy pins the variable's name, in `context.env_names`, and
not its value. With that flag and a fixed hostname, three replicas of this Deployment with a
`POD_NAME` variable started under one policy, each guest reporting the template's hostname and
its own pod name:

```text
pod/cedar-replicas-5b78597b47-2vls2: hostname: cedar-replicas POD_NAME: cedar-replicas-5b78597b47-2vls2 replica-ready
pod/cedar-replicas-5b78597b47-5pfgq: hostname: cedar-replicas POD_NAME: cedar-replicas-5b78597b47-5pfgq replica-ready
pod/cedar-replicas-5b78597b47-lmz6g: hostname: cedar-replicas POD_NAME: cedar-replicas-5b78597b47-lmz6g replica-ready
```

These two blocks are from a separate run of the same Deployment with the variable added; that
variant is not in the repository.

## Good to know

- **This blueprint shows policy enforcement inside the guest only.** It makes no attestation and
  no key-release decision. The generator predicts the policy's PCR17 measurement, which an
  external verifier such as AWS KMS would check before releasing a secret, but this blueprint does
  not use it. The planned Confidential section's attested-decryption blueprints show that step.
- **One policy per pod template.** A controller's replicas share the policy and its PCR17
  only while they share the template. A change to the template that the policy pins, such as a
  new image or a different hostname, needs a policy regenerated from the new template.
- **The policy and the workload travel together.** The policy annotation is immutable on a
  running pod, so `setup.sh` recreates the pod to apply a regenerated policy. A pod left from an
  earlier run keeps enforcing the earlier policy.
- **A reduced profile on the preview guest.** The blueprint's profile pins the container
  admission fields and denies exec and stdin, but omits the fields the current preview guest
  schema does not define yet: the OCI-hardening attributes are not pinned, and encrypted
  ephemeral-layer enforcement is not required. Generate with the built-in `--profile
  confidential` to pin those too once the guest schema supports them; the exec and admission
  behaviour the blueprint shows holds either way.
- **`dummy0` is not a way out.** The network-isolated guest shows a `dummy0` interface beside
  `lo`, there so loopback-only software finds a non-loopback device. The empty `addrs` line
  shows it has no non-loopback IPv4 address and `routes: 0` that nothing has a route, so it is
  not a path off the pod. The proof that the pod has no network is the empty `addrs`,
  `routes: 0` and the failed name lookup, not the absence of `dummy0`. `addrs` reads IPv4 from
  `/proc/net/fib_trie`; the stronger signal, `routes: 0`, covers every address family.

## Clean up

Set the variables again in a new shell if needed, then remove the blueprint:

```bash
./scripts/clean.sh                   # delete the pods, the replicas and the namespace
./scripts/clean.sh --keep-namespace  # delete the pods and the replicas, keep the namespace
```

`clean.sh` deletes the namespace only after confirming it carries this blueprint's managed-by
label, verifies each deletion, and exits non-zero if anything it was asked to remove is still
there. The blueprint creates no AWS resources, so there is nothing to delete in the account, and
no cluster-wide setting to undo. To remove the cluster, follow the
[hello sandbox clean up](../../getting-started/hello-sandbox/README.md#clean-up).
