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
are the sample's, so `terraform destroy` removes them.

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
    "vpc-cni"
]
[
    true,
    "arn:aws:iam::123456789012:role/<auto-mode-node-role>"
]
```

The cluster may list more add-ons. The account number and the role name are yours, and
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
| `load/` | The load tools image (`hey`, `stress-ng`, `iperf3`, `fio` and `sysbench`), the driver `run_load.py`, `summarize.py`, `bench.py` for the runtime tests and the density test, and `disk-test/disk_test.py` for the EBS volume test. |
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

Copy each repository and digest into `manifests/base/kustomization.yaml`, in place of the two
`123456789012.dkr.ecr.us-west-2.amazonaws.com` entries under `images:`. The pods pull by digest, so a tag that moves cannot
change what runs.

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
  'hey -n 1 -m POST -d "{\"script\":\"file-write\"}" http://tool-runner:8080/run' | grep -A1 'Status code'
# With the token
kubectl --namespace tool-runner exec deploy/loadgen -- sh -c \
  'hey -n 1 -m POST -d "{\"script\":\"file-write\"}" -H "Authorization: Bearer $(cat /run/secrets/api/token)" http://tool-runner:8080/run' | grep -A1 'Status code'
```

The app returns status 401 to the first request and status 200 to the second.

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

## Runtime tests and pod density

Run this section and the disk test that follows it before [the migration](#the-migration), because the
migration deletes the Kata and gVisor node groups. The Nitro sandbox commands work at any time, because Terraform
creates the `nitro` node pool.

`load/bench.py` measures each runtime with community tools, in a pod with the same size as the
app pod (2 vCPU and 4 GiB, requests equal to limits). Run it once per runtime while that
runtime's node group is up. Run one at a time, because the pod names are
the same for every runtime. Pass the load tools image by digest:

```bash
LT_IMAGE=<load-tools repository>@sha256:<digest>
python3 load/bench.py run --runtime kata-qemu --image "$LT_IMAGE" --grace 60
python3 load/bench.py run --runtime gvisor --image "$LT_IMAGE" --grace 60
python3 load/bench.py run --runtime nitro-sandbox --image "$LT_IMAGE" --grace 90
python3 load/bench.py summarize
```

| Test | Tool and method | Unit | Better |
|---|---|---|---|
| guest | `nproc`, `/proc/meminfo` and the pod cgroup limits | vCPU, MiB | not applicable |
| cpu | `sysbench cpu`, 1, 2 and 4 threads, 10 s | events/s | higher |
| disk | `fio`, direct I/O on a 40 GiB file, 4k random and 1 MiB sequential, 15 s | IOPS, MiB/s | higher |
| net | `iperf3` between two pods of the runtime on its node, 10 s, both ways | Gbit/s | higher |
| start | a new pod, from the create call until the watch sees Ready | ms | lower |
| density | idle pods added one at a time on one node until one is not Ready, at most 40 | pods per node | higher |

Table note: each row is one test in one run of `bench.py`, in the window of that run. A run has 10 repetitions per runtime by default (`--reps`), on one node of the same instance type. The raw output goes to `results/raw/bench/<runtime>/`. `summarize` writes one CSV per test to `results/out/`.

A density pod that is not Ready after `--grace` seconds ends the repetition, and the script
saves the reason, for example `Unschedulable` with the scheduler's message. The `nitro` pool
holds at most one node, so a pod that does not fit cannot start a second node.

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
python3 load/disk-test/disk_test.py cw
python3 load/disk-test/disk_test.py csv
python3 load/disk-test/disk_test.py cleanup
```

The test runs only in a namespace that has the label `ManagedBy=migrate-to-eks-nitro-sandbox`, which
Terraform sets. Pass `--namespace` if you changed the namespace name. It creates the StorageClasses
`migrate-nitro-gp3-auto` and `migrate-nitro-gp3-addon` with the same label, only when they are absent. It stops
if a class of that name exists without the label. `cleanup` deletes the pods and claims by name, and a
StorageClass only when it has the label.

Each run first records whether the pod starts and the volume mounts, and what the guest sees.
It then runs reads and writes with 4 KiB, 1 MiB and 64 MiB blocks, with and without `fsync`,
on cached and on cold data. `cw` reads the `AWS/EBS` metrics of each volume from CloudWatch, so
you can compare the bytes `fio` wrote with the bytes EBS received. `cleanup` deletes the pods,
the claims and the StorageClasses. The tables go to `results/out/` on your computer: `disk-test-pvc-check.csv`,
`disk-test.csv`, `disk-test-summary.csv`, `disk-test-direct.csv` and `disk-test-cloudwatch.csv`.

Table note: the data rate is in MiB/s and IOPS in operations per second. Higher is better for both, so 200 MiB/s beats 100 MiB/s. Latency is in ms. Lower is better for latency, and 5 ms beats 50 ms. Each runtime has one volume and 10 repetitions.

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

Then run it for real:

```bash
scripts/migrate.sh --cluster <cluster>
```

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
`kata-deploy` release and the `gvisor` RuntimeClass. Pass the same `-var` or `terraform.tfvars` values you used before.

## The Nitro phase

```bash
kubectl --namespace tool-runner get pods -o wide
python3 load/run_load.py --phase nitro-sandbox
python3 load/summarize.py
```

Use the same options as in the source phases. The driver saves them, and `summarize.py`
refuses to compare phases that ran with different ones. `summarize.py` writes two tables to
`results/out/` on your computer:

| File | Rows |
|---|---|
| `latency.csv` | one per phase, neighbour level and script: reps, n, failed, mean, p50, p95, p99 |
| `comparison.csv` | one per neighbour level and script: p50 and p95 of the three phases, and Nitro against Kata and against gVisor |

Table note: the files cover one run of each phase, n = 10 repetitions of 20 requests per cell, in the window of that run. Latency is in milliseconds, and lower is better in both tables.

To read them, start with `n`. It is the number of successful requests behind a row (10 reps of 20
requests, so at most 200). `p99` is n/a where `n` is below 100. A ratio of 0.80 in
`comparison.csv` means the Nitro latency is 20% lower. Each cell has 10 repetitions on one node.
The node is in one Availability Zone. Treat a difference of 2 or 3% as noise, and look at the
spread across repetitions in the raw files.

## Check the Python code

The load driver, the summary script and the app are Python 3.12 with the standard library
only. The Python code runs `sh -c` with fixed strings, and it passes each value as an argument.
The only shell script outside the app image is `scripts/migrate.sh`.
`ruff.toml` and `mypy.ini` hold the settings. `mypy` runs in strict mode. These three commands
pass:

```bash
uvx ruff format --check app load
uvx mypy
python3.12 -m unittest discover -s load
```

`uvx ruff check app load` prints four `S603` findings, one for each `subprocess` call in
`app/server.py` (line 78) and `load/bench.py` (lines 80, 95 and 266). Ruff reports `S603` for any call
whose argument list holds a value that is not a literal, such as a variable. Each of these calls passes a list, starts no
shell and names an absolute path (`/usr/bin/env` or `/bin/sh`). The values in the list come from fixed
sets. The sample adds no exception for the findings. Name the folders `app` and `load`. Ruff checks every
`.py` file under the folder you give it, so `ruff check .` also reads scripts that you keep in `results/`.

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
| `iperf3`, `fio`, `sysbench` | 3.19.1, 3.39, 1.0.20 |

Table note: each row is a version number, current in December 2026, so no unit applies, and the level is exact. The providers are pinned in `terraform/versions.tf`, the chart in `terraform/variables.tf`, gVisor in `terraform/variables-gvisor.tf` and the tools in `load/Dockerfile`. For Terraform and Amazon EKS the table gives the lowest version that works.

## Good to know

- `kata-deploy` installs into `kube-system` with the release name `kata-deploy`. If the
  cluster has a release or a RuntimeClass of that name, set `kata_release_name`, and expect a
  clash on the cluster-scoped objects the chart creates.
- The Auto Mode node class and pools are named `migration`, `nitro` and `loadgen`, and the
  RuntimeClass is named `gvisor`. Terraform fails on `apply` if objects with those names exist.
- The single node and the single Availability Zone make this a sample for
  comparing runtimes on one workload. They are not a sizing guide.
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

   If the list shows a `start-NN` or `dens-NN` pod, delete it by name.

3. Remove the workload and the infrastructure. If you set `install_ebs_csi_addons=false`, add the
   same `-var` to the `destroy` command:

   ```bash
   kubectl delete -k manifests/nitro-sandbox
   terraform -chdir=terraform destroy
   ```

4. Check that the EBS volumes of the disk test are gone. This command only reads. It lists any
   volume that EBS CSI created for the claims `disk-kata-qemu`, `disk-gvisor` and `disk-nitro-sandbox`:

   ```bash
   aws ec2 describe-volumes --region $AWS_REGION \
     --filters "Name=tag:kubernetes.io/created-for/pvc/name,Values=disk-kata-qemu,disk-gvisor,disk-nitro-sandbox" \
     --query 'Volumes[].[VolumeId,State]' --output text
   ```

   No output means no volume is left. A volume in the state `available` or `in-use` is left. Delete it
   in the console or with `aws ec2 delete-volume` after you check that it is yours. This check has not run on a cluster. The Auto Mode driver may
   tag its volumes in another way, and then the command prints nothing for them. If you are not sure, list
   the volumes of the cluster in the EC2 console.

If you have not run the migration, run `terraform destroy` without changes. It deletes both node
groups too. Auto Mode removes the empty `nitro` and `loadgen` nodes after about a minute.
`terraform destroy` deletes the two ECR repositories with their images.

Clean up does not remove your cluster, the add-ons you created in the prerequisites, any add-on the cluster had
before this sample, or the results on your computer in `results/`.
