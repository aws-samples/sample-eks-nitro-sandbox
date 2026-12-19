# Migrate a workload from Kata Containers or gVisor to Nitro sandboxes

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page. The commands below use files from this repository, so clone it if you have not
already, and run them from this sample's folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/isolation/migrate-to-eks-nitro-sandbox
```

## Prerequisites

This sample creates no cluster. It adds node groups and node pools to a cluster that you
already have, so you need these before the first step:

- The tools from the home page, and also Terraform 1.9 or later, Docker, `kustomize` and
  Python 3.12.
- An Amazon EKS Auto Mode cluster on Kubernetes 1.36 or later, with the `vpc-cni`, `kube-proxy` and `coredns` add-ons.

### Step 1: Create an Auto Mode cluster

This takes about 15 minutes. Skip it if you have an
Auto Mode cluster already, and go to step 2.

```bash
eksctl create cluster --name $CLUSTER_NAME --version 1.36 --region $AWS_REGION --enable-auto-mode
```

### Step 2: Add the three add-ons

Auto Mode runs the VPC CNI, `kube-proxy` and CoreDNS only
on its own nodes. The nodes of the Kata and gVisor node groups are managed nodes, so they need
the add-ons, and without CoreDNS their pods resolve no names. Terraform reads each add-on and
stops with the add-on name in the error if one is missing. Add the ones the cluster lacks:

```bash
for addon in vpc-cni kube-proxy coredns; do
  aws eks create-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name $addon
done
```

If a command says the add-on already exists, the cluster has it, and you can go on.

The disk test on Kata and gVisor needs two more add-ons, `eks-pod-identity-agent` and
`aws-ebs-csi-driver`. Other workloads on the cluster may use them, so the sample never changes or
removes an add-on that the cluster has already. Check which of the two the cluster has:

```bash
aws eks list-addons --cluster-name $CLUSTER_NAME --region $AWS_REGION \
  --query "addons[?@=='eks-pod-identity-agent' || @=='aws-ebs-csi-driver']"
```

If the list is empty, go on. Terraform installs both add-ons and the IAM role of the driver. They
are the sample's, so `terraform destroy` removes them. Terraform pins the versions in the variables
`pod_identity_agent_version` and `ebs_csi_driver_version` (`terraform/variables.tf`). To use another
version, list the ones your cluster version accepts and pass the one you choose:

```bash
aws eks describe-addon-versions --addon-name aws-ebs-csi-driver --kubernetes-version <cluster version> \
  --query 'addons[0].addonVersions[].addonVersion'
terraform -chdir=terraform apply -var ebs_csi_driver_version=<version>
```

For `eks-pod-identity-agent`, use `-var pod_identity_agent_version=<version>` in the same way.

If the list names both add-ons, leave them alone. Before you go on, check that the driver has an IAM role, from
Pod Identity or from IAM roles for service accounts:

```bash
aws eks list-pod-identity-associations --cluster-name $CLUSTER_NAME --region $AWS_REGION \
  --namespace kube-system --service-account ebs-csi-controller-sa --query 'associations[].associationArn'
aws eks describe-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION \
  --addon-name aws-ebs-csi-driver --query addon.serviceAccountRoleArn
```

If neither command prints a role, stop. The sample does not change the add-on. The disk test on Kata
and gVisor does not work without a role. If a role is there, add `-var install_ebs_csi_addons=false` to
every `terraform plan`, `apply` and `destroy` command. Terraform then installs no add-on and creates no role.

If the list names one add-on, add `-var install_ebs_csi_addons=false` and skip the disk test on Kata and
gVisor. The test needs both add-ons.

### Step 3: Check the cluster

The add-on list holds all three names, and Auto Mode is on:

```bash
aws eks list-addons --cluster-name $CLUSTER_NAME --region $AWS_REGION --query addons
aws eks describe-cluster --name $CLUSTER_NAME --region $AWS_REGION \
  --query 'cluster.[computeConfig.enabled,computeConfig.nodeRoleArn]'
```

```text
[
    "coredns",
    "kube-proxy",
    "metrics-server",
    "vpc-cni"
]
[
    true,
    "arn:aws:iam::123456789012:role/eksctl-my-auto-mode-cluster-cluster-AutoModeNodeRole-<suffix>"
]
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names by placeholders. The cluster may list more add-ons, such as `metrics-server`, which `eksctl` adds. The account number and the role name are yours, and
`123456789012` stands for your account in every example on this page. Terraform reuses the
Auto Mode node role for its own node class and creates a separate IAM role for each managed
node group.

A team that runs untrusted code in Kata Containers with QEMU, or in gVisor, already has
a working sandbox. This sample runs one workload on both community runtimes. It moves the workload to Nitro
sandboxes with a rolling update, removes both community node groups, and measures the same load on each runtime. The move is a change to four fields of a Deployment, and it is the same change
from either source runtime. The measurement shows what the change does to latency for this
workload.

The workload is `tool-runner`, a small HTTP API. `POST /run` runs one script from a fixed set
(a git clone, a pip install, a C build, a 64 MiB file write, and 20 calls to an in-cluster
service). It returns how long the script took. The app stands in for an agent tool server. The sample has
three parts:

1. In the two source phases, `tool-runner` runs first in `kata-qemu` pods and then in `gvisor`
   pods, each on its own managed node group. You run the load test in each phase.
2. In the migration, `scripts/migrate.sh` patches the Deployments to `isolated-sandbox`,
   waits for the rollout, then drains and deletes both community node groups.
3. In the Nitro phase, the same pods run in Nitro sandboxes, with every per-sandbox limit
   turned off. You run the same load test, and compare the three phases.

| Runtime | RuntimeClass | What isolates the pod | Where it runs |
|---|---|---|---|
| Kata Containers with QEMU | `kata-qemu` | A QEMU microVM, started with KVM | Managed node group `kata-qemu`, nested virtualization on |
| gVisor | `gvisor` | `runsc`, a user-space kernel that handles the pod's system calls | Managed node group `gvisor-runsc`, an ordinary instance |
| Nitro sandbox | `isolated-sandbox` | A Nitro guest VM that EKS Auto Mode starts | Auto Mode node pool `nitro` |

Table note: each row is one runtime in this sample, as of December 2026. The columns hold names, so no unit applies, and no level applies.

## Pieces of the sample

| Piece | What it is |
|---|---|
| `terraform/` | Reads your existing cluster. Adds a managed node group of one nested-virtualization instance for Kata, the `kata-deploy` Helm release (RuntimeClass `kata-qemu`), a managed node group of one ordinary instance for gVisor with the `gvisor` RuntimeClass, two Auto Mode node pools (`nitro`, `loadgen`), two ECR repositories, the namespace and an API token Secret. For the disk test it also adds the `eks-pod-identity-agent` and `aws-ebs-csi-driver` add-ons, so the managed node groups can mount an EBS volume, unless you set `install_ebs_csi_addons=false` because the cluster has them. It creates no cluster. |
| `app/` | The `tool-runner` image. Python standard library only, no database. |
| `load/` | The load tools image (`hey`, `stress-ng`, `iperf3` and `fio`), the driver `run_load.py`, `summarize.py`, `bench.py` for the runtime tests, and `disk-test/disk_test.py` with `disk-test/disk_report.py` for the EBS volume test. |
| `manifests/` | `base` (the workload), `kata-qemu` and `gvisor` (the source phases), `nitro-sandbox` (the Nitro phase, and the patch files `migrate.sh` applies). |
| `scripts/migrate.sh` | The migration from either source runtime, and the removal of both node groups, with a `--dry-run` flag. |

Table note: each row is one folder of this sample at this release. The rows are counts of nothing, so no unit applies, and no level applies.

## Instance type

QEMU needs `/dev/kvm`, and an EC2 instance has it only when nested virtualization is
on. In us-west-2 these families support it: c7i, c7i-flex, c8i,
c8i-flex, c8id, i7i, i7ie, m7i, m7i-flex, m8i, m8i-flex, m8id, r7i, r7iz, r8i, r8i-flex, r8id
and x8i. To list them, run:

```bash
aws ec2 describe-instance-types --filters Name=processor-info.supported-features,Values=nested-virtualization
```

The sample uses `m8i.2xlarge` (8 vCPU, 32 GiB) for the Kata node group, the gVisor
node group and both Auto Mode pools, so all three phases use the same instance type. The Kata
launch template turns nested virtualization on with `cpu_options { nested_virtualization =
"enabled" }`. gVisor needs no `/dev/kvm`, so its launch template leaves it off, and
`gvisor_instance_type` can name any x86_64 type.

## Create the infrastructure

Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars` and set
`cluster_name`. If the VPC has no NAT gateway, also set `subnet_ids` to public subnets and
`associate_public_ip = true`. Nodes need a route to ECR and the public registries.

```bash
cd terraform
terraform init
terraform plan
terraform apply
cd ..
```

Terraform creates the Kata node group with a launch template that turns on nested
virtualization, so QEMU gets `/dev/kvm`. QEMU shares the container image with the guest
through virtio-fs, so containerd keeps its default snapshotter and the node needs no user data.

`kata-deploy` (version in the table under [Versions](#versions)) then installs the
QEMU shim on nodes labeled `pool=kata` and creates the `kata-qemu` RuntimeClass. Check it:

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl get runtimeclass kata-qemu
kubectl get nodes -l pool=kata
```

```text
NAME        HANDLER     AGE
kata-qemu   kata-qemu   28s
NAME          STATUS   ROLES    AGE   VERSION
<kata-node>   Ready    <none>   79s   v1.36.7-eks-ea69a9e
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names by placeholders.

Terraform creates the gVisor node group from a second launch template. Its user data
(`terraform/userdata-gvisor.mime`) downloads `gvisor.tar.bz2` for the release in the variable
`gvisor_release`, checks it against the SHA-512 in `terraform/gvisor.tar.bz2.sha512`, and installs `runsc` and
`containerd-shim-runsc-v1`. Both values are in this repository, so the check does not depend on a file from the download bucket. The node runs the script as root at boot. Check a new release and its SHA-512 before you change the variable or the file. The user data puts the helper binaries in
`/usr/local/bin/gvisor-bin`, where `runsc` looks for them, and links the shim into `/usr/bin`, which is on the path
containerd uses. A `NodeConfig` section then registers the `runsc` handler in the containerd settings.
The sample supports x86_64 nodes only.
Terraform also creates the `gvisor` RuntimeClass (handler `runsc`, scheduled to nodes labeled
`pool=gvisor`). Check it:

```bash
kubectl get runtimeclass gvisor
kubectl get nodes -l pool=gvisor
```

```text
NAME     HANDLER   AGE
gvisor   runsc     2m23s
NAME           STATUS   ROLES    AGE   VERSION
<gvisor-node>  Ready    <none>   76s   v1.36.7-eks-ea69a9e
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names by placeholders.

The API token is a random string that Terraform stores in the Secret `tool-runner-token`. It
is also in the Terraform state, so keep the state private.

## Build and push the images

```bash
TR_REPO=$(terraform -chdir=terraform output -raw tool_runner_repository_url)
LT_REPO=$(terraform -chdir=terraform output -raw load_tools_repository_url)
aws ecr get-login-password | docker login --username AWS --password-stdin "${TR_REPO%%/*}"
docker build -t "$TR_REPO:v1" app
docker build -t "$LT_REPO:v1" load
docker push "$TR_REPO:v1"
docker push "$LT_REPO:v1"
docker inspect --format '{{index .RepoDigests 0}}' "$TR_REPO:v1" "$LT_REPO:v1"
```

In `manifests/base/kustomization.yaml`, under `images:`, set `newName` of each entry to its repository
and `digest` to its digest. Keep `name` as it is, because it must match the image name in the manifests. The pods
pull by digest.

## Source phase one: Kata Containers

```bash
kubectl apply -k manifests/kata-qemu
kubectl --namespace tool-runner rollout status deployment/tool-runner
kubectl --namespace tool-runner get pods -o wide
```

The app pod has `runtimeClassName: kata-qemu` and requests equal to limits (2 vCPU, 4 GiB), so it
has the Guaranteed QoS class. Check that a request works and that the token is needed:

```bash
# No token
kubectl --namespace tool-runner exec deploy/loadgen -- sh -c \
  'hey -n 1 -c 1 -m POST -d "{\"script\":\"file-write\"}" http://tool-runner:8080/run' | grep -A1 'Status code'
# With the token
kubectl --namespace tool-runner exec deploy/loadgen -- sh -c \
  'hey -n 1 -c 1 -m POST -d "{\"script\":\"file-write\"}" -H "Authorization: Bearer $(cat /run/secrets/api/token)" http://tool-runner:8080/run' | grep -A1 'Status code'
```

```text
# No token
Status code distribution:
  [401]	1 responses
# With the token
Status code distribution:
  [200]	1 responses
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names by placeholders.

### Run the load test on Kata

```bash
python3 load/run_load.py --phase kata-qemu
```

For each noisy-neighbour level (none, low, high), each of 10 repetitions and each of the 5
scripts, the driver starts `hey` in the `loadgen` pod. `hey` sends 20 `POST /run` requests, two at a time.
Before each cell the driver sends five requests and discards them. The neighbour is a `stress-ng` pod in
the same runtime on the same node. It runs only while its level is measured.

| Level | Neighbour pod | `stress-ng` arguments |
|---|---|---|
| none | not running | not applicable |
| low | 2 vCPU, 4 GiB | `--cpu 2 --cpu-load 30 --vm 1 --vm-bytes 512M` |
| high | 2 vCPU, 4 GiB | `--cpu 4 --cpu-load 100 --vm 2 --vm-bytes 1G` |

Table note: the figures are CPU in vCPUs and memory in GiB per neighbour pod, for one measurement window per level. The neighbour shares the node with the app.

Each repetition's raw `hey` output goes to `results/raw/kata-qemu/<level>/<script>/rep-NN.csv`.
The options are saved in `results/raw/kata-qemu/config.json`. Git ignores `results/raw/` and `results/out/`. The repository holds no results of a run.

## Source phase two: gVisor

Apply the gVisor overlay over the same Deployments. The rollout moves the app to the gVisor
node group, and the neighbours stay at 0 replicas until the driver scales one up.

```bash
kubectl apply -k manifests/gvisor
kubectl --namespace tool-runner rollout status deployment/tool-runner
kubectl --namespace tool-runner get pods -o wide
```

The pod has `runtimeClassName: gvisor`, `RUNTIME_NAME=gvisor`, the same requests and limits as
on Kata, and the same security settings. Run the same load test with the same options:

```bash
python3 load/run_load.py --phase gvisor
```

The raw output goes to `results/raw/gvisor/`. The driver checks the Deployment's
`runtimeClassName` before it sends anything, so a run cannot be stored under the wrong phase.

## Runtime tests

Run this section and the disk test that follows it before [the migration](#the-migration), because the
migration deletes the Kata and gVisor node groups. The Nitro sandbox commands work at any time, because Terraform
creates the `nitro` node pool.

`load/bench.py` measures each runtime with community tools, in a pod with the same size as the
app pod (2 vCPU and 4 GiB, requests equal to limits). Run it once per runtime while that
runtime's node group is up. Run one at a time, because the pod names are
the same for every runtime. Pass the load tools image by digest:

```bash
LT_IMAGE=<load-tools repository>@sha256:<digest>
python3 load/bench.py run --runtime kata-qemu --image "$LT_IMAGE"
python3 load/bench.py run --runtime gvisor --image "$LT_IMAGE"
python3 load/bench.py run --runtime nitro-sandbox --image "$LT_IMAGE"
python3 load/bench.py summarize
```

| Test | Tool and method | Unit | Better |
|---|---|---|---|
| disk | `fio`, direct I/O on a 40 GiB file, 4k random and 1 MiB sequential, 15 s | IOPS, MiB/s | higher |
| net | `iperf3` between two pods of the runtime on its node, 10 s, both ways | Gbit/s | higher |

Table note: each row is one test in one run of `bench.py`, in the window of that run. A run has 10 repetitions per runtime by default (`--reps`), on one node of the same instance type. The raw output goes to `results/raw/bench/<runtime>/`. `summarize` writes one CSV per test to `results/out/`.

The repository holds no results. Run the tests to get numbers for your cluster.

## Disk test on an EBS volume

`load/disk-test/disk_test.py` gives each runtime one pod and one 20 GiB gp3 PersistentVolumeClaim
(3000 IOPS, 125 MiB/s, ext4, mounted at `/data`). It runs `fio` on the volume. The pod is the same size as
the app pod, which keeps the runtimes comparable. Nitro sandbox pods use the EKS Auto Mode storage driver. Pods on the managed node
groups use the `aws-ebs-csi-driver` add-on, which Terraform installs or which your cluster already has. Run one runtime at a time:

```bash
python3 load/disk-test/disk_test.py run --runtime kata-qemu --image "$LT_IMAGE" --reps 10
python3 load/disk-test/disk_test.py run --runtime gvisor --image "$LT_IMAGE" --reps 10
python3 load/disk-test/disk_test.py run --runtime nitro-sandbox --image "$LT_IMAGE" --reps 10
python3 load/disk-test/disk_test.py csv
```

Remove the test pods and claims before the migration:

```bash
python3 load/disk-test/disk_test.py cleanup
```

`run` leaves its pods in place, and the migration drains the node of each community node group. A drain
stops at a pod that no controller owns, so `scripts/migrate.sh` fails while the disk test pods exist.

The test runs only in a namespace that has the label `ManagedBy=migrate-to-eks-nitro-sandbox`, which
Terraform sets. Pass `--namespace` if you changed the namespace name. It creates the StorageClasses
`migrate-nitro-gp3-auto` and `migrate-nitro-gp3-addon` with the same label, only when they are absent. It stops
if a class of that name exists without the label. `cleanup` deletes the pods and claims by name, and a
StorageClass only when it has the label.

### Test setup

Before the first `fio` command, `disk_test.py run` saves the live objects of the volume to
`results/raw/disk-test/<runtime>/`: the StorageClass, the claim, the PersistentVolume, and the output of
`aws ec2 describe-volumes` and `aws ec2 describe-volumes-modifications`. The sample asks for gp3 with the
default 3000 IOPS and 125 MiB/s. The record below shows what the volume has, which can differ from what the
StorageClass asks for.

```text
== kata-qemu
StorageClass migrate-nitro-gp3-addon (provisioner ebs.csi.aws.com): encrypted: "true", iops: "3000", throughput: "125", type: gp3
PVC request: storage: 20Gi
aws ec2 describe-volumes:
[
    {
        "VolumeId": "vol-<id>",
        "VolumeType": "gp3",
        "Size": 20,
        "Iops": 3000,
        "Throughput": 125
    }
]
aws ec2 describe-volumes-modifications:
aws: [ERROR]: An error occurred (InvalidVolumeModification.NotFound) when calling the DescribeVolumesModifications operation: Modification for volume 'vol-<id>' does not exist.
/data in the pod: none /data virtiofs rw,relatime 0 0
== gvisor
StorageClass migrate-nitro-gp3-addon (provisioner ebs.csi.aws.com): encrypted: "true", iops: "3000", throughput: "125", type: gp3
PVC request: storage: 20Gi
aws ec2 describe-volumes:
[
    {
        "VolumeId": "vol-<id>",
        "VolumeType": "gp3",
        "Size": 20,
        "Iops": 3000,
        "Throughput": 125
    }
]
aws ec2 describe-volumes-modifications:
aws: [ERROR]: An error occurred (InvalidVolumeModification.NotFound) when calling the DescribeVolumesModifications operation: Modification for volume 'vol-<id>' does not exist.
/data in the pod: none /data 9p rw,trans=fd,rfdno=45,wfdno=45,aname=/,dfltuid=4294967294,dfltgid=4294967294,dcache=1000,cache=remote_revalidating,disable_fifo_open,directfs 0 0
== nitro-sandbox
StorageClass migrate-nitro-gp3-auto (provisioner ebs.csi.eks.amazonaws.com): encrypted: "true", iops: "3000", throughput: "125", type: gp3
PVC request: storage: 20Gi
aws ec2 describe-volumes:
[
    {
        "VolumeId": "vol-<id>",
        "VolumeType": "gp3",
        "Size": 20,
        "Iops": 3000,
        "Throughput": 125
    }
]
aws ec2 describe-volumes-modifications:
aws: [ERROR]: An error occurred (InvalidVolumeModification.NotFound) when calling the DescribeVolumesModifications operation: Modification for volume 'vol-<id>' does not exist.
/data in the pod: /dev/vdd /data ext4 rw,context="system_u:object_r:data_t:s0:c21,c805",relatime 0 0
```

Output from the fresh run on December 15, 2026, assembled from the files that `disk_test.py run` saved, with the volume IDs replaced by `vol-<id>`.

The sample provisions nothing extra. Each volume is gp3, 20 GiB, with the gp3 default of 3,000 IOPS and 125 MiB/s. `describe-volumes-modifications` finds no change to any volume. Kata and gVisor mount the volume in the pod through the host (`virtiofs` and `9p`). The Nitro sandbox pod sees it as the block device `/dev/vdd`.

Each run first records whether the pod starts and the volume mounts. It then runs reads and writes
with 4 KiB, 1 MiB and 64 MiB blocks, with and without `fsync`, on cached and on cold data. Each of
these cells runs `--reps` times. The commands above pass 10.

After these cells, the run adds five direct I/O cells (`--direct=1`), which skip the page cache of
the guest and read from or write to the volume:

| Cell | Operation | Block size | Queue depth |
|---|---|---|---|
| `direct-write-1m` | sequential write, 2 GiB | 1 MiB | 1 |
| `direct-read-4k-qd1` | sequential read | 4 KiB | 1 |
| `direct-read-1m-qd1` | sequential read | 1 MiB | 1 |
| `direct-read-4k-qd32` | random read | 4 KiB | 32 |
| `direct-read-1m-qd8` | sequential read | 1 MiB | 8 |

Table note: each row is one direct I/O cell, in the window of one run of `disk_test.py` on one volume, with `--direct-reps` repetitions of each read cell. The write cell writes 2 GiB. The queue depth is the number of requests `fio` keeps in flight. No level applies.

The write cell runs once. Each read cell runs `--direct-reps` times, 3 by default.
`cleanup` deletes the pods, the claims and the StorageClasses. The tables go to `results/out/` on your
computer: `disk-test-pvc-check.csv`, `disk-test.csv`, `disk-test-summary.csv` and `disk-test-direct.csv`.

Table note: the data rate is in MiB/s and IOPS in operations per second. Higher is better for both, so 200 MiB/s beats 100 MiB/s. Latency is in ms. Lower is better for latency, and 5 ms beats 50 ms. Each runtime has one volume. The buffered cells run `--reps` times (10 in the commands above), the direct write cell once, and each direct read cell `--direct-reps` times (3 by default).

## The migration

`scripts/migrate.sh` makes these changes, from whichever source runtime the Deployment uses
when you run it. The patch files are in `manifests/nitro-sandbox/`,
and a fresh `kubectl apply -k manifests/nitro-sandbox` gives the same pods.

| Field | Kata | gVisor | Nitro sandbox |
|---|---|---|---|
| `spec.template.spec.runtimeClassName` | `kata-qemu` | `gvisor` | `isolated-sandbox` |
| `spec.template.spec.nodeSelector` | `pool: kata` | `pool: gvisor` | `pool: nitro` |
| `spec.template.metadata.annotations` | none | none | the limits below |
| `RUNTIME_NAME` environment variable | `kata-qemu` | `gvisor` | `nitro-sandbox` |

Table note: all four fields are values on the pod template of `tool-runner`, in this sample's three phases, with no unit. The two neighbour Deployments change the first three.

The Nitro pods turn off every per-sandbox limit, so the Nitro phase is not slowed by limits
that Kata and gVisor do not have. The value `disabled` turns a limit off. The value `0` does not. The
connection tracking limit cannot be turned off, so it is set to its maximum. The limits
can change in a later release, so check the Amazon EKS User Guide, [*Considerations*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-limitations.html).

| Annotation (prefix `sandbox.amazonaws.com/`) | Value |
|---|---|
| `ingress-bandwidth`, `egress-bandwidth` | `disabled` |
| `ingress-packets-per-second`, `egress-packets-per-second` | `disabled` |
| `dns-packets-per-second` | `disabled` |
| `overlay-disk-bandwidth`, `overlay-disk-iops` | `disabled` |
| `log-bandwidth` | `disabled` |
| `conntrack-limit` | `65536` |

Table note: values are settings, or a count of connections for `conntrack-limit`. They apply to each Nitro pod of the sample from its creation until its deletion. A pod reads its annotations when it is created, so the patch creates a new pod.

Run the script in dry-run mode first. It prints what it would do, runs the patches and the
drain with `--dry-run=server`, and changes nothing:

```bash
scripts/migrate.sh --cluster <cluster> --dry-run
```

```text
== dry run: nothing will change

== 1/3 patch the Deployments to run in Nitro sandboxes
the app runs with runtimeClassName 'gvisor' now
deployment.apps/tool-runner patched
deployment.apps/neighbour-low patched
deployment.apps/neighbour-high patched

== 2/3 wait for the app rollout
DRY RUN, not run: kubectl rollout status deployment/tool-runner

== 3/3 cordon, drain and delete the community node groups: kata-qemu gvisor-runsc
-- node group 'kata-qemu'
DRY RUN, not run: kubectl cordon node/<kata-node>
node/<kata-node> cordoned (server dry run)
Warning: ignoring DaemonSet-managed Pods: kube-system/aws-node-xs62x, kube-system/ebs-csi-node-7hv26, kube-system/eks-pod-identity-agent-qhpdb, kube-system/kata-deploy-75cnk, kube-system/kube-proxy-j88sq
evicting pod kube-system/metrics-server-5bdfbbc7b5-qgxcp (server dry run)
evicting pod kube-system/coredns-669b99587c-9zdz5 (server dry run)
evicting pod kube-system/ebs-csi-controller-74b55f78d7-jbjbz (server dry run)
node/<kata-node> drained (server dry run)
DRY RUN, not run: aws eks delete-nodegroup --region us-west-2 --cluster-name my-auto-mode-cluster --nodegroup-name kata-qemu
-- node group 'gvisor-runsc'
DRY RUN, not run: kubectl cordon node/<gvisor-node>
node/<gvisor-node> cordoned (server dry run)
Warning: ignoring DaemonSet-managed Pods: kube-system/aws-node-frwqr, kube-system/ebs-csi-node-72w99, kube-system/eks-pod-identity-agent-g8rnd, kube-system/kube-proxy-tl92p
evicting pod tool-runner/tool-runner-c67c5489f-gtjtd (server dry run)
evicting pod kube-system/metrics-server-5bdfbbc7b5-k66t9 (server dry run)
evicting pod kube-system/coredns-669b99587c-l6vrp (server dry run)
evicting pod kube-system/ebs-csi-controller-74b55f78d7-8szkz (server dry run)
node/<gvisor-node> drained (server dry run)
DRY RUN, not run: aws eks delete-nodegroup --region us-west-2 --cluster-name my-auto-mode-cluster --nodegroup-name gvisor-runsc

== done
Run 'terraform apply -var enable_kata=false -var enable_gvisor=false' in terraform/ to remove the rest of the community runtime resources.
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names and pod IP addresses by placeholders.

Then run it for real:

```bash
scripts/migrate.sh --cluster <cluster>
```

```text
== 1/3 patch the Deployments to run in Nitro sandboxes
the app runs with runtimeClassName 'gvisor' now
deployment.apps/tool-runner patched
deployment.apps/neighbour-low patched
deployment.apps/neighbour-high patched

== 2/3 wait for the app rollout
Waiting for deployment "tool-runner" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "tool-runner" rollout to finish: 1 old replicas are pending termination...
deployment "tool-runner" successfully rolled out
NAME                           READY   STATUS    RESTARTS   AGE   IP                NODE                  NOMINATED NODE   READINESS GATES
tool-runner-6f4cd75577-s76mp   1/1     Running   0          50s   <pod-ip>   <nitro-node>   <none>           <none>

== 3/3 cordon, drain and delete the community node groups: kata-qemu gvisor-runsc
-- node group 'kata-qemu'
node/<kata-node> cordoned
node/<kata-node> already cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/aws-node-xs62x, kube-system/ebs-csi-node-7hv26, kube-system/eks-pod-identity-agent-qhpdb, kube-system/kata-deploy-75cnk, kube-system/kube-proxy-j88sq
evicting pod kube-system/metrics-server-5bdfbbc7b5-qgxcp
evicting pod kube-system/ebs-csi-controller-74b55f78d7-jbjbz
evicting pod kube-system/coredns-669b99587c-9zdz5
pod/ebs-csi-controller-74b55f78d7-jbjbz evicted
pod/metrics-server-5bdfbbc7b5-qgxcp evicted
pod/coredns-669b99587c-9zdz5 evicted
node/<kata-node> drained
<JSON of aws eks delete-nodegroup, cut>
-- node group 'gvisor-runsc'
node/<gvisor-node> cordoned
node/<gvisor-node> already cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/aws-node-frwqr, kube-system/ebs-csi-node-72w99, kube-system/eks-pod-identity-agent-g8rnd, kube-system/kube-proxy-tl92p
evicting pod kube-system/metrics-server-5bdfbbc7b5-k66t9
evicting pod kube-system/coredns-669b99587c-l6vrp
evicting pod kube-system/ebs-csi-controller-74b55f78d7-8szkz
error when evicting pods/"ebs-csi-controller-74b55f78d7-8szkz" -n "kube-system" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
error when evicting pods/"metrics-server-5bdfbbc7b5-k66t9" -n "kube-system" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
evicting pod kube-system/ebs-csi-controller-74b55f78d7-8szkz
evicting pod kube-system/metrics-server-5bdfbbc7b5-k66t9
error when evicting pods/"ebs-csi-controller-74b55f78d7-8szkz" -n "kube-system" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
error when evicting pods/"metrics-server-5bdfbbc7b5-k66t9" -n "kube-system" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
pod/coredns-669b99587c-l6vrp evicted
evicting pod kube-system/ebs-csi-controller-74b55f78d7-8szkz
evicting pod kube-system/metrics-server-5bdfbbc7b5-k66t9
error when evicting pods/"metrics-server-5bdfbbc7b5-k66t9" -n "kube-system" (will retry after 5s): Cannot evict pod as it would violate the pod's disruption budget.
pod/ebs-csi-controller-74b55f78d7-8szkz evicted
evicting pod kube-system/metrics-server-5bdfbbc7b5-k66t9
pod/metrics-server-5bdfbbc7b5-k66t9 evicted
node/<gvisor-node> drained
<JSON of aws eks delete-nodegroup, cut>

== done
Run 'terraform apply -var enable_kata=false -var enable_gvisor=false' in terraform/ to remove the rest of the community runtime resources.
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names and pod IP addresses by placeholders. The block is abridged. It cuts the JSON that `aws eks delete-nodegroup` prints for each group.

The Deployment uses `maxSurge: 1` and `maxUnavailable: 0`. Auto Mode starts a node in the
`nitro` pool for the new pod. The old pod stays until the new pod passes its probe.
The script then cordons the nodes of each community node group, drains them, and runs
`aws eks delete-nodegroup` for each. By default it handles both `kata-qemu` and `gvisor-runsc`.
Pass `--node-group` once per group to choose. **This deletes the node groups.** Terraform still
has them in its state, so reconcile it:

```bash
terraform -chdir=terraform apply -var enable_kata=false -var enable_gvisor=false
```

Terraform sees that the groups are gone and removes the IAM roles, the launch templates, the
`kata-deploy` release and the `gvisor` RuntimeClass. If Terraform installed the `eks-pod-identity-agent` and
`aws-ebs-csi-driver` add-ons, it removes them and the role of the driver too. In the fresh run the plan
was `0 to add, 0 to change, 16 to destroy`. Pass the same `-var` or `terraform.tfvars` values you used before.

## The Nitro phase

```bash
kubectl --namespace tool-runner get pods -o wide
python3 load/run_load.py --phase nitro-sandbox
python3 load/summarize.py
```

After the migration the app pod runs on the `nitro` node, with the runtime class and the annotations
of the patch:

```text
$ kubectl --namespace tool-runner get pods -o wide
NAME                           READY   STATUS    RESTARTS   AGE     IP                NODE                  NOMINATED NODE   READINESS GATES
loadgen-99cc9c859-jgvmr        1/1     Running   0          87m     <pod-ip>    <loadgen-node>   <none>           <none>
tool-runner-6f4cd75577-s76mp   1/1     Running   0          3m47s   <pod-ip>   <nitro-node>   <none>           <none>
tr-echo-5754787df9-hdhtg       1/1     Running   0          87m     <pod-ip>    <loadgen-node>   <none>           <none>
$ kubectl --namespace tool-runner get pod -l app.kubernetes.io/name=tool-runner -o jsonpath=...
isolated-sandbox
runtimeClassName: isolated-sandbox
sandbox.amazonaws.com/conntrack-limit: 65536
sandbox.amazonaws.com/dns-packets-per-second: disabled
sandbox.amazonaws.com/egress-bandwidth: disabled
sandbox.amazonaws.com/egress-packets-per-second: disabled
sandbox.amazonaws.com/ingress-bandwidth: disabled
sandbox.amazonaws.com/ingress-packets-per-second: disabled
sandbox.amazonaws.com/log-bandwidth: disabled
sandbox.amazonaws.com/overlay-disk-bandwidth: disabled
sandbox.amazonaws.com/overlay-disk-iops: disabled
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names and pod IP addresses by placeholders.

Use the same options as in the source phases. The driver saves them, and `summarize.py`
refuses to compare phases that ran with different ones. `summarize.py` writes two tables to
`results/out/` on your computer:

| File | Rows |
|---|---|
| `latency.csv` | one per phase, neighbour level and script: reps, n, failed, p50, p99 |
| `comparison.csv` | one per neighbour level and script: n, p50 and p99 of the three phases side by side |

Table note: the files cover one run of each phase, n = 10 repetitions of 20 requests per cell, in the window of that run. Latency is in milliseconds, and lower is better in both tables.

To read them, start with `n`. It is the number of successful requests behind a row (10 reps of 20
requests, so at most 200). `p99` is n/a where `n` is below 100. Each cell has 10 repetitions on one node.
The node is in one Availability Zone. Treat a difference of 2 or 3% as noise, and look at the
spread across repetitions in the raw files.

## See the sandbox

`load/bench.py inspect` starts two pods from the load tools image. `inspect-nitro` runs in a Nitro sandbox
on the `nitro` pool. `inspect-ordinary` has no runtime class and runs on the `loadgen` pool. In each pod
the command prints the kernel release and build, the boot command line, the time since boot and the block
devices. It also prints the kernel of the node the pod runs on. It then deletes both pods.

```bash
python3 load/bench.py inspect --image "$LT_IMAGE"
```

```text
== inspect-ordinary (node kernel 6.18.65)
-- kernel release: uname -r
6.18.65
-- kernel build: uname -v
#2 SMP PREEMPT_DYNAMIC Thu Dec 10 02:24:14 UTC 2026
-- boot command line: cat /proc/cmdline
SYSTEMD_CGROUP_ENABLE_LEGACY_FORCE=1 SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=25 module_blacklist=i8042 BOOT_IMAGE=/vmlinuz console=tty0 console=ttyS0,115200n8 net.ifnames=0 netdog.default-interface=eth0:dhcp4,dhcp6? quiet nitro_enclaves.mempool=95%-1G bootconfig root=/dev/dm-0 rootwait ro raid=noautodetect random.trust_cpu=on selinux=1 enforcing=1 "dm-mod.create=root,,,ro,0 1765944 verity 1 PARTUUID=0617ae62-48c2-48af-825e-1928fd9188f7/PARTNROFF=1 PARTUUID=0617ae62-48c2-48af-825e-1928fd9188f7/PARTNROFF=2 4096 4096 220743 1 sha256 0a30c1c4467ddd156293e01b5e45a996f8273aa8bfca1d241cc2afeeb519dc88 cad39521cf87f3be326d1f4321894281f20cfe50ac2779ba2a98b6e64c90f494 2 restart_on_corruption ignore_zero_blocks" -- systemd.log_target=journal-or-kmsg systemd.log_color=0 systemd.show_status=true
-- time since boot (s, idle s): cat /proc/uptime
5109.81 40584.94
-- block devices: cat /proc/partitions
major minor  #blocks  name

 259        1    4194304 nvme0n1
 259        2       4096 nvme0n1p1
 259        3      10240 nvme0n1p2
 259        4     163840 nvme0n1p3
 259        5    3768320 nvme0n1p4
 259        6      40960 nvme0n1p5
 259        7     112640 nvme0n1p6
 259        8      91136 nvme0n1p7
 259        9       1024 nvme0n1p8
 259        0  104857600 nvme1n1
 259       11  104855552 nvme1n1p1
 252        0     882972 dm-0
 251        0    1048576 zram0
-- block device bus: ls -l /sys/block
total 0
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 dm-0 -> ../devices/virtual/block/dm-0
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 nvme0n1 -> ../devices/pci0000:00/0000:00:04.0/nvme/nvme0/nvme0n1
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 nvme1n1 -> ../devices/pci0000:01/0000:01:00.0/0000:02:00.0/0000:03:03.7/0000:23:00.0/nvme/nvme1/nvme1n1
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 zram0 -> ../devices/virtual/block/zram0
== inspect-nitro (node kernel 6.18.65)
-- kernel release: uname -r
6.18.65
-- kernel build: uname -v
#1 SMP PREEMPT_DYNAMIC Thu Dec 10 02:18:38 UTC 2026
-- boot command line: cat /proc/cmdline
root=/dev/dm-0 ro rootwait console=ttyS0 initcall_blacklist=i8042_init dm-mod.create="root,,,ro,0 236096 verity 1 /dev/vda1 /dev/vda2 4096 4096 29512 1 sha256 af703c0d5ea6984828d3354b1a784653b598f7b9354b2169cb61d6d4b0eae0e3 1bd7d4000fb983b58e6c28b4499060545f871151ebfac0de0a131b41a9460716 2 restart_on_corruption ignore_zero_blocks" console=ttyS0,115200n8 quiet net.ifnames=0 systemd.unified_cgroup_hierarchy=1 raid=noautodetect random.trust_cpu=on selinux=1 enforcing=1 pci=realloc modprobe.blacklist=ghash_clmulni_intel,ghash_ce,aes_arm64,aes_ce_cipher,aes_ce_blk,aes_ce_ccm,aes_neon_blk,aes_neon_bs SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=25 systemd.mask=modprobe@efi_pstore.service systemd.mask=modprobe@drm.service systemd.mask=systemd-logind.service systemd.mask=getty.target swiotlb=512
-- time since boot (s, idle s): cat /proc/uptime
15.35 28.47
-- block devices: cat /proc/partitions
major minor  #blocks  name

 253        0    2097152 vda
 253        1    2089984 vda1
 253        2       5120 vda2
 253       16    1048576 vdb
 253       17      51200 vdb1
 253       18     996335 vdb2
 252        0     118048 dm-0
 253       32      26512 vdc
-- block device bus: ls -l /sys/block
total 0
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 dm-0 -> ../devices/virtual/block/dm-0
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop0 -> ../devices/virtual/block/loop0
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop1 -> ../devices/virtual/block/loop1
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop2 -> ../devices/virtual/block/loop2
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop3 -> ../devices/virtual/block/loop3
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop4 -> ../devices/virtual/block/loop4
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop5 -> ../devices/virtual/block/loop5
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop6 -> ../devices/virtual/block/loop6
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 loop7 -> ../devices/virtual/block/loop7
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 vda -> ../devices/pci0000:01/0000:01:00.0/0000:02:00.0/0000:03:00.0/0000:04:00.0/virtio1/block/vda
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 vdb -> ../devices/pci0000:01/0000:01:00.0/0000:02:00.0/0000:03:00.1/0000:05:00.0/virtio2/block/vdb
lrwxrwxrwx    1 root     root             0 Dec 16 00:33 vdc -> ../devices/pci0000:01/0000:01:00.0/0000:02:00.0/0000:03:00.4/0000:08:00.0/virtio5/block/vdc
```

Output from the fresh run on December 15, 2026. The account number is replaced by `123456789012`, the cluster name by `my-auto-mode-cluster`, and node names and pod IP addresses by placeholders.

What the output shows, line by line:

| Item | `inspect-ordinary` | `inspect-nitro` |
|---|---|---|
| Kernel release | `6.18.65`, the node's | `6.18.65` |
| Kernel build | `#2 ... 02:24:14`, the node's kernel | `#1 ... 02:18:38`, a separate kernel build |
| Time since boot | 5109 s, the node's uptime | 15 s, a guest that booted for this pod |
| Boot command line | the node's (`BOOT_IMAGE=/vmlinuz`, root found by `PARTUUID`) | root on `/dev/vda1` with dm-verity |
| Block devices | `nvme0n1`, `nvme1n1` | `vda`, `vdb`, `vdc` on `virtio` |

Table note: each row is one item from the block above, from one run of `bench.py inspect` on December 15, 2026, with one pod of each kind. Uptime is in
seconds. The other cells hold names, so no unit applies. No level applies.

## Check the Python code

The load driver, the summary script and the app are Python 3.12 with the standard library
only. The Python code runs `sh -c` with fixed strings, and it passes each value as an argument.
The only shell script outside the app image is `scripts/migrate.sh`.
`ruff.toml` and `mypy.ini` hold the settings. `mypy` runs in strict mode. The commands name the tool versions that the sample was tested with, `ruff` 0.17.7 and `mypy` 2.5.0. These three commands
pass:

```bash
uvx ruff@0.17.7 format --check app load
uvx mypy@2.5.0
python3.12 -m unittest discover -s load
```

`uvx ruff@0.17.7 check app load` prints three `S603` findings, one for each `subprocess` call in
`app/server.py` (line 78) and `load/bench.py` (lines 74 and 89). Ruff reports `S603` for any call
whose argument list holds a value that is not a literal, such as a variable. Each of these calls passes a list, starts no
shell and names an absolute path (`/usr/bin/env` or `/bin/sh`). The values in the list come from fixed
sets. The sample adds no exception for the findings. Name the folders `app` and `load`. Ruff checks every
`.py` file under the folder you give it, so `ruff check .` also reads scripts that you keep in `results/`.

## Test the checks in `migrate.sh`

`scripts/test-migrate.sh` runs the real `migrate.sh` with a stub `aws` and a stub `kubectl` first on
`PATH`. It needs no cluster and no AWS account. For each check it runs one input that the check must
accept and one that it must reject. The checks are the `kubectl` context, the namespace label, the node group
tag, the node list, the drain, the wait for the rollout and the wait for the deleted node group. A drain that stops at a pod with no controller must name the `disk_test.py cleanup` command. The test also records
every `kubectl` call. It checks that a dry run sends no `cordon` and that every `patch` and `drain` in it carries
`--dry-run=server`, that `drain` never uses `--force`, and that a real run waits for the rollout. The rejected inputs are another endpoint, a wrong label, a
failed read, a wrong tag, a missing group, another error, a failed drain, a failed node list and a failed wait. Each stub fails only the call that its check makes, so the
script reaches that check. The test exits non-zero if one case fails:

```bash
bash scripts/test-migrate.sh
```

## Security of the sample

- The API needs a bearer token on every path except `/healthz`. The token is a file in a Secret volume, and no environment variable holds it.
- The sample ships no network policy and does not limit what a pod can reach on the network. For the mechanism, see [network-policy](../network-policy/README.md).
- Every pod runs as a non-root user with a read-only root file system, no capabilities, no
  privilege escalation and the runtime default seccomp profile. No pod has a service account token,
  and requests equal limits. The images are pinned by digest. No Service is of type
  `LoadBalancer` or `NodePort`.
- The scripts run only with fixed arguments. A request chooses a script by name from a fixed
  list, and nothing in it reaches a command line or a path.
- The `kata-deploy` chart runs a privileged pod on the Kata nodes, because it installs the QEMU shim on the host. The workload pods are not privileged.
- The app keeps the last 5,000 results in memory and writes each one to the container log. Both are gone when the pod is deleted.

## AWS permissions

The `tool-runner` pods and the neighbour pods have no AWS permissions. They have no service
account token, and the sample creates no Pod Identity association for them.

The sample creates one IAM role, `<cluster>-ebs-csi`, for the `aws-ebs-csi-driver` add-on. EKS
Pod Identity gives it to the add-on's controller, the service account `ebs-csi-controller-sa`. The
controller needs it to create, attach and delete the EBS volumes of the disk test on the managed
node groups. Terraform creates the role only when `enable_kata` or `enable_gvisor` is true.

The trust policy lets the Pod Identity service assume the role:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "sts:AssumeRole",
        "sts:TagSession"
      ],
      "Principal": {
        "Service": "pods.eks.amazonaws.com"
      }
    }
  ]
}
```

The role has one policy, the AWS managed policy `AmazonEBSCSIDriverPolicy`. This is its document,
read with `aws iam get-policy-version` on December 15, 2026. AWS can change a managed policy, so read the current version
before you rely on this copy.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DescribeAvailabilityZones",
        "ec2:DescribeInstances",
        "ec2:DescribeInstanceTypes",
        "ec2:DescribeSnapshots",
        "ec2:DescribeTags",
        "ec2:DescribeVolumes",
        "ec2:DescribeVolumesModifications",
        "ec2:DescribeVolumeStatus"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateSnapshot",
        "ec2:ModifyVolume"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CopyVolumes"
      ],
      "Resource": [
        "arn:aws:ec2:*:*:volume/vol-*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:AttachVolume",
        "ec2:DetachVolume"
      ],
      "Resource": [
        "arn:aws:ec2:*:*:volume/*",
        "arn:aws:ec2:*:*:instance/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateVolume",
        "ec2:EnableFastSnapshotRestores"
      ],
      "Resource": "arn:aws:ec2:*:*:snapshot/*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateTags"
      ],
      "Resource": [
        "arn:aws:ec2:*:*:volume/*",
        "arn:aws:ec2:*:*:snapshot/*"
      ],
      "Condition": {
        "StringEquals": {
          "ec2:CreateAction": [
            "CreateVolume",
            "CreateSnapshot",
            "CopyVolumes"
          ]
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteTags"
      ],
      "Resource": [
        "arn:aws:ec2:*:*:volume/*",
        "arn:aws:ec2:*:*:snapshot/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateVolume",
        "ec2:CopyVolumes"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*",
      "Condition": {
        "StringLike": {
          "aws:RequestTag/ebs.csi.aws.com/cluster": "true"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateVolume",
        "ec2:CopyVolumes"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*",
      "Condition": {
        "StringLike": {
          "aws:RequestTag/CSIVolumeName": "*"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteVolume"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*",
      "Condition": {
        "StringLike": {
          "ec2:ResourceTag/ebs.csi.aws.com/cluster": "true"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteVolume"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*",
      "Condition": {
        "StringLike": {
          "ec2:ResourceTag/CSIVolumeName": "*"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteVolume"
      ],
      "Resource": "arn:aws:ec2:*:*:volume/*",
      "Condition": {
        "StringLike": {
          "ec2:ResourceTag/kubernetes.io/created-for/pvc/name": "*"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateSnapshot"
      ],
      "Resource": "arn:aws:ec2:*:*:snapshot/*",
      "Condition": {
        "StringLike": {
          "aws:RequestTag/CSIVolumeSnapshotName": "*"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:CreateSnapshot"
      ],
      "Resource": "arn:aws:ec2:*:*:snapshot/*",
      "Condition": {
        "StringLike": {
          "aws:RequestTag/ebs.csi.aws.com/cluster": "true"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteSnapshot",
        "ec2:LockSnapshot"
      ],
      "Resource": "arn:aws:ec2:*:*:snapshot/*",
      "Condition": {
        "StringLike": {
          "ec2:ResourceTag/CSIVolumeSnapshotName": "*"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DeleteSnapshot",
        "ec2:LockSnapshot"
      ],
      "Resource": "arn:aws:ec2:*:*:snapshot/*",
      "Condition": {
        "StringLike": {
          "ec2:ResourceTag/ebs.csi.aws.com/cluster": "true"
        }
      }
    }
  ]
}
```

| Permission | Why the add-on needs it |
|---|---|
| `ec2:Describe*` (instances, volumes, snapshots, tags, zones) | Find the node and the volume, and read their state |
| `ec2:CreateVolume`, `ec2:CopyVolumes`, `ec2:DeleteVolume` | Create a volume for a claim, and delete it with the claim. The conditions limit them to volumes that carry the driver's tags |
| `ec2:AttachVolume`, `ec2:DetachVolume` | Attach the volume to the node of the pod, and detach it |
| `ec2:CreateTags`, `ec2:DeleteTags` | Tag the volumes and snapshots that the driver creates |
| `ec2:ModifyVolume` | Resize a volume. The disk test does not use it |
| `ec2:CreateSnapshot`, `ec2:DeleteSnapshot`, `ec2:LockSnapshot`, `ec2:EnableFastSnapshotRestores` | Volume snapshots. The disk test does not use them |

Table note: the rows group the actions of the policy above. The cells hold action names and reasons, so no unit and no level apply. The permissions belong to the add-on. No pod of the sample holds them.

## Versions

| Component | Version |
|---|---|
| Amazon EKS | 1.36 or later (Auto Mode) |
| Terraform | 1.9 or later |
| Terraform providers | `aws` 6.75.0, `kubernetes` 3.6.0, `helm` 3.3.0, `random` 3.9.1 |
| `kata-deploy` chart | 4.4.0 |
| gVisor (`runsc`) | `release-20261207.4` (`gvisor_release` in `terraform/variables-gvisor.tf`, SHA-512 in `terraform/gvisor.tar.bz2.sha512`) |
| `hey` | 0.1.4 |
| `stress-ng` | 0.18.08 |
| `iperf3`, `fio` | 3.19.1, 3.39 |
| `ruff`, `mypy` (run with `uvx`) | 0.17.7, 2.5.0 |
| `eks-pod-identity-agent` add-on | `v1.4.1-eksbuild.3` (`pod_identity_agent_version` in `terraform/variables.tf`) |
| `aws-ebs-csi-driver` add-on | `v1.69.0-eksbuild.1` (`ebs_csi_driver_version` in `terraform/variables.tf`) |

Table note: each row is a version number, current in December 2026, so no unit applies, and the level is exact. The providers are pinned in `terraform/versions.tf`, the chart in `terraform/variables.tf`, gVisor in `terraform/variables-gvisor.tf` and the tools in `load/Dockerfile`. For Terraform and Amazon EKS the table gives the lowest version that works.

## Good to know

- `kata-deploy` installs into `kube-system` with the release name `kata-deploy`. If the
  cluster has a release or a RuntimeClass of that name, set `kata_release_name`, and expect a
  clash on the cluster-scoped objects the chart creates.
- The Auto Mode node class and pools are named `migration`, `nitro` and `loadgen`, and the
  RuntimeClass is named `gvisor`. Terraform fails on `apply` if objects with those names exist.
- The single node and the single Availability Zone make this a sample for
  comparing runtimes on one workload. They are not a sizing guide.
- Terraform tags every AWS resource it creates with `ManagedBy=migrate-to-eks-nitro-sandbox` (provider
  `default_tags`, and explicit tags on the managed node instances and volumes), and with the tags in the
  variable `extra_tags`, which is `{ "auto-delete" = "no" }` by default. Some accounts delete untagged
  resources on a schedule, and that tag is the opt-out. Set `extra_tags` in `terraform.tfvars` to your own
  map, or to `{}` for none. The `project` and `ManagedBy` tags stay fixed. Two kinds of resource have
  no such AWS tag. The Auto Mode nodes carry none. The
  AWS managed policy `AmazonEKSComputePolicy` lets the cluster role create their launch templates only with
  tag keys that start with `eks:` or `kubernetes.io/cluster/`. A NodeClass with a `project` tag stayed
  not Ready in the fresh run. The Helm release `kata-deploy` and the random API token have no tags. The
  namespace, the token Secret, the NodeClass and the NodePools carry the Kubernetes label of the same name.
- The sample reads the cluster's subnets. Nodes in private subnets need a NAT gateway, or VPC endpoints, to pull images.

## Clean up

Run these steps in order:

1. Remove the disk test pods, claims and StorageClasses. The StorageClasses belong to the whole
   cluster, so `terraform destroy` does not remove them:

   ```bash
   python3 load/disk-test/disk_test.py cleanup
   ```

2. Remove the helper pods of `bench.py`. A finished run deletes them. This command removes any
   that a stopped run left. Pods that do not exist are skipped:

   ```bash
   kubectl --namespace tool-runner delete pod bench-client bench-server --ignore-not-found
   kubectl --namespace tool-runner get pods
   ```

3. Remove the workload and the infrastructure. If you set `install_ebs_csi_addons=false`, add the
   same `-var` to the `destroy` command:

   ```bash
   kubectl delete -k manifests/nitro-sandbox
   terraform -chdir=terraform destroy
   ```

4. Check that the EBS volumes of the disk test are gone. The disk test saves the ID of each volume
   in `results/raw/disk-test/<runtime>/live-volume.json`. Ask EBS for each ID. This command only reads:

   ```bash
   aws ec2 describe-volumes --region $AWS_REGION --volume-ids vol-<id>
   ```

   `InvalidVolume.NotFound` means the volume is gone. A volume in the state `available` or `in-use` is
   left. Delete it in the console or with `aws ec2 delete-volume` after you check that it is yours. In the
   fresh run on December 15, 2026, the command returned `InvalidVolume.NotFound` for each of the three IDs.

   If you no longer have the files, list the volumes by tag. The EBS CSI driver sets the tag
   `kubernetes.io/created-for/pvc/name`, but the fresh run did not confirm that the Auto Mode driver sets
   it, so this filter can miss a volume:

   ```bash
   aws ec2 describe-volumes --region $AWS_REGION \
     --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=disk-kata-qemu,disk-gvisor,disk-nitro-sandbox" \
     --query 'Volumes[].[VolumeId,State]' --output text
   ```

   No output from this command does not prove that no volume is left.

If you have not run the migration, run `terraform destroy` without changes. It deletes both node
groups too. Auto Mode removes the empty `nitro` and `loadgen` nodes after about a minute.
`terraform destroy` deletes the two ECR repositories with their images.

Clean up does not remove your cluster, the add-ons you created in the prerequisites, any add-on the cluster had
before this sample, or the results on your computer in `results/`.
