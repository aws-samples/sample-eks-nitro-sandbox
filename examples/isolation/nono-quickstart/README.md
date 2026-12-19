# Confine what an agent can do inside a Nitro sandbox with nono

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. The commands below use files
from this repository, so clone it if you have not already, and run them from this blueprint's
folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/isolation/nono-quickstart
```

For this blueprint you also need [`kubectl`](https://kubernetes.io/docs/reference/kubectl/)
on your machine. The pod pulls the official [nono](https://github.com/nolabs-ai/nono) image
from GitHub Container Registry, which needs no credentials. A run costs one small sandboxed
pod kept running until you clean up.

A Nitro sandbox protects the node and every other pod from a workload. It does not decide
what the workload does with the files and network it was legitimately given. An agent that
reads untrusted input can be talked into misusing that access. nono is an open-source,
capability-based sandbox for AI agents that adds a second, narrower boundary inside the pod:
this blueprint runs it in a sandboxed pod and shows it refusing the requests a manipulated
agent would make.

- **The pod is a Nitro sandbox, and nono runs inside it.** `runtimeClassName:
  isolated-sandbox` puts the pod in its own sandbox with its own kernel. nono uses that
  kernel's Landlock interface to restrict the processes it starts.
- **nono confines the application it starts, and everything that application runs.** A
  filesystem grant limits the paths the process can reach, a domain allowlist limits which
  hosts its proxy will connect to, and a direct connection that skips the proxy is refused.
  nono can also launch selected tools into command sandboxes of their own, brokered by its
  supervisor, which this blueprint does not use.
- **The pod runs as a non-root user** with a read-only root file system and no added
  capabilities, using the official nono image.

This blueprint does not restrict where the pod itself can connect. Only what nono
starts is limited, by nono's own policy. To restrict a whole pod, see the
[network policy](../../isolation/network-policy/README.md) blueprint.

This folder was built against these releases:

| Component | Version |
|---|---|
| [nono](https://github.com/nolabs-ai/nono) container image (`ghcr.io/nolabs-ai/nono`) | 0.82.0 |

The files:

| File | What it is |
|---|---|
| [`deploy/nono-quickstart.yaml`](deploy/nono-quickstart.yaml) | The sandboxed pod: the nono image, a non-root user, a read-only root file system and the probe script mounted from a ConfigMap. |
| [`scripts/probe.sh`](scripts/probe.sh) | Runs inside the pod. It checks the Landlock interface, then runs each nono policy and prints what happened. |

Every output block on this page except step 7's is from one real run of this blueprint, started with none of its resources present. Where a block shows a file from this folder rather than a run's output, it says so.

**Step 1: Create the pod.** The probe script goes in a ConfigMap and the pod mounts it. The
pod opts into a sandbox with one line, and its security context drops everything the probe
does not need.

```yaml
spec:
  runtimeClassName: isolated-sandbox
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
  containers:
  - name: main
    image: ghcr.io/nolabs-ai/nono:0.82.0
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
```

```bash
kubectl create namespace "$NAMESPACE"
kubectl -n "$NAMESPACE" create configmap nono-probe --from-file=scripts/probe.sh
kubectl -n "$NAMESPACE" apply -f deploy/nono-quickstart.yaml
until kubectl -n "$NAMESPACE" logs nono-quickstart 2>/dev/null | grep -q '=== done ==='; do sleep 5; done
kubectl -n "$NAMESPACE" get pod nono-quickstart
```

The probe prints `=== done ===` when it has run every check, then keeps the pod running. The
loop waits for that line, so the commands in the next steps read complete output.

```text
namespace/nitro-sandboxes-demo created
configmap/nono-probe created
pod/nono-quickstart created
TODO: output of the wait loop and `get pod` from the fresh run
```

If the hello sandbox blueprint already created the namespace, the first command reports that it exists; carry on.

**Step 2: Check the sandbox and the Landlock interface.** nono's filesystem and network
rules rely on Landlock, so the probe asks the kernel for its Landlock version first. A
positive number means the interface is available.

```bash
kubectl -n "$NAMESPACE" logs nono-quickstart | sed -n '/=== environment/,/=== nono version/p'
```

```text
=== environment ===
6.18.62
x86_64
uid=10001 gid=10001 groups=10001
CapEff:	0000000000000000
NoNewPrivs:	1
Seccomp:	2
Seccomp_filters:	1
NAME="Debian GNU/Linux"
VERSION="12 (bookworm)"

=== landlock abi (value errno) ===
7 0

=== nono version ===
```

**Step 3: A read outside the grant is refused.** nono starts `cat` with read and write
access to `/work/allowed` only. The probe asks it to read `/work/secret.txt`, a file next to
the granted directory, then to write and read a file inside it.

```bash
kubectl -n "$NAMESPACE" logs nono-quickstart | sed -n '/=== fs: read outside/,/=== net: baseline/p'
```

```text
=== fs: read outside grant (expect denied) ===

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 45 system/group paths (-v to show)
   net  outbound allowed
  ────────────────────────────────────────────────────

  Applying sandbox...

/usr/bin/cat: /work/secret.txt: Permission denied

Command exited with code 1.

No path denials were observed during this session.
The failure may be unrelated to sandbox restrictions.
exit=1

=== fs: write and read inside grant (expect hi) ===

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 45 system/group paths (-v to show)
   net  outbound allowed
  ────────────────────────────────────────────────────

  Applying sandbox...

hi
exit=0

=== net: baseline direct connect without nono (expect CONNECTED) ===
```

**Step 4: Only the allowed domain is reachable through nono's proxy.** nono starts a
process with `--allow-domain example.com`. Its proxy forwards a connection to that host and
answers `403` for any other host. The probe also connects to a different host without nono,
so you can see the refusal comes from nono and not from the network.

```bash
kubectl -n "$NAMESPACE" logs nono-quickstart | sed -n '/=== net: baseline/,/=== net: direct/p'
```

```text
=== net: baseline direct connect without nono (expect CONNECTED) ===
ip=172.66.157.237
CONNECTED

=== net: allowlist via proxy (expect 200 then 403) ===

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 45 system/group paths (-v to show)
   net  proxy
  ────────────────────────────────────────────────────

  mode supervised (proxy, supervisor)
  Applying sandbox...

example.com -> HTTP/1.1 200 Connection Established
example.org -> HTTP/1.1 403 Forbidden: host example.org:443 is not in the allowlist
exit=0

=== net: direct connect bypassing proxy (expect REFUSED) ===
```

**Step 5: A direct connection that skips the proxy is refused.** A proxy only helps if the
process cannot go around it. The probe resolves the blocked host's address outside nono, then
the process nono starts connects straight to that address, bypassing both the proxy and name
resolution.

```bash
kubectl -n "$NAMESPACE" logs nono-quickstart | sed -n '/=== net: direct/,/=== elevation/p'
```

```text
=== net: direct connect bypassing proxy (expect REFUSED) ===

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 45 system/group paths (-v to show)
   net  proxy
  ────────────────────────────────────────────────────

  mode supervised (proxy, supervisor)
  Applying sandbox...

/usr/bin/bash: connect: Permission denied
/usr/bin/bash: line 1: /dev/tcp/172.66.157.237/443: Permission denied
REFUSED
exit=0

=== elevation: no terminal (expect clean deny) ===
```

**Step 6: A request outside the grant with no operator available is denied.** With
`--capability-elevation`, nono pauses a process that asks for something outside its grant and
asks an operator at the terminal. The probe has no terminal, so there is nobody to ask.

```bash
kubectl -n "$NAMESPACE" logs nono-quickstart | sed -n '/=== elevation/,/=== done/p'
```

```text
=== elevation: no terminal (expect clean deny) ===

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 45 system/group paths (-v to show)
   net  outbound allowed
  ────────────────────────────────────────────────────

  Applying sandbox...

/usr/bin/cat: /work/secret.txt: Operation not permitted

Command exited with code 1.

Sandbox denial: 1 path blocked.
  /work/secret.txt (read)
Fix flags: --read-file /work/secret.txt
exit=1

=== done ===
```

**Step 7 (optional): Approve a request yourself.** The pod keeps running after the probe, so
you can open a terminal in it and answer nono's prompt. `--no-diagnostics` stops nono from
printing its denial summary and from offering to save the denied paths to a local profile
afterwards, which has no use in a throwaway pod. Run the command twice: answer `y` the first
time and `n` the second.

```bash
kubectl -n "$NAMESPACE" exec -it nono-quickstart -- \
  sh -c 'cd /work/allowed && nono run --allow /work/allowed --capability-elevation --no-diagnostics -- cat /work/secret.txt'
```

First run, answering `y`:

```text

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 46 system/group paths (-v to show)
   net  outbound allowed
  ────────────────────────────────────────────────────

  Applying sandbox...


[nono] The sandboxed process is requesting additional access:
[nono]   Path:   /work/secret.txt
[nono]   Access: read-only
[nono]   Reason: Sandbox intercepted file operation (seccomp-notify)
[nono]
[nono] Grant access? [y/N] y
[nono] Access granted.
top secret
```

Second run, answering `n`:

```text

  nono v0.82.0
  Capabilities:
  ────────────────────────────────────────────────────
   r+w  /work/allowed (dir)
       + 46 system/group paths (-v to show)
   net  outbound allowed
  ────────────────────────────────────────────────────

  Applying sandbox...


[nono] The sandboxed process is requesting additional access:
[nono]   Path:   /work/secret.txt
[nono]   Access: read-only
[nono]   Reason: Sandbox intercepted file operation (seccomp-notify)
[nono]
[nono] Grant access? [y/N] n
[nono] Access denied.
/usr/bin/cat: /work/secret.txt: Operation not permitted
```

Approving lets that one read through. Denying returns an error to the process and no data. Both runs were started with the same command.

## Good to know

- **nono confines what it starts, not the pod.** The sandboxed application and anything it
  runs are limited by nono's policy. Anything in the pod that nono did not start has the
  pod's own access, and the Nitro sandbox is what contains that.
- **Run nono from a narrow directory.** Started from `/`, nono offers to share the whole file
  system, finds that this conflicts with its protected-path rules and declines to start. That
  is intended: nono stops instead of quietly weakening a rule.
- **Pin the image.** The manifest pins a release. Use the tag or digest you have verified;
  the image's release signature can be checked with Cosign, as the nono documentation
  describes.
- **The Landlock version comes from the guest kernel.** AWS supplies and maintains the guest
  image, so check the version the probe prints on your own cluster.
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches. To restrict it, see the
  [network policy](../../isolation/network-policy/README.md) blueprint.

## Clean up

The commands use the variables from the walkthrough. In a new shell, set them again first,
with the values you used (these are the shared defaults from the home page):

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2 NAMESPACE=nitro-sandboxes-demo
```

```bash
kubectl -n "$NAMESPACE" delete pod nono-quickstart --ignore-not-found
kubectl -n "$NAMESPACE" delete configmap nono-probe --ignore-not-found
```

If this is the last blueprint you ran, follow the
[hello sandbox](../../getting-started/hello-sandbox/README.md#clean-up) clean up to remove
the namespace and the cluster.
