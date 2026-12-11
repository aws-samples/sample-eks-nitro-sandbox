# Run a Rex terminal server for each developer in its own Nitro sandbox

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. This blueprint builds on
[VS Code in the browser](../../agent-sandbox/ide/README.md) (a developer workspace as an
agent-sandbox `Sandbox`), [Coding agents for developers](../../ai-agents/coding-agents-for-developers/README.md)
(coding CLIs on Amazon Bedrock through EKS Pod Identity),
[Docker builds](../../ci-cd/docker-builds/README.md) (a privileged Docker daemon in a sandbox)
and [S3 Files](../../storage/s3-files/README.md) (a workspace on Amazon S3 Files). The commands
below use files from this repository, so clone it if you have not already, and run them from
this blueprint's folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/integrations/rex
```

For this blueprint you also need:

- [Rex for Mac](https://www.superlogical.com/rex/docs/installation), and an SSH key pair on your
  Mac (`~/.ssh/id_ed25519` by default). Rex for iOS needs the optional step at the end.
- Docker with Buildx on the machine that builds the image, and `jq`. The scripts also use the
  AWS CLI and `kubectl` from the home page.
- The agent-sandbox controller, from the
  [warm pool](../../getting-started/warm-pool/README.md) blueprint's step 1.
- The Amazon EFS CSI driver add-on, 3.5.1 or newer, with a Pod Identity association for its
  node service account, as the [S3 Files](../../storage/s3-files/README.md) blueprint sets up.
  Auto Mode does not include it.
- Access to the Anthropic Claude model in
  [Amazon Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html) in
  your Region, and to the OpenAI model on Bedrock for Codex.

A run costs the developer's pod while it runs (4 vCPU and 8 GiB by default), the S3 bucket's
storage and requests, the image in Amazon ECR, and the Bedrock tokens the CLIs use. The optional
step adds one Network Load Balancer while it exists, and a Route53 hosted zone if it creates one.

## Overview

[Rex](https://www.superlogical.com/rex/docs/what-is-rex) is a terminal multiplexer. Its server
keeps every session, tab, pane and its history, and the Rex apps for Mac and iPhone and the
`rex` CLI attach to it and detach again. This blueprint runs one Rex server per developer in a
Nitro sandbox: a pod with `runtimeClassName: isolated-sandbox`, owned by an agent-sandbox
`Sandbox`. The pod is a full development environment built from one version file, with the
coding CLIs on Amazon Bedrock and a Docker daemon of its own.

- **One developer, one sandbox.** Rex, sshd, the developer's shells, the coding CLIs, their
  builds and a privileged Docker daemon run in the pod's own lightweight VM, with its own
  kernel. A container escape from any of them reaches that VM, not the node or another
  developer's pod.
- **Stop the pod, keep the work.** `stop.sh` deletes the `Sandbox`, which removes the pod and
  stops the compute cost. The developer's workspace stays on Amazon S3 Files, and `start.sh`
  brings the same Rex sessions back in a new pod, with each coding CLI back in its pane.
- **The toolchain is one file.** [`image/mise.toml`](image/mise.toml) pins every language,
  build tool and coding CLI; the image is built from it and tagged by its hash.
- **Nothing is published.** sshd is a `ClusterIP` Service, and Rex for Mac reaches it through
  `kubectl port-forward` on `127.0.0.1`. Login is by key only.
- **The coding CLIs hold no key.** They call Amazon Bedrock with the pod's EKS Pod Identity
  credentials, through a role that may only invoke models.

*Figure 1: A developer's Rex server while it runs. The pod holds the live Rex state on local
disk and the workspace on S3 Files.*

![Rex for Mac on the developer's machine connects over SSH, through kubectl port-forward, to sshd on port 2222 in a Nitro sandbox pod inside an Amazon EKS cluster in the AWS Cloud. In the pod, sshd connects to the Rex server, which keeps sessions and panes, runs the coding CLIs in its panes and reads and writes its state on an emptyDir at /data. The coding CLIs call Amazon Bedrock with InvokeModel through Pod Identity. The workspace is a static volume on Amazon S3 Files, which holds the workspace and the saved Rex state.](images/rex-running.png)

## Versions

| Component | Version |
|---|---|
| [Rex server](https://www.superlogical.com/rex/docs/linux/installation) | 1.0.1 stable |
| [mise](https://github.com/jdx/mise) | 2026.12.6 |
| [agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) | TODO: the version on the cluster from the fresh run |
| [Amazon EFS CSI driver](https://github.com/kubernetes-sigs/aws-efs-csi-driver) add-on | TODO: from the fresh run (3.5.1 or newer) |
| Docker Engine, sidecar (`docker:dind`) | 29.9.2 |
| Docker CLI and Buildx, in the image | 29.9.2, 0.39.1 |
| Kiro CLI | 3.10.2 |
| Base image | `debian:bookworm-slim` |

The languages, build tools and coding CLIs are in [`image/mise.toml`](image/mise.toml):

```toml
TODO: the [tools] table of image/mise.toml, verbatim, once the fresh run has used it
```

## Files

| File | What it is |
|---|---|
| [`image/Dockerfile`](image/Dockerfile) | The developer's image: mise and every tool in `mise.toml`, Rex, sshd, Kiro CLI, the Docker CLI |
| [`image/mise.toml`](image/mise.toml) | The version file: languages, build tools, coding CLIs, Playwright |
| [`image/init.lua`](image/init.lua) | Rex's resume rules, which bring each coding CLI back after a stop and start |
| [`image/entrypoint.sh`](image/entrypoint.sh) | Restores the Rex state, starts sshd and Rex, and saves the state on SIGTERM |
| [`image/ready.sh`](image/ready.sh) | The readiness probe: Rex answers and sshd accepts connections |
| [`deploy/sandbox.yaml`](deploy/sandbox.yaml) | The developer's `Sandbox`: the pod, the Docker sidecar, the workspace claim |
| [`deploy/workspace-pv.yaml`](deploy/workspace-pv.yaml) | The static S3 Files volume for the workspace (`Retain`) |
| [`deploy/ssh-service.yaml`](deploy/ssh-service.yaml) | The `ClusterIP` Service for sshd |
| [`deploy/ssh-nlb.yaml`](deploy/ssh-nlb.yaml) | Optional: the internet-facing NLB for Rex for iOS |
| [`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json) | What the pod's role may do |
| [`deploy/namespace.yaml`](deploy/namespace.yaml), [`deploy/service-account.yaml`](deploy/service-account.yaml), [`deploy/pod-identity-trust.json`](deploy/pod-identity-trust.json) | The namespace, the service account and the role's trust policy |
| `deploy/s3f-*.json` | The bucket, file system and synchronization policies for S3 Files |
| [`scripts/setup.sh`](scripts/setup.sh) | Creates everything and starts the pod |
| [`scripts/build-image.sh`](scripts/build-image.sh) | Builds the image from `image/` and pushes it to ECR |
| [`scripts/stop.sh`](scripts/stop.sh), [`scripts/start.sh`](scripts/start.sh) | Delete and recreate the developer's `Sandbox` |
| [`scripts/connect.sh`](scripts/connect.sh) | `kubectl port-forward` to sshd on `127.0.0.1` |
| [`scripts/expose.sh`](scripts/expose.sh), [`scripts/unexpose.sh`](scripts/unexpose.sh) | Optional: add and remove the NLB and its Route53 name |
| [`scripts/clean.sh`](scripts/clean.sh) | Removes everything the blueprint created |
| [`rex-state-on-s3-files.md`](rex-state-on-s3-files.md) | Why Rex's state is copied rather than kept on S3 Files |

**Step 1: Configure `.env` and run setup.** Every value has a default; copy
[`.env.example`](.env.example) to `.env` to change one, such as `DEVELOPER` or
`SSH_PUBLIC_KEY_FILE`. Setup checks the cluster and the shared installs, creates the S3 Files
workspace, builds and pushes the image, creates the Bedrock role, and starts the pod.

```bash
cp .env.example .env    # optional
./scripts/setup.sh 2>&1 | tee setup.log
```

```text
TODO: output from the fresh run
```

TODO: one sentence on what to look at in the output.

**Step 2: Build the toolchain from one file.** TODO: the build's own checks (`mise ls --missing`,
`rex config check`), the image tag, size and build time, and `mise ls` in a pane.

```text
TODO: output from the fresh run
```

**Step 3: Give the pod a role.** The pod's service account `rex` has an EKS Pod Identity
association with one role. Every coding CLI in the pod uses it: Claude Code, Pi and OpenCode call
the Anthropic model with `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream`, and
Codex calls the OpenAI model on Amazon Bedrock's OpenAI-compatible endpoint, which needs
`bedrock-mantle:CreateInference`. The CLIs share one pod and one developer, so they share one
role; it grants model invocation and nothing else in the account.

```json
TODO: deploy/bedrock-role-policy.json, verbatim
```

```text
TODO: output from the fresh run (the association, and the pod's credential variables by name)
```

**Step 4: Connect from Rex for Mac.** `connect.sh` forwards a port on `127.0.0.1` of your Mac
to sshd in the pod. Leave it running, and in Rex for Mac add the host it prints.

```bash
./scripts/connect.sh
```

```text
TODO: output from the fresh run
```

TODO: key login and a refused password login, with output from the run.

**Step 5: Look inside the sandbox.** TODO: runtime class, guest kernel build, uptime and virtio
disks, each next to what an ordinary pod on the same node shows.

```text
TODO: output from the fresh run
```

**Step 6: Ask Claude Code from a Rex pane.** TODO: a prompt answered through Bedrock, and the
pane's environment with no model API key.

```text
TODO: output from the fresh run
```

**Step 7: Build with the toolchain, and keep caches off S3 Files.** TODO: Go, Python, Maven and
Gradle (Spring Boot), Rust, npm and Playwright builds; the directories created on `/workspace`;
`env` in an SSH shell and in a Rex pane.

```text
TODO: output from the fresh run
```

**Step 8: Build and run a container from a pane.** TODO: `docker build` and `docker run` as the
developer through the sidecar's Unix socket.

```text
TODO: output from the fresh run
```

**Step 9: Stop the pod and start it again.** TODO: each coding CLI in its own pane, its
`program_resume_records`, `stop.sh`, `start.sh`, the same sessions, machine ID and SSH host key,
and each pane back in its CLI.

*Figure 2: The developer's pod is stopped. No pod runs; the workspace and the saved Rex state are
on S3 Files, and the volume is kept.*

![Inside the Amazon EKS cluster no pod runs. A note says stop.sh deleted the Sandbox, and that on SIGTERM Rex saved its sessions and the pod copied its state to .rex-data in the workspace on S3 Files. The persistent volume is kept with the Retain policy and points, as a static volume, at Amazon S3 Files, which holds the workspace and the saved state.](images/rex-stopped.png)

*Figure 3: The pod started again. A new pod on the same volume restores the Rex state before Rex
starts, and Rex resumes the coding CLIs in their panes.*

![The same layout as Figure 1, in a new Nitro sandbox pod on the same volume. Step 1: the saved state is restored from the workspace on S3 Files into the Rex state emptyDir at /data. Step 2: the Rex server resumes the coding CLIs, which are back in their CLI. The developer connects through ssh and port-forward as before, and the CLIs call Amazon Bedrock through Pod Identity.](images/rex-started-again.png)

```text
TODO: output from the fresh run
```

## Optional: an address for Rex for iOS

Rex for iOS cannot use `kubectl port-forward`. `expose.sh` adds one internet-facing Network
Load Balancer for SSH, port 22 to the pod's 2222, that only the addresses in `SOURCE_RANGES`
can reach, and a Route53 name for it in a hosted zone you already have, or in a new zone it
creates for a domain you name. With a new zone, delegate the domain to the name servers it
prints, at your registrar.

```bash
SOURCE_RANGES=<YOUR_IP>/32 HOSTED_ZONE_NAME=<YOUR_ZONE> ./scripts/expose.sh
```

```text
TODO: output from the fresh run (the load balancer, its security group rule, the record)
```

TODO: Rex for iOS connecting, and a connection from another address not answering.

`unexpose.sh` removes the record, the load balancer and a zone `expose.sh` created, and leaves
the pod running.

## Good to know

- **A sandbox is sized when it boots.** TODO: the measured CPU and memory under a build, a
  browser and a CLI session together, the image size and the start time on a new node.
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches: Bedrock, package registries and anything else.
  To restrict it, see the [network policy](../../isolation/network-policy/README.md) blueprint.
- **The Docker daemon is privileged inside the sandbox.** A privileged container in the pod has
  the whole guest: the developer's container, its files and its credentials. It does not reach
  the node.

## Clean up

The commands use the values in `.env`, or the defaults.

```bash
./scripts/clean.sh
```

```text
TODO: output from the fresh run
```

agent-sandbox and the Amazon EFS CSI driver stay installed, because other blueprints share
them. If this is the last blueprint you ran, follow the
[hello sandbox](../../getting-started/hello-sandbox/README.md#clean-up) clean up to remove the
namespace and the cluster.

## Limitation: Rex state on S3 Files

Rex makes one hard link in its state directory, when it first creates `host-id`, and S3 Files
does not support hard links, so a Rex server with its state directory on S3 Files saves no
sessions. This blueprint keeps the live state on a local `emptyDir`, restores it from S3 Files
before Rex starts and saves it back on SIGTERM, so a stop that is not graceful loses what changed
since the pod started. [Rex state on a file system without hard links](rex-state-on-s3-files.md)
has the details, the trace and the state files.
