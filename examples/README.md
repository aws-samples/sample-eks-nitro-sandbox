# AWS Nitro Sandbox on Amazon EKS Blueprints

In a standard Amazon EKS cluster, pods on the same node share a Linux kernel. A container
escape or kernel vulnerability can expose one workload to another. Isolated and confidential
pods address this by running each pod inside its own Nitro sandbox, a dedicated
hardware-isolated environment backed by the AWS Nitro System. The feature is based on
[Amazon EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html).
Each sandbox runs as a first-level guest with direct hardware-assisted virtualization, not
through emulation or nested virtualization. The Nitro hypervisor enforces memory and CPU
isolation between sandboxes, providing a hardware trust boundary around every pod.

Isolated and confidential pods are opt-in. You select the feature per pod by setting
`runtimeClassName` to `isolated-sandbox` or `confidential-sandbox` in the pod spec. Pods
without this setting continue to use the default container runtime. For requirements and
concepts, see
[Sandboxing on Amazon EKS with isolated and confidential pods](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)
in the Amazon EKS User Guide.

This site holds runnable blueprints for the feature, including the code from the blog post
[AWS Nitro Sandboxes: Hardware-enforced workload isolation on Amazon EKS](https://aws.amazon.com/blogs/containers/aws-nitro-sandboxes-hardware-enforced-workload-isolation-on-amazon-eks/).

The Getting started blueprints build on each other:

- [Hello sandbox](getting-started/hello-sandbox/README.md): a plain pod that opts into a sandbox with one line, and a variant with no network.
- [Coding agent](getting-started/coding-agent/README.md): Claude Code in a sandbox that reads a GitHub issue, fixes it and opens a pull request.
- [Warm pool](getting-started/warm-pool/README.md): a pool of pre-booted sandboxes and a claim that adopts one in under 1 second.

The hello sandbox blueprint is all you need to see the isolation boundary. The coding agent
and warm pool blueprints each start from a cluster that has finished the hello sandbox blueprint,
and do not depend on each other. The coding agent blueprint needs Amazon Bedrock, a container
registry and a GitHub repository; the warm pool blueprint needs the agent-sandbox controller.

The other blueprints are in the left menu, grouped by section.

## How it works

From the outside, a sandboxed pod is just a pod: the scheduler places it, it gets an IP
from your VPC, it mounts volumes through the same CSI drivers, and it answers to
`kubectl exec`, `logs` and `port-forward`. What changes is what sits between the kubelet
and your containers. Instead of starting them on the node's kernel, containerd on the node
launches a Nitro sandbox for the pod: a dedicated hardware-isolated environment with its
own kernel, created by the Nitro hypervisor, which enforces the CPU and memory isolation
between sandboxes. The sandbox is a lightweight VM, and a first-level guest rather than
anything emulated or nested. The pod's containers run in it and share its kernel with each
other, and that kernel belongs to the pod alone.

Everything you control is a standard pod field:

- **Two RuntimeClasses.** `isolated-sandbox` gives the pod its own VM and protects the
  node and the other pods from it. `confidential-sandbox` also treats the node as
  untrusted, and needs a Cedar policy and KMS attestation conditions (see the user guide).
- **One annotation.** `sandbox.amazonaws.com/network-isolated: "true"` boots the VM with
  no network interface besides loopback: no other interface has an address, and there is
  no route out, no DNS, no instance metadata and no Pod Identity credentials. `kubectl
  exec`, `cp` and `logs` keep working, because they use the VM's internal control channel.
- **A Cedar policy per pod.** In isolated mode it is generated for you; in confidential
  mode it pins down what the pod may run and becomes part of what the sandbox attests to.

*Figure 1: The isolation boundary. A sandboxed pod runs in its own Nitro sandbox, a
lightweight VM with its own kernel; the node's kubelet still sees an ordinary pod.*

![Inside the EKS node, which is an EC2 instance, a frame labelled Nitro sandbox, hardware-isolated CPU and memory, its own kernel, this pod only, holds the pod's containers with their unchanged image and spec; the node's kubelet and containerd reach it through a runtimeClassName of isolated-sandbox for exec, logs, port-forward, volumes and VPC networking, while regular pods with no runtimeClassName keep sharing the node kernel directly.](images/figure-1-isolation-boundary.png)

## DNS in a sandboxed pod

`dnsPolicy: ClusterFirst` works in both runtime classes. The kubelet writes the pod's
`/etc/resolv.conf`, and the sandbox guest uses it as written, so a sandboxed pod resolves
names the way an ordinary pod does. `ClusterFirst` is also the default, so a pod that sets
no `dnsPolicy` behaves the same.

The check ran six pods on an EKS Auto Mode cluster, in one namespace with no network policy:
an `isolated-sandbox` pod and a `confidential-sandbox` pod for each of `dnsPolicy:
ClusterFirst`, no `dnsPolicy` (the API server fills in `ClusterFirst`) and `dnsPolicy:
Default`. The cluster also had the CoreDNS add-on installed, and the `kube-dns` Service
address was `10.100.0.10`. Each pod runs the same container: it prints its
`/etc/resolv.conf`, then looks up a cluster Service name, a short name that needs the search
path, an external name and a name that does not exist.

```yaml
spec:
  runtimeClassName: isolated-sandbox   # or confidential-sandbox
  dnsPolicy: ClusterFirst              # the default; leave it out and nothing changes
```

A confidential pod's generated Cedar policy refuses `kubectl exec`, so the probe prints to
the pod's logs and the result is read with `kubectl logs`. The isolated pods answer `exec`
too, and `kubectl exec <pod> -- cat /etc/resolv.conf` printed the same file their logs show.

```bash
kubectl get pods -n <NAMESPACE> \
  -o custom-columns=NAME:.metadata.name,RUNTIME:.spec.runtimeClassName,DNSPOLICY:.spec.dnsPolicy
```

```text
NAME                RUNTIME                DNSPOLICY
conf-clusterfirst   confidential-sandbox   ClusterFirst
conf-default        confidential-sandbox   Default
conf-unset          confidential-sandbox   ClusterFirst
iso-clusterfirst    isolated-sandbox       ClusterFirst
iso-default         isolated-sandbox       Default
iso-unset           isolated-sandbox       ClusterFirst
```

`conf-unset` and `iso-unset` set no `dnsPolicy`, and the API server stored `ClusterFirst`.
The probe's output for the `confidential-sandbox` pod with `dnsPolicy: ClusterFirst`
(`kubectl logs conf-clusterfirst`, kernel line left out):

```text
mode:    confidential-sandbox dnsPolicy=ClusterFirst
--- /etc/resolv.conf
search clusterfirst-dns-sample.svc.cluster.local svc.cluster.local cluster.local us-west-2.compute.internal
nameserver 10.100.0.10
options ndots:5
--- lookups
kubernetes.default.svc.cluster.local -> 10.100.0.1
kubernetes.default -> 10.100.0.1
aws.amazon.com -> 3.163.24.96
nonexistent.invalid -> no answer (getent exit 2)
probe-done
```

The `isolated-sandbox` pod printed the same `resolv.conf` and the same answers for the two
cluster names, and an address for `aws.amazon.com`. `10.100.0.1` is the `kubernetes` Service
in the `default` namespace, and `getent` exits with 2 for a name that does not exist. The
`aws.amazon.com` address differs from pod to pod because the name has several addresses.

With `dnsPolicy: Default` the pod takes the node's resolver instead. Both runtime classes
printed this (the nameserver shown here stands for the VPC's resolver address):

```text
--- /etc/resolv.conf
search us-west-2.compute.internal
nameserver <VPC resolver address>
--- lookups
kubernetes.default.svc.cluster.local -> no answer (getent exit 2)
kubernetes.default -> no answer (getent exit 2)
aws.amazon.com -> 3.163.24.15
nonexistent.invalid -> no answer (getent exit 2)
```

Both blocks are abridged from the run's logs; the other four pods' output matched them
(the resolver lines, the cluster names and the missing name; the `aws.amazon.com` address
varied).

Keep `ClusterFirst` for a pod that calls other Services by name. Use `Default` only for a
pod that must not resolve cluster names. A pod booted with
`sandbox.amazonaws.com/network-isolated: "true"` has no network, so it has no DNS to
configure.

## Prerequisites

- An AWS account and the [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
  configured for it.
- [`eksctl`](https://eksctl.io/installation/) and
  [`kubectl`](https://kubernetes.io/docs/tasks/tools/).
- [Git](https://git-scm.com/downloads), to clone this repository: each blueprint applies
  manifests and builds images from files in its folder.
- A shell for the scripts: bash 4 or later. Linux and
  [AWS CloudShell](https://docs.aws.amazon.com/cloudshell/latest/userguide/welcome.html) have
  it. macOS ships bash 3.2, so install a newer one with `brew install bash`, or run from
  CloudShell. A script that needs bash 4 stops with a message when the shell is older. The
  `setup/ubuntu-ami` build scripts and `scripts/second-review.sh` also use GNU tool options
  (`realpath -m`, `find -printf`), so run them on Linux.
- For the coding agent blueprint: [Docker](https://docs.docker.com/get-docker/), Git
  with `user.name` and `user.email` set, a GitHub account with the
  [GitHub CLI](https://cli.github.com/) (`gh`) signed in, and access to an Anthropic Claude
  model in [Amazon Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html)
  in your Region. The pod uses `us.anthropic.claude-sonnet-5-5`; change
  `ANTHROPIC_MODEL` in the coding agent blueprint's `fix-issue.yaml` to use another.

Clone this repository and run each blueprint's commands from that blueprint's folder; each
blueprint's page starts with the `git clone` and `cd` for its folder. They use these values;
change them if you like:

```bash
export CLUSTER_NAME=sandbox-demo
export AWS_REGION=us-west-2
export NAMESPACE=nitro-sandboxes-demo
```

The manifests name `us-west-2` where a Region is needed. If you use another Region, change
it in the coding agent blueprint's `fix-issue.yaml` and `egress-policy.yaml`.
