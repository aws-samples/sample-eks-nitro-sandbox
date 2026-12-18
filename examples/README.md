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

The cluster and the installs that blueprints share are in [Shared setup](#shared-setup) below.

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

## Shared setup

Every blueprint starts from one EKS Auto Mode cluster. Some also need an install that other
blueprints share. This section holds the commands for the cluster and for each shared install,
in the order to run them, so you can build the cluster for any blueprint from this repository
alone. A blueprint's own script reads a shared install and never changes it: when one is missing,
the script stops and names the step here.

| Shared setup | Needed by |
|---|---|
| [Create the cluster](#create-the-cluster) | every blueprint |
| [Amazon EFS CSI driver](#install-the-amazon-efs-csi-driver) | [S3 Files](storage/s3-files/README.md), [Rex](integrations/rex/README.md) |
| [agent-sandbox](#install-agent-sandbox) | [Warm pool](getting-started/warm-pool/README.md), [Rex](integrations/rex/README.md) |
| [Gateway API and agentgateway](#install-gateway-api-and-agentgateway) | [Rex](integrations/rex/README.md) |
| The `external-dns` add-on | only the optional address step of [Rex](integrations/rex/README.md#optional-an-address-for-rex-for-ios), which has its own step |

Run the blocks in one shell, or set these values again in a new one. `TAG_KEY` and `TAG_VALUE`
are the tag that the commands below put on what they create. The default, `auto-delete=no`, is a tag
some accounts use to mark resources that automatic clean up must keep. Use your organization's tag
instead, or remove the tag arguments and the tagging steps from the commands if you do not tag.

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2
export TAG_KEY=auto-delete TAG_VALUE=no
export KUBECONFIG_FILE="$HOME/.kube/$CLUSTER_NAME.yaml"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

A blueprint's `.env` file holds its own values, such as `CLUSTER_NAME` and `NAMESPACE`. To use
one in your shell, load it with `set -a; source .env; set +a`. A plain `source` sets the
variables without exporting them, so a command that runs as its own process does not see them.

### Create the cluster

All the blueprints were run on Kubernetes 1.36, the version in the command below. The
maintainers change it in this one place and in the [hello sandbox](getting-started/hello-sandbox/README.md)
blueprint's step 1, which holds the same command.

`--tags` puts your tag on the VPC, subnets, route tables, internet gateway, NAT gateway, Elastic IP,
cluster and CloudFormation stack. `--kubeconfig` makes eksctl write the cluster's connection to a
file of its own. Without it, eksctl adds the cluster to `~/.kube/config` and switches your current
context to it, which breaks any other terminal that works on another cluster. This takes about
15 minutes.

```bash
eksctl create cluster --name $CLUSTER_NAME --version 1.36 --region $AWS_REGION --enable-auto-mode \
  --tags $TAG_KEY=$TAG_VALUE --kubeconfig "$KUBECONFIG_FILE"
export KUBECONFIG="$KUBECONFIG_FILE"
kubectl config get-contexts -o name
```

The last command prints the context name, for example
`<IDENTITY>@sandbox-demo.us-west-2.eksctl.io`. Put it in a blueprint's `.env` as `KUBE_CONTEXT`
when the blueprint has that setting. In a new shell, run the `export KUBECONFIG` line again.

eksctl's `--tags` does not reach everything the cluster creates. The default security group of
the VPC, the cluster security group, the shared security group of the AWS Load Balancer
integration, the main route table and the `metrics-server` add-on come up with no tag. Tag them,
then list anything in the VPC that still has none (each list prints nothing when every resource
has the tag):

```bash
VPC_ID=$(aws eks describe-cluster --name $CLUSTER_NAME --region $AWS_REGION --query cluster.resourcesVpcConfig.vpcId --output text)
V="Name=vpc-id,Values=$VPC_ID"; MISSING="[?!(Tags[?Key=='$TAG_KEY'])]"
for id in \
  $(aws ec2 describe-security-groups --region $AWS_REGION --filters $V --query "SecurityGroups$MISSING.GroupId" --output text) \
  $(aws ec2 describe-route-tables --region $AWS_REGION --filters $V --query "RouteTables$MISSING.RouteTableId" --output text); do
  aws ec2 create-tags --region $AWS_REGION --tags Key=$TAG_KEY,Value=$TAG_VALUE --resources $id
done
aws eks tag-resource --region $AWS_REGION --tags $TAG_KEY=$TAG_VALUE --resource-arn \
  $(aws eks describe-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name metrics-server --query addon.addonArn --output text)

# The audit: the three EC2 lists print nothing when every resource has the tag, and each
# add-on prints its name and the tag's value (None means the add-on has no tag).
aws ec2 describe-security-groups --region $AWS_REGION --filters $V --query "SecurityGroups$MISSING.GroupId" --output text
aws ec2 describe-route-tables --region $AWS_REGION --filters $V --query "RouteTables$MISSING.RouteTableId" --output text
aws ec2 describe-subnets --region $AWS_REGION --filters $V --query "Subnets$MISSING.SubnetId" --output text
for a in $(aws eks list-addons --cluster-name $CLUSTER_NAME --region $AWS_REGION --query 'addons[]' --output text); do
  aws eks describe-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name $a \
    --query "[addon.addonName, addon.tags.\"$TAG_KEY\"]" --output text
done
```

Run the post-pass again after you install an add-on that creates security groups. The instances
that Auto Mode launches are managed by EKS, so they are not in your account's EC2 list and their
tags cannot be read.

### Install the Amazon EFS CSI driver

[S3 Files](storage/s3-files/README.md) and [Rex](integrations/rex/README.md) mount S3 Files through
the Amazon EFS CSI driver, version 3.5.1 or newer. Auto Mode does not include it. The driver needs
two IAM roles, one for its controller and one for its node service account, each attached to its
service account through EKS Pod Identity. IAM role names are shared by the whole account, so the
roles below carry the cluster name: a second cluster in the account gets roles of its own, and
removing one cluster's roles leaves the other's. `create-role` stops with `EntityAlreadyExists`
when a name is taken, so it never reuses a role that another setup made. The AWS CLI route of the
Amazon EKS User Guide, [*Use Amazon S3 file system storage with the Amazon EFS CSI driver*](https://docs.aws.amazon.com/eks/latest/userguide/s3files-csi.html),
has the same steps with its own role names, which are the same in every cluster of an account.
The guide's commands add no tags, and these do. Run them in this order, and wait for the add-on at the end:

```bash
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}'
for r in controller node; do
  aws iam create-role --role-name "$CLUSTER_NAME-efs-csi-$r" --assume-role-policy-document "$TRUST" \
    --tags Key=$TAG_KEY,Value=$TAG_VALUE --query Role.Arn --output text
done
for p in service-role/AmazonS3FilesCSIDriverPolicy AmazonS3FilesClientFullAccess; do
  aws iam attach-role-policy --role-name "$CLUSTER_NAME-efs-csi-controller" --policy-arn "arn:aws:iam::aws:policy/$p"
done
for p in AmazonS3FilesClientFullAccess AmazonS3ReadOnlyAccess AmazonElasticFileSystemsUtils; do
  aws iam attach-role-policy --role-name "$CLUSTER_NAME-efs-csi-node" --policy-arn "arn:aws:iam::aws:policy/$p"
done
for r in controller node; do
  aws eks create-pod-identity-association --cluster-name $CLUSTER_NAME --region $AWS_REGION --namespace kube-system \
    --service-account "efs-csi-$r-sa" --role-arn "arn:aws:iam::$ACCOUNT_ID:role/$CLUSTER_NAME-efs-csi-$r" \
    --tags $TAG_KEY=$TAG_VALUE --query association.associationId --output text
done
aws eks create-addon --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name aws-efs-csi-driver \
  --addon-version v3.5.1-eksbuild.1 --tags $TAG_KEY=$TAG_VALUE --query addon.status --output text
aws eks wait addon-active --cluster-name $CLUSTER_NAME --region $AWS_REGION --addon-name aws-efs-csi-driver
```

The roles come first because an association needs its role, and the add-on comes last so its pods
start with their associations in place. `v3.5.1-eksbuild.1` is the version the blueprints were run
on. The blueprints' scripts read the driver and its node role and never change them.

### Install agent-sandbox

The [agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) controller gives the cluster
the `Sandbox` API and its extensions (`SandboxTemplate`, `SandboxWarmPool`, `SandboxClaim`). This is
step 1 of the [warm pool](getting-started/warm-pool/README.md) blueprint, without the pool. The
blueprints were run on v1.0.10.

```bash
kubectl apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/v1.0.10/sandbox-with-extensions.yaml
kubectl -n agent-sandbox-system rollout status deploy/agent-sandbox-controller
```

### Install Gateway API and agentgateway

The Kubernetes Gateway API CRDs v1.7.0 and [agentgateway](https://agentgateway.dev/) v1.8.1 (its CRDs
and its controller, in `agentgateway-system`) give the cluster the GatewayClass `agentgateway`.
[Helm](https://helm.sh/docs/intro/install/) 4 or newer runs the last two commands.

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version v1.8.1 --namespace agentgateway-system --create-namespace
helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version v1.8.1 --namespace agentgateway-system --wait
```

### Delete the cluster

Remove each blueprint first, with its own clean up. Do not run the
[hello sandbox clean up](getting-started/hello-sandbox/README.md#clean-up) before a blueprint that
builds on the cluster, because it deletes the cluster. Then remove the cluster. Deleting it also
removes the EFS CSI driver add-on and the Pod Identity associations, so only the two roles are left
to delete:

```bash
eksctl delete cluster --name $CLUSTER_NAME --region $AWS_REGION
for r in controller node; do
  for arn in $(aws iam list-attached-role-policies --role-name "$CLUSTER_NAME-efs-csi-$r" --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$CLUSTER_NAME-efs-csi-$r" --policy-arn "$arn"
  done
  aws iam delete-role --role-name "$CLUSTER_NAME-efs-csi-$r"
done
```

**When eksctl ends with an error about the VPC having dependencies**, the CloudFormation stack
`eksctl-$CLUSTER_NAME-cluster` is left in `DELETE_FAILED`. eksctl deleted the control plane before it
reached the VPC, so running `eksctl delete cluster` again answers `No cluster found for name`
and does nothing. Something that eksctl did not create is in the VPC, usually a security group
or a network interface that another tool or a person added. Look at what is there, remove it
only when it is yours, and delete the stack yourself:

```bash
VPC_ID=$(aws cloudformation describe-stack-resources --region $AWS_REGION --stack-name eksctl-$CLUSTER_NAME-cluster \
  --logical-resource-id VPC --query 'StackResources[0].PhysicalResourceId' --output text)
aws ec2 describe-network-interfaces --region $AWS_REGION --filters Name=vpc-id,Values=$VPC_ID \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,Description,Status]' --output table
aws ec2 describe-security-groups --region $AWS_REGION --filters Name=vpc-id,Values=$VPC_ID \
  --query 'SecurityGroups[].[GroupId,GroupName,Description]' --output table
```

Delete what is yours. For anything that belongs to someone else, ask them first. Then delete the stack:

```bash
aws cloudformation delete-stack --region $AWS_REGION --stack-name eksctl-$CLUSTER_NAME-cluster
aws cloudformation wait stack-delete-complete --region $AWS_REGION --stack-name eksctl-$CLUSTER_NAME-cluster
```

Create a cluster of the same name only after the stack is gone, because eksctl reuses the stack name.
