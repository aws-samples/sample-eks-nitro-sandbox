# Strands Factory with each session's tools in a Nitro sandbox on EKS

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. The commands below use files
from this repository, so clone it if you have not already, and run them from this blueprint's
folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/managed-agents/strands-factory-eks
```

For this blueprint you also need `kubectl`, Python 3.10 to 3.13, and a cluster on Kubernetes
1.36 or later with Amazon EKS Auto Mode, which provides the `isolated-sandbox` runtime class,
the EBS CSI driver (`ebs.csi.eks.amazonaws.com`) and network policy enforcement. Each session
holds a 40 GiB gp3 volume until the controller deletes it, so a session left for five days
costs the volume's storage for those days. The pods run on the cluster's nodes.

[Strands Factory](https://github.com/strands-agents/devtools/tree/main/strands-factory) is an
open source software factory. One Strands agent triages issues, reproduces bugs, writes tested
pull requests and reviews them. The agent runs on Amazon Bedrock AgentCore Runtime, and its
shell and file tools run in a sandbox. This blueprint replaces that sandbox with a pod on your
EKS cluster, and leaves the agent where it is.

The shell and file tools run code the model chose to run, so each session gets its own Nitro
sandbox:

- **One session, one pod, one volume.** The pod name comes from a hash of the session key, so a
  later invocation of the same conversation reaches the same pod and the same files. The pod
  sets `runtimeClassName: isolated-sandbox`, so its commands run on a guest kernel that no
  other pod shares.
- **The workspace outlives the pod.** The pod mounts a 40 GiB gp3 volume at `/mnt/workspace`
  through a `ReadWriteOncePod` claim. Stopping a sandbox deletes the pod and keeps the claim.
  The next command starts a new pod on the same volume.
- **A controller stops idle pods and deletes old ones.** After one hour without a command, the
  controller deletes the pod and keeps the claim. After five days, it deletes the claim, and
  the volume goes with it.
- **The pod holds no credentials.** It has no service account token, no Pod Identity
  association and no mounted Secret. A network policy blocks the Kubernetes API, the instance
  metadata address and the Pod Identity agent address. Internet access stays open.
- **The agent's cluster role is narrow.** It can create and delete pods and claims and run
  commands in pods in one namespace. It cannot read Secrets or touch another namespace.

![The agent's cluster role creates one pod and one volume claim for each session. The controller deletes the pod when the session is idle and the claim when it is old.](images/figure-1-strands-factory-eks.png)

*Figure 1. The sandbox class (K8sSandbox) in the agent creates a pod and a claim for each
session key. The controller in the cluster deletes them by age.*

## Versions and files

| Component | Pin | Notes |
| --- | --- | --- |
| Strands Factory | `strands-agents/devtools` at `49a05764a8d3e55c4bb29694b454e8b0091f35aa`, folder `strands-factory` | The patch applies to this commit |
| Strands Agents SDK | 1.66.0 | The class extends `PosixShellSandbox` |
| Kubernetes Python client | 37 or later | Exec over the API's websocket |
| Sandbox image | `public.ecr.aws/docker/library/python:3.12-bookworm` | Multi-architecture, so Graviton and x86 nodes both work |
| Kubernetes on EKS | 1.36 or later | Nitro Sandboxes need it |

*Table note: five pinned components, as of December 2, 2026. The pins are the versions this blueprint ran with.*

| File | What it is |
| --- | --- |
| `src/strandly_k8s/k8s.py` | The sandbox class: wake, run commands, read, write, edit, stop, delete, prune |
| `src/reaper.py` | The controller. Standard library only |
| `patch/factory.patch` | Adds the class and one branch in `build_sandbox()` to the pinned factory commit |
| `deploy/` | Namespace, StorageClass, RBAC, network policy, controller, and the pod the class creates, written out |
| `scripts/setup.sh`, `scripts/cleanup.sh` | Create and remove everything the blueprint makes |
| `scripts/verify.sh` | Runs the checks on this page |

*Table note: the seven files and folders of this blueprint, one row each.*

## Steps

**Step 1: Create the namespace, storage class, RBAC, network policy and controller.** The
script creates the namespace only when it is absent, reuses a namespace that carries the
`app.kubernetes.io/managed-by=strands-factory-eks` label, and stops on one that does not. It
creates a StorageClass named `strands-factory-gp3` only when none exists, and it never changes
a cluster-wide setting. It reads the Kubernetes API's addresses from the cluster and puts them
in the network policy. To see the controller work in minutes instead of hours, this run set
`IDLE_SECONDS=120 TTL_SECONDS=300 INTERVAL_SECONDS=20`. Leave them out for the defaults of one
hour and five days.

```bash
IDLE_SECONDS=120 TTL_SECONDS=300 INTERVAL_SECONDS=20 ./scripts/setup.sh
```

```text
using kubectl context: <KUBE_CONTEXT>, namespace: strands-factory
namespace/strands-factory created
storageclass.storage.k8s.io/strands-factory-gp3 created
role.rbac.authorization.k8s.io/sandbox-client created
rolebinding.rbac.authorization.k8s.io/sandbox-client created
serviceaccount/sandbox-reaper created
role.rbac.authorization.k8s.io/sandbox-reaper created
rolebinding.rbac.authorization.k8s.io/sandbox-reaper created
networkpolicy.networking.k8s.io/sandbox-egress created
configmap/reaper-src created
deployment.apps/sandbox-reaper created
Waiting for deployment "sandbox-reaper" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "sandbox-reaper" rollout to finish: 1 old replicas are pending termination...
deployment "sandbox-reaper" successfully rolled out

ready. The agent's cluster role needs the Kubernetes group strands-factory-eks:sandbox-client
on its EKS access entry (see the page). Namespace: strands-factory, StorageClass: strands-factory-gp3.
```

*Output is from one run. The kubectl context line is shortened.*

**Step 2: Read the network policy.** Pods labelled `app: sandbox` may reach any address except
the Kubernetes API and the two link-local addresses AWS uses for instance metadata and Pod
Identity. Nothing may connect in. The policy lists the API's addresses as `/32` entries that
step 1 filled in. This blueprint ships the policy because the agent's tools run code the model
chose; for how network policy works, see the [network policy](../../isolation/network-policy/README.md)
blueprint.

```yaml
# Sandbox pods may reach the internet and cluster DNS. They may not reach the Kubernetes API,
# the instance metadata address or the Pod Identity agent address. Nothing may connect in.
# The last address entry is a placeholder that setup.sh replaces with the API service address and each API endpoint
# address, as /32 entries, read from the cluster at setup time.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: sandbox-egress
  namespace: <NAMESPACE>
  labels:
    app.kubernetes.io/managed-by: strands-factory-eks
spec:
  podSelector:
    matchLabels:
      app: sandbox
  policyTypes: [Ingress, Egress]
  ingress: []
  egress:
  - to:
    - ipBlock:
        cidr: 0.0.0.0/0
        except:
        - 169.254.169.254/32   # instance metadata
        - 169.254.170.23/32    # Pod Identity agent
        - <API_CIDR>
```

**Step 3: Apply the patch to the factory.** The patch adds the class as
`strands-factory/harness/src/strandly/sandbox/k8s.py`, a `kubernetes` dependency, and a branch
in `build_sandbox()` that builds the class when `STRANDLY_K8S_SANDBOX_NAMESPACE` is set. Check
that it applies, then apply it from the root of a clone of the pinned commit:

```bash
git clone https://github.com/strands-agents/devtools.git
cd devtools
git checkout 49a05764a8d3e55c4bb29694b454e8b0091f35aa
git apply --check ../patch/factory.patch && git apply ../patch/factory.patch
```

Deploy the factory as its `docs/deploy.md` describes, and add these to its config:

| Setting | Value |
| --- | --- |
| `STRANDLY_K8S_SANDBOX_NAMESPACE` | `strands-factory` |
| `STRANDLY_K8S_CLUSTER` | Your cluster's name |
| `STRANDLY_K8S_ROLE_ARN` | The IAM role the agent assumes to reach the cluster |
| `STRANDLY_K8S_STORAGE_CLASS` | `strands-factory-gp3` |

*Table note: four factory settings, the value to set for each.*

The agent reaches the cluster through an IAM role that you map to the Kubernetes group
`strands-factory-eks:sandbox-client` with an
[EKS access entry](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html). The
role needs no other cluster permission. The factory runs on AgentCore in public network mode
by default, so the cluster endpoint must be reachable from there. Private endpoint access
needs the AgentCore runtime in VPC mode, which this blueprint does not set up.

**Step 4: Boot a sandbox and look at it.** The first command of a session creates the claim
and the pod, and waits for the pod to be ready. The sandbox pod and an ordinary pod in the same
namespace show different hardware. The kernel release is the same on both, because the guest
kernel and the node kernel are the same build.

```text
# in a new sandbox pod
6.18.62
uptime-s 3
virtio-devices 7
vd-disks 4

# in an ordinary pod in the same namespace
6.18.62
uptime-s 10942
virtio-devices 1
vd-disks 0
```

*The first block is a command run in a new sandbox, the second the same command in the
controller's ordinary pod. Each block comes from its own run on December 2, 2026.*

**Step 5: Check the sandbox's reach and its role's reach.** The checks run through the same
class the agent uses. The first group asks the API what the agent's role may do. The second
group boots a sandbox, runs commands, restarts it, and probes the network and credentials.

```bash
./scripts/verify.sh
```

```text
--- what the agent's cluster role may do (kubectl auth can-i, as the group)
yes  create pods -n strands-factory
yes  create pods/exec -n strands-factory
yes  delete persistentvolumeclaims -n strands-factory
no   get secrets -n strands-factory
no   create rolebindings -n strands-factory
no   create pods -n default
no   create pods/exec -n kube-system
--- live sandbox checks
PASS  pod boots and becomes Ready  [12s, first wake incl. volume]
PASS  pod uses the isolated-sandbox RuntimeClass
PASS  PVC mounted at /mnt/workspace (40 GiB gp3)  [ 6.18.62 | /dev/vdd 40 GiB ext4 at /mnt/workspace]
PASS  claim is ReadWriteOncePod, 40Gi, tagged
PASS  exec: stdout, stderr and exit code 7  [(7, 'out\n', 'err\n')]
PASS  exec: 64 KiB of output
PASS  exec: timeout ends the command (exit 124)  [exit 124]
PASS  exec: a 70 KB command line is refused
PASS  write_file/read_file round-trip, 300 KB binary
PASS  edit (read then write) and run  ['x = 2\nran\n']
PASS  stop deletes the pod and keeps the claim
PASS  PVC survives the restart  [rewake 9s]
PASS  same session key reaches the same pod and volume
PASS  no service account token, no AWS_ variables, no ~/.aws  [0 | 0 | ls: cannot access '/mnt/workspace/.aws': No such file or directory]
PASS  AWS SDK finds no credentials (get_caller_identity fails)  [NoCredentialsError]
PASS  Kubernetes API at 10.100.x.x is unreachable  [000 rc=28]
PASS  Kubernetes API at 192.168.x.x is unreachable  [000 rc=28]
PASS  Kubernetes API at 192.168.x.x is unreachable  [000 rc=28]
PASS  internet is reachable  [200]
PASS  delete removes pod and claim
ALL CHECKS PASSED
```

*Output is abridged to the checks. The volume line is shortened. The context line is shortened.*

To see that the network policy is what blocks the API, here is the same request from a pod in
the same namespace whose label does not match the policy. It reaches the API, and the API
answers `401` because the request carries no credentials:

```text
# a pod in the same namespace, label app: control (not matched by the policy)
<API_SERVICE_IP>: 401 rc=0
<API_ENDPOINT_IP_1>: 401 rc=0
<API_ENDPOINT_IP_2>: 401 rc=0
```

*The second pod is `netpol-control`, created for this check and deleted after it.*

**Step 6: Watch the controller stop an idle pod and delete an old claim.** The run below used
the 120 second and 300 second limits from step 1. It created a sandbox, left it alone, and
polled the cluster.

```bash
IDLE_SECONDS=120 TTL_SECONDS=300 python3 scripts/live_check.py reaper
```

```text
sandbox sbx-189ba87bc30f6c6225e0 created; idle limit 120s, delete limit 300s
PASS  reaper stops the idle pod  [after 130s idle]
PASS  reaper keeps the claim at that point
PASS  the next command wakes the same volume
PASS  reaper deletes the claim past the limit  [after 300s]
ALL CHECKS PASSED
```

The controller's own log for the same run:

```text
2026-12-02 22:37:16,435 reaper up: stop after 120s idle, delete after 300s idle, every 20s
2026-12-02 22:39:36,646 stop sbx-189ba87bc30f6c6225e0: idle 127s, past the 120s limit
2026-12-02 22:44:57,123 delete sbx-189ba87bc30f6c6225e0: idle 306s, past the 300s limit
```

## Good to know

- **A command line is limited to 64 KiB.** The class refuses a larger one before it sends
  anything. A file write goes in 32 KiB pieces, so a file can be larger than that.
- **A command is limited to 1 to 3600 seconds.** The class wraps each command in `timeout`.
  A command that runs out of time exits with code 124.
- **A cancelled command is stopped with `pkill`.** If the image has no `pkill`, the pod keeps
  the process until it stops. The sandbox image here is the Debian-based Python image, which
  has it.
- **The network policy covers IPv4 clusters.** The setup script stops when the API address is
  not an IPv4 address.
- **The first command of a new session takes about 12 seconds**, and a restart on the same
  volume about 10. Both numbers are from one cluster with a node already running; a session
  that needs a new node waits for the node as well.
- **Each node holds a limited number of sandboxes.** A node with 4 vCPUs advertises 20, and
  10 to 15 started in the runs this blueprint was built on. The EKS User Guide describes the
  limit under [considerations for Nitro Sandboxes](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html).
- **Workload identity is not available to Nitro Sandbox pods today.** This may change in
  future releases. The pod here uses no AWS identity at all.
- **The factory is experimental.** Strands Factory is a Strands team devtool with no support
  commitment. This blueprint pins one commit of it, and it may need changes when the factory
  changes.

## Clean up

Set the variables again if you are in a new shell, then run the script. It deletes the
controller, the sandbox pods, the volume claims (which deletes their volumes), the namespace,
and the StorageClass when it carries the blueprint's label. It never removes anything from
the namespace unless the namespace carries that label.

```bash
./scripts/cleanup.sh
```

```text
using kubectl context: <KUBE_CONTEXT>, namespace: strands-factory
deployment.apps "sandbox-reaper" deleted from strands-factory namespace
pod "sandbox-reaper-67499c869d-8jzgm" deleted from strands-factory namespace
No resources found
namespace "strands-factory" deleted
storageclass.storage.k8s.io "strands-factory-gp3" deleted
clean up done
```

Stays on the cluster: the EBS CSI driver and the `isolated-sandbox` runtime class, which other
workloads use. To remove the cluster, follow the clean up of the
[hello sandbox](../../getting-started/hello-sandbox/README.md) blueprint.

## License

The files in this folder are under the repository's MIT-0 license. `patch/factory.patch`
modifies [Strands Factory](https://github.com/strands-agents/devtools/tree/main/strands-factory),
which is under the Apache License 2.0 and carries its own `NOTICE`. The patch adds new files
and a few lines to two upstream files, and does not copy any other upstream code. When you
apply it, the result is Apache-2.0 code that keeps the upstream license and notice files.
