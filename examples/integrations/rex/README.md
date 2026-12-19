# Run a Rex terminal server for each developer in its own Nitro sandbox

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint's step 1 so you have a cluster with the runtime classes, and do not run its clean up
before you have finished with Rex, because that deletes the cluster. The home page's
[Shared setup](../../README.md#shared-setup) has every command for the cluster and the installs
below. This blueprint builds on
[VS Code in the browser](../../agent-sandbox/ide/README.md) (a developer workspace as an
agent-sandbox `Sandbox`), [Coding agents for developers](../../ai-agents/coding-agents-for-developers/README.md)
(coding CLIs on Amazon Bedrock),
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
- Docker with Buildx on the machine that builds the image, `jq`, and
  [Helm](https://helm.sh/docs/intro/install/) 4 or newer (this page was run with v4.2.4). The
  scripts also use the AWS CLI and `kubectl` from the home page. The scripts stop on Helm 3: the
  lifecycle relies on Helm 4's server-side apply.
- The agent-sandbox controller (v1.0.10): [Install agent-sandbox](../../README.md#install-agent-sandbox).
- The Amazon EFS CSI driver add-on, 3.5.1 or newer, with a Pod Identity association for its
  node service account. Auto Mode does not include it:
  [Install the Amazon EFS CSI driver](../../README.md#install-the-amazon-efs-csi-driver).
- The Kubernetes Gateway API CRDs v1.7.0 and [agentgateway](https://agentgateway.dev/) v1.8.1
  (its CRDs and its controller, in `agentgateway-system`), which give the cluster the
  GatewayClass `agentgateway`. Other blueprints may share them, so this blueprint does not
  install or remove them: `setup.sh` checks for them first, and `clean.sh` leaves them.
  [Install Gateway API and agentgateway](../../README.md#install-gateway-api-and-agentgateway)
  has the commands.
- A `KUBE_CONTEXT` in `.env` when your kubeconfig has more than one context. The home page's
  [Create the cluster](../../README.md#create-the-cluster) shows how to list the name.

- Access in [Amazon Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html),
  in your Region, to the models in the gateway's [name table](#the-model-name-table): Claude
  Opus, Sonnet and Haiku 5.5 through their US inference profiles, and the OpenAI GPT models on
  Bedrock's OpenAI-compatible endpoint (Bedrock Mantle).

A run costs the developer's pod while it runs (2 CPU and 8Gi by default), the gateway's proxy
pod, which keeps running while the developer's pod is stopped or suspended, the S3 bucket's
storage and requests, the image in Amazon ECR, and the Bedrock tokens the CLIs use. The optional
step adds one Network Load Balancer while it exists, and uses a public hosted zone you own (a
hosted zone costs a small monthly fee).

## Overview

[Rex](https://www.superlogical.com/rex/docs/what-is-rex) is a terminal multiplexer. Its server
keeps every session, tab, pane and its history, and the Rex apps for Mac and iPhone and the
`rex` CLI attach to it and detach again. This blueprint runs one Rex server per developer in a
Nitro sandbox: a pod with `runtimeClassName: isolated-sandbox`, owned by an agent-sandbox
`Sandbox`. The pod is a full development environment whose languages, build tools and coding
CLIs come from one mise version file, with a Docker daemon of its own.

Two Helm charts describe the Kubernetes side. [`charts/rex-platform`](charts/rex-platform/Chart.yaml)
is installed once per namespace: the AI gateway, its model names and the developers' service
account. [`charts/rex-developer`](charts/rex-developer/Chart.yaml) is installed once per developer,
as a release named after the developer: the `Sandbox`, the workspace volume and its claim, the SSH
keys and the SSH Service. The AWS side (the IAM role, the Pod Identity association, the S3 Files
file system and each developer's access point) stays in the scripts, which pass its IDs to the
chart as values. The templates set no `metadata.namespace`, following the Helm convention: every
`helm` command the scripts run names the namespace with `-n`, from `NAMESPACE` in `.env`, and the
objects land there. Every install has one form,
`helm upgrade --install --create-namespace --namespace <NAMESPACE> <release> <chart>`. The scripts
still create the namespace themselves, only when it is absent, label it
`app.kubernetes.io/part-of=rex`, and check that label before any `helm` call, so
`--create-namespace` never creates a namespace here; it only keeps the command the same
everywhere.

- **One developer, one sandbox.** Rex, sshd, the developer's shells, the coding CLIs, their
  builds and a privileged Docker daemon run in the pod's own lightweight VM, with its own
  kernel. A container escape from any of them reaches that VM, not the node or another
  developer's pod.
- **A developer is a Helm release.** `start.sh` installs the developer's release, and `stop.sh`
  runs `helm uninstall`, which removes the pod and stops the compute cost. The developer's
  workspace stays on Amazon S3 Files, and the next `start.sh` brings the same Rex sessions back in
  a new pod, with each coding CLI back in its pane. `suspend.sh` and `resume.sh` do the same on a
  schedule with `helm upgrade --set suspended=true|false`, without removing the release. Two
  developers in one namespace are two releases, each with its own volume and files.
- **One image for every developer.** Every developer's pod runs the same image as the user `rex`
  (uid 1000), with `HOME=/home/rex`, so every SSH login is `rex@...`.
- **Every login and pane opens in `/workspace`.** `HOME` is local to the pod and empty on each
  start, while `/workspace` is on S3 Files and is where Claude Code's folder trust is recorded, so
  a login shell that starts in `HOME` moves to `/workspace`
  ([`image/profile.sh`](image/profile.sh)). Rex runs a pane's command through that login shell, so
  `rex new` and `rex new -- claude` open there too, and `claude` opens without the trust question.
  A pane given another folder (`rex new --cwd DIR`) stays in it. Asking for `--cwd ~` also lands in
  `/workspace`, because a shell cannot tell that from the default.
- **The toolchain is one file.** [`image/mise.toml`](image/mise.toml) pins every language and
  build tool, and Claude Code, Codex, OpenCode, Pi and Oh My Pi. The Dockerfile pins the rest:
  Rex, Kiro CLI, the Docker CLI and Buildx. The image is tagged by a hash of the files in `image/`.
- **By default, nothing is published.** sshd is a `ClusterIP` Service, and Rex for Mac reaches it
  through `kubectl port-forward` on `127.0.0.1`. Login is by key only. The optional `expose.sh`
  adds a load balancer for Rex for iOS that only the addresses you name can reach, and a name
  for it, `<developer>.<DOMAIN>`, in a zone you own, made by ExternalDNS.
- **The developer's pod has no AWS credentials.** Claude Code, Codex, OpenCode, Pi and Oh My Pi
  ask the blueprint's AI gateway for a model by name, over a `ClusterIP` Service inside the
  cluster. The gateway, an agentgateway proxy in the blueprint's namespace, is the only workload
  with an AWS role: it calls Amazon Bedrock through EKS Pod Identity, and the role may invoke only
  the models in the gateway's name table. Kiro CLI cannot use the gateway
  ([The coding CLIs](#the-coding-clis)).

*Figure 1: A developer's Rex server while it runs. The pod holds the live Rex state on local
disk and the workspace on S3 Files.*

![Rex for Mac on the developer's machine connects over SSH, through kubectl port-forward, to sshd on port 2222 in a Nitro sandbox pod inside an Amazon EKS cluster in the AWS Cloud. In the pod, sshd connects to the Rex server, which keeps sessions and panes, runs the coding CLIs in its panes and reads and writes its state on an emptyDir at /data. The coding CLIs call the AI gateway, an agentgateway proxy with a ClusterIP Service inside the cluster and outside the sandbox pod, by model name, and the gateway calls Amazon Bedrock with its Pod Identity role. The workspace is a static volume on Amazon S3 Files, which holds the workspace and the saved Rex state.](images/rex-running.png)

## How it works

### The developer's pod

Each developer has one agent-sandbox `Sandbox`, `rex-<DEVELOPER>`, from
[`charts/rex-developer/templates/sandbox.yaml`](charts/rex-developer/templates/sandbox.yaml). Its pod runs with
`runtimeClassName: isolated-sandbox`, in a lightweight VM with its own kernel, and has two
containers:

- **`rex`**: sshd on port 2222, the Rex server, and the developer's shells and coding CLIs, all
  as the user `rex` (uid 1000), who may use `sudo` ([Installing software](#installing-software)). sshd accepts only the keys in
  `SSH_PUBLIC_KEY_FILE`, one per line, and refuses passwords, keyboard-interactive login and `root`.
- **`dind`**: a Docker daemon, privileged inside the sandbox, on a Unix socket in a volume the
  `rex` container shares, with no TCP listener. The developer, in the `docker` group, uses it
  with the ordinary `docker` CLI. Its data root, `/var/lib/docker`, is a block volume of its own
  ([The pod's disks](#the-pods-disks)), so images and build cache last until the pod stops.

Where the pod keeps what:

| Path | Volume | What is there |
|---|---|---|
| `/workspace` | a static Amazon S3 Files volume (`Retain`), one access point per developer | The developer's projects, and under `/workspace/.home` each CLI's settings and session history. It outlives the pod and the Helm release. |
| `/data` | local `emptyDir`, on the guest's disk | The live Rex state, the pod's machine ID and SSH host key ([Rex state on local disk](#rex-state-on-local-disk-saved-at-shutdown)). |
| `/home/rex` (`HOME`) | local `emptyDir`, on the guest's disk | Generated configuration, with links into `/workspace/.home` for what must persist. |
| `/tmp` | local `emptyDir`, on the guest's disk | Temporary files. |
| `/cache` | an EBS volume of its own | The runtimes' caches: Go, `uv` and pip, Maven, Gradle, Cargo, npm, pnpm, Yarn, bun, mise. |
| `/var/lib/docker` (the `dind` container) | an EBS volume of its own | Docker's images and build cache. |

Sizes, and what each disk is for, are in [The pod's disks](#the-pods-disks).

Playwright's browser is installed in the image, under `/opt/ms-playwright`. The cache variables are set in the image and kept for login shells by
`/etc/profile.d/rex-pod.sh`, and Gradle's project cache and build directories go to `/cache` too
([`image/gradle/`](image/gradle/gradle.properties)). Builds then write their downloads and
intermediate files to local disk instead of S3 Files. What stays in a project is its own build
output by design, such as Maven's `target/`, `node_modules/` or a `uv` `.venv`.

What the image has, from [`image/mise.toml`](image/mise.toml) (pipx is added by the [`Dockerfile`](image/Dockerfile)): Node.js with npm, pnpm and Yarn Classic (1.22.22, from the npm registry at an exact version), bun, Python with pip, `uv` and pipx (1.21.5), Java
with Maven and Gradle, Go, and Rust with Cargo. Node.js 26 ships no Corepack, so pnpm and Yarn come from `image/mise.toml`. It has no .NET, Ruby or PHP (not installed, not tested). The sections below say where each tool puts its
files and what survives a restart; [Dependencies on S3 Files](#dependencies-on-s3-files) has the measurements.

### The pod's disks

A sandbox's guest has one writable disk of its own, 10 GB when the pod asks for nothing, and every `emptyDir` is a folder on it. A
`docker build` of this blueprint's own image needs about 18 GiB, so a pod with that one disk filled it, and a full disk stops the developer's
shell and coding CLI as well. The pod therefore gives the two heavy folders disks of their own and sizes the guest's disk on purpose:

| Folder | Where it lives (device in the guest) | Default size | Set by |
|---|---|---|---|
| `/data`, `/home/rex`, `/tmp`, and the root file system | the guest's own disk (`/dev/vdb2`, 9.9 GB shown by `df`) | 10Gi | `POD_DISK`, the container's `ephemeral-storage` |
| `/cache` | an EBS volume of its own (`/dev/vdf`, 20 GB shown) | 20Gi | `POD_CACHE_DISK` |
| `/var/lib/docker` (the `dind` container) | an EBS volume of its own (`/dev/vde`, 39.1 GB shown) | 40Gi | `POD_DOCKER_DISK` |
| `/dev/shm` | memory | 2Gi | `POD_SHM`, counted in `POD_MEMORY` |
| Docker's `/run`, the socket and its config | the guest's own disk | small | not set |
| `/workspace` | Amazon S3 Files | no limit | not set |

The two volumes are generic ephemeral volumes in the pod spec: Kubernetes makes the claims with the pod and deletes them, and their EBS
volumes, when the pod goes. Nothing on any of these disks outlives a stop, a suspend or a replaced pod; only `/workspace` does. The volumes use an
EBS `StorageClass` (EBS CSI, `gp3`, encrypted, `reclaimPolicy: Delete`, `WaitForFirstConsumer`). `setup.sh` uses `STORAGE_CLASS` from `.env`, or the one default class that
fits and carries the tags below, or creates [`deploy/storage-class.yaml`](deploy/storage-class.yaml) (`rex-gp3`) when it is absent, and never changes a class that exists. Its volumes carry
`ManagedBy=rex` and the pairs of `EXTRA_TAGS` (see [Tags](#tags)). `clean.sh` removes `rex-gp3` only while it carries the blueprint's label.

**What the sandbox honors.** Each way of sizing a disk was tried on a pod:

| Setting | Result in the guest |
|---|---|
| `emptyDir.sizeLimit` of 1Gi on a folder | Not enforced: `df` still shows the whole 9.9 GB disk, 2 GiB were written into the folder, and the pod kept running. The blueprint sets none, except `/dev/shm`, which is memory. |
| `resources` `ephemeral-storage` (request 2Gi, limit 3Gi) | Sets the size of the guest's disk: `df` shows 2.9 GB. A limit of 30Gi, and a request of 30Gi on its own, each gave 29.9 GB. All `emptyDir`s share that one disk, so it is a size for the whole pod, not for a folder. Writing past it fails with `No space left on device`. |
| A generic ephemeral volume (`gp3`) | A separate virtio disk (`/dev/vdd`, `/dev/vde`) of the size asked, formatted in the guest and mounted in place of an `emptyDir`. |

So `ephemeral-storage` sizes the guest's disk for `/data`, the home folder, `/tmp` and the root file system, and the folders that can fill it
get volumes of their own. The node's allocatable ephemeral storage, 71 GiB on the `m7i.xlarge` nodes of the test cluster, is what the scheduler counts the
`POD_DISK` of every pod on the node against.

Set the sizes in `.env` (whole numbers of `Gi` or `Ti`; the chart's schema and the scripts refuse anything else, such as `40GB` or `1.5Gi`). They are fixed when the pod boots, so
a change replaces the pod: `./scripts/suspend.sh` then `./scripts/resume.sh`, as for [Pod size](#pod-size). A `helm upgrade` on a running pod changes the
`Sandbox` only. A release started by an earlier version has no `StorageClass` recorded: run `./scripts/setup.sh` once, which is safe to run again.

**What fills each disk.** On a pod with 21 more tools in `mise.toml`, the folders under `/cache` after `mise install` were `mise-data` (2.3 GB), `mise`
(757 MB), `uv` (692 MB), `cargo-target` (234 MB), `pycache` (110 MB) and `cargo` (68 MB), about 4.2 GB, so 20Gi leaves room for several projects' dependencies.
Docker's volume holds images and the build cache, the large one.

**Building this blueprint's image in the pod.** A `docker build` of the whole image (every tool in `mise.toml`) in a developer's terminal, with the
`dind` sidecar, finishes at the default sizes. Its disk use on `/var/lib/docker` rose steadily to 18.8 GB (17.9 GiB) at the end,
with `docker system df` showing the image at 11.2 GB and the build cache at 11.2 GB (they share their layers), so the default 40Gi leaves about 2.2 times that. The build took about 18 minutes
from an empty cache. A build after a change adds its new layers to the first build's image and cache, so
prune first (`docker builder prune -af`). With a `POD_DOCKER_DISK` under about 20Gi a build of the whole image does not fit: build it on your
own machine with `./scripts/build-image.sh`, which is the normal way, and use the pod for small images.

**What stops one folder from starving the rest.** With `/var/lib/docker` full (`No space left on device`, `docker build` failing), `/cache`, `/tmp`, the home folder and `/data` were still
writable and the Rex server and sshd still answered.

**Usage, and what to do at 90%.**

```bash
df -h /cache /tmp /data /home/rex      # in a Rex pane or an SSH login
docker system df                       # Docker's images and build cache
```

`/var/lib/docker` is inside the `dind` container, so `docker system df` is the view from the terminal. At 90%:
`docker builder prune -af` and `docker image prune -a` for Docker, `mise prune` and `uv cache clean` for `/cache`.
The guest's own disk (`/tmp`, the home folder) is cleared by deleting what the developer put there.

### AWS and EKS tools

The same file pins 21 tools for Kubernetes, GitOps, AWS, Terraform and CloudFormation, so a developer can use them without
installing anything (x86_64 only for now): `kubectl`, `helm`, `kustomize`, `kubectx`, `kubens`, `kubelogin` (the
[int128/kubelogin](https://github.com/int128/kubelogin) OIDC plugin, not the Azure one), `k9s`, `kubebuilder`, `argocd`, `flux`, `eksctl`,
`aws-iam-authenticator`, the AWS CLI v2 (`aws --version` prints `aws-cli/2`; the `awscli` package on PyPI is the old v1 line) and the AWS SAM CLI (`sam`),
`terraform`, `tflint`, `terraform-docs`, `pre-commit`, `cfn-lint`, `cfn` (the CloudFormation CLI) and `checkov`. The apt package
`bind9-dnsutils` adds `dig` and `nslookup`.

- **How they are pinned and checked.** Eighteen are native binaries or Python launchers that mise installs from a release at an exact version
  (mise's `aqua` backend checks the checksum where the registry has one). Three come from PyPI, through mise's `pypi:` backend, the image's Python and `uv`:
  `cfn-lint`, `cloudformation-cli` and `checkov`. They are pinned to an exact version, and nothing checks their package hashes: `checkov` has no Linux
  x86-64 asset in the `aqua` registry, `cfn-lint` has only a PyPI backend, and `cloudformation-cli` is not in the mise registry. The image build stops
  when `mise ls --missing` lists anything, prints the `kubectl`, `helm` and `terraform` versions, and stops if `aws` is not v2.
- **No `tfenv`.** mise pins `terraform`, and `tfenv` would put a second `terraform` wrapper on `PATH`.
- **`cfn` writes `rpdk.log`** into the folder you run it from, so run it from a folder you do not mind. On Python 3.15 it also prints `SyntaxWarning` lines on stderr.
- **`kubectl`** supports a cluster within one minor version of its own. Change the pin in `mise.toml` for an older cluster.

Where each tool keeps its state, measured on the running pod (each tool run in a new Rex session, then the files it wrote listed), and what comes back
after `suspend.sh` and `resume.sh` or `stop.sh` and `start.sh`, which both replace the pod:

| Tool | State | Where | After a new pod |
|---|---|---|---|
| `kubectl`, `kubectx`, `kubens`, `k9s`, `kubelogin` | kubeconfig | `~/.kube/config` | Gone: `~/.kube` is on the pod's local disk |
| `aws`, `sam`, `eksctl` | profiles and the SSO cache | `~/.aws/` | Gone, for the same reason |
| `helm` | repositories, registry login | `~/.config/helm/`, `~/.local/share/helm/` | Gone |
| `helm` | chart and index cache | `/cache/xdg/helm/` (`XDG_CACHE_HOME`) | Gone (local disk) |
| `terraform` | providers | `.terraform/` in the project folder; no plugin cache folder is set | Stays when the project is under `/workspace` |
| `pre-commit` | hook environments | `/cache/xdg/pre-commit/` | Gone (local disk): the first run in a new pod fetches the hooks again |
| `pip`, `uv` | wheels the PyPI tools' installs use | `/cache/pip`, `/cache/uv` | Gone |

What stays is what [What persists and what does not](#what-persists-and-what-does-not) lists, and everything under `/workspace`. To keep a
kubeconfig or an AWS profile across a suspend, put it under `/workspace` and point `KUBECONFIG` (or the AWS CLI's config-file setting) at it; nothing in the image does that.

### Rex state on local disk, saved at shutdown

Rex keeps its sessions, panes and history in a state directory. It makes one hard link there,
when it first creates `host-id`, and S3 Files does not support hard links, so Rex cannot keep its
state on S3 Files directly. The pod's entrypoint ([`image/entrypoint.sh`](image/entrypoint.sh))
keeps the live state on the local `/data` and a copy on S3 Files in `/workspace/.rex-data`:

1. Before Rex starts, it restores the copy into `/data`. If the copy fails, the pod stops, so Rex
   never starts on part of its state.
2. On SIGTERM, it stops Rex, waits while Rex saves its sessions, and copies `/data` back to S3
   Files. The pod has 60 seconds for this (`terminationGracePeriodSeconds`). The copy leaves out
   Rex's uploads folder, where files dropped onto a pane land
   ([Rex features in the cloud](#rex-features-in-the-cloud)), so its time does not depend on them.

The machine ID and the SSH host key are in the same copy, so every new pod has the same host key
and Rex for Mac connects to it without a host key warning. A stop that is not graceful loses the
Rex changes since the pod started; [Limitation: Rex state on S3 Files](#limitation-rex-state-on-s3-files)
explains why.

### What persists and what does not

Whatever the developer sets up or installs in the places below is kept in `/workspace/.home` on S3
Files and is there after a stop and start. The entrypoint links each place at every start and never
deletes or overwrites a file that is already in `/workspace/.home`, with two exceptions that are marked in the
file: the pod's block in `gradle.properties` and its Gradle init script (below).

| What | Where in the pod | Kept |
|---|---|---|
| Claude Code, Pi and Oh My Pi settings, skills and sessions | `$CLAUDE_CONFIG_DIR`, `~/.pi`, `$PI_CONFIG_DIR` | yes |
| Codex: `config.toml`, `hooks.json`, `skills/`, `prompts/`, `rules/`, `memories/`, sessions | `~/.codex` | yes |
| OpenCode: `opencode.json`, skills, agents; sessions | `~/.config/opencode`; `~/.local/share/opencode` | yes |
| Kiro CLI: `skills/`, `agents/`, `steering/`, `prompts/`, `settings/`; sign-in | `~/.kiro`; `~/.local/share/kiro-cli` | yes |
| Kiro CLI sessions | `~/.kiro/sessions`, a link into the Rex state (`/data/kiro-sessions`) | yes, saved with the Rex state when the pod stops gracefully |
| The skills folder Codex, OpenCode, Pi and Oh My Pi share | `~/.agents` | yes |
| `~/.bashrc`, `~/.profile`, shell history, `known_hosts` and the developer's own SSH keys | `~/` and `~/.ssh` | yes |
| `git config --global` | `/workspace/.home/gitconfig` | yes; the pod adds `gh`'s credential helper for `github.com` only if you have none ([GitHub CLI](#github-cli)) |
| GitHub CLI sign-in (`gh auth login`) | `GH_CONFIG_DIR=/workspace/.home/config/gh` (`hosts.yml`) | yes |
| `npm install -g` and `pip install --user` | `~/.local/bin` and `~/.local/lib` (the image sets `npm_config_prefix`; `~/.local/bin` is last on `PATH`) | yes |
| `bun add -g` | `~/.local/lib/bun-global` and `~/.local/bin` (the image sets `BUN_INSTALL_GLOBAL_DIR` and `BUN_INSTALL_BIN`; the cache is `BUN_INSTALL_CACHE_DIR=/cache/bun`) | yes; a tool installed before a restart ran after it |
| `yarn global add` | `~/.local/lib/yarn-global` and `~/.local/bin` (the image sets `YARN_GLOBAL_FOLDER`; the cache is `YARN_CACHE_FOLDER=/cache/yarn`) | yes; a tool installed before a restart ran after it |
| `pipx install` | the venvs in `PIPX_HOME=/workspace/.home/pipx`, the commands in `~/.local/bin` (`PIPX_BIN_DIR`); pipx's logs and `pipx run` cache are links to `/cache/pipx` (unless a folder of that name is already in `PIPX_HOME`) | yes; see [Python tools](#python-tools) |
| `uv venv` and `uv pip install` in a folder under `/workspace` | the venv, where you put it | yes; see [Python tools](#python-tools) |
| `go install` and `cargo install` | `~/.local/bin` (the image sets `GOBIN` and `CARGO_INSTALL_ROOT`) | yes, the programs; Cargo's own list of what it installed (`~/.local/.crates.toml`) stays local |
| `~/.config/gh` (the same folder as `GH_CONFIG_DIR`), `git`, `uv`, `pip` | `~/.config` | yes, links only |
| Package and build caches | `/cache` | no, local on purpose: regenerable, and many small files |
| Maven's `~/.m2/settings.xml` (mirrors, credentials) | a link to `/workspace/.home/m2/settings.xml`; the repository stays in `/cache/m2` (`MAVEN_ARGS`) | yes; Maven read the mirror in the file after a restart |
| Gradle's `gradle.properties` and `init.d/` | links in `/cache/gradle` to `/workspace/.home/gradle`; the caches stay in `/cache/gradle` | yes; the pod adds its own entries without replacing yours (below) |
| Tools installed with `uv tool install` | `~/.local/share/uv`, with a link in `~/.local/bin` | no: the tool is on local disk and is gone after a restart, and its link in `~/.local/bin` then points at nothing; install it again, or use pipx or `uv venv` ([Python tools](#python-tools)). Pointing `UV_TOOL_DIR` at S3 Files does not work: `uv` fails with `Too many links` |
| Tools you install with `mise install` and `mise use -g` | the files in `/cache/mise-data` (`MISE_DATA_DIR`), the list in `/workspace/.home/config/mise/config.toml` (`MISE_GLOBAL_CONFIG_FILE`); the image's own tools are in `/opt/mise`, read-only | the list yes, the files no: `mise install` fetches them again ([Installing software](#installing-software)) |
| Packages you install with `sudo apt-get install` | `/usr`, `/etc`, `/var` of the pod | no: gone when the pod is replaced; ask the admin to add them to the image |
| Everything else in `~/.config`, `~/.local/share` and `~/.local/state` | `~/` | no |
| Kiro CLI's workspace trust, the gateway provider settings, the Rex entries | generated | written again at every start |

How the generated entries and the developer's files share a file:

- **Codex.** `config.toml` is written whole on the first start. After that the pod adds `model`,
  `model_provider`, `sandbox_mode` and `check_for_update_on_startup` only when the file has no such key
  before its first table, adds `[tools]` and `[notice.model_migrations]` only when they are absent,
  and rewrites the gateway's `[model_providers.agentgateway]` table between two `# >>> rex-pod` and
  `# <<< rex-pod` marker lines at every start (so a change of the gateway address reaches it). Every other
  key, table and comment is left alone, and the trust table is added once.
- **Maven.** The first start writes a `settings.xml` with an empty `<settings/>` element (an empty file is an error for
  Maven) only when `/workspace/.home/m2/settings.xml` is absent. After that the file is yours and is never rewritten.
- **Gradle.** The pod adds `org.gradle.projectcachedir=/cache/gradle-project` to `gradle.properties` between two
  `# >>> rex-pod` and `# <<< rex-pod` marker lines, written again at every start; your lines outside them stay (a
  `org.gradle.jvmargs=-Xmx1g` line was in effect after a restart). A file whose marker lines are not one matched pair
  is left as it is. The pod's init script `rex-build-dir.init.gradle.kts`, which puts each project's build directory
  under `/cache/gradle-build`, is copied into your `init.d/` at every start only while the file there still starts
  with its `// rex-pod:` line: edit a copy under another name, or remove that line to keep your version. A script of
  yours in `init.d/` stayed after a restart.
- **OpenCode.** `opencode.json` is merged with `jq`: the developer's top-level keys win, the two
  gateway providers are the pod's, and the developer's own providers and `mcp` entries stay.
- **Claude Code, Pi, Oh My Pi, Kiro CLI.** Unchanged: an entry is added only when there is none.

What the S3 Files volume does, measured on the running pod:

- It refuses a hard link (`Too many links`), accepts `chmod 600`, symbolic links, `flock` and a Unix
  socket, and keeps the mode of `~/.ssh` at `700`.
- Creating a small file took about 10 ms and reading one about 3 ms (500 files). `pip install pyfiglet`
  (596 files) into the volume took 29 s, `npm install -g semver` (65 entries) 4 s. A first install of a large
  package is therefore slower than on local disk, and later starts do not copy it again.
- The pod starts Rex about 5 s after it starts (4.7 to 5.4 s over eight starts with these links); the example
  start log further down was taken before them and shows 2.1 s.
- `sed -i` on a linked file (`~/.bashrc`, `~/.codex/config.toml`) replaces the link with a local file, and
  the change is then lost at the next start. Use `sed -i --follow-symlinks`, or an editor that writes in
  place. Appending (`>>`) is safe.
- npm removes an empty `~/.local/bin` when its last global package goes, so the entrypoint keeps a `.keep`
  file in it.
- `npm install -g` prints `mise ERROR failed to create shim staging directory` after it finishes, because the
  mise shims are in the read-only image. The package is installed and the command exits 0.

### Dependencies on S3 Files

`/workspace` is S3 Files, which is slow for many small files and refuses hard links. Measured on the running pod with
the tools of the image, with nothing overridden:

| What | Result |
|---|---|
| `npm install lodash@4.17.21` into `/workspace` (1,058 files in `node_modules`) | 52 s, cache warm or cold; 0.6 s into `/tmp` (about 50 ms a file). A project with tens of thousands of files takes correspondingly longer: keep a large dependency tree on local disk if you can, or accept the wait on the first install |
| `python3 -m venv` on `/workspace` | 11 s, against 1.6 s on local disk. Its `bin/python3` is a symbolic link to `/opt/mise/installs/python/3.15.3/bin/python3`, a path of the image |
| `uv pip install requests` into a venv on `/workspace` | no warning with `UV_LINK_MODE=copy`, which the image sets; without it `uv` prints `Failed to hardlink files; falling back to full copy` on every install |
| `bun add lodash@4.17.21` into `/workspace` | 15 s with `BUN_INSTALL_CACHE_DIR=/cache/bun`, which the image sets. With the cache on S3 Files it fails with `EMLINK`, because bun hard-links from its cache into the project |
| `yarn add lodash@4.17.21` into `/workspace` (Yarn Classic) | 32 s; cache in `/cache/yarn` (`YARN_CACHE_FOLDER`). With the default global folder under `~/.config` `yarn global add` fails (`ENOENT ... chmod`); the image points `YARN_GLOBAL_FOLDER` at `~/.local/lib` |
| `pnpm add lodash@4.17.21` into `/workspace` | 10 s; the store is `/cache/pnpm-store` (`pnpm_config_store_dir`). `npm_config_store_dir` is ignored by pnpm 12 |

**The bucket is versioned, and a lifecycle rule keeps the old versions from piling up.** S3 Files requires
versioning on its bucket (Amazon S3 User Guide,
[*Prerequisites for S3 Files*](https://docs.aws.amazon.com/AmazonS3/latest/userguide/s3-files-prereq-policies.html)),
so the bucket cannot be unversioned, and every sync of a changed file adds a version. A deleted file leaves a
delete marker. A home folder with a source tree or a few `mise` installs can reach hundreds of thousands of them.
`setup.sh` therefore puts a lifecycle rule ([`deploy/s3f-lifecycle.json`](deploy/s3f-lifecycle.json)) on the
bucket that expires noncurrent versions after 1 day, removes delete markers once no version is left behind them,
and aborts incomplete multipart uploads after 1 day. Current files are never expired by it. S3 runs the rule
asynchronously, so a version can stay a day or more past its time. The rule is the blueprint's own, on a bucket
that carries `ManagedBy=rex`, and it goes with the bucket at clean up. Putting a rule replaces a bucket's whole
lifecycle configuration, so `setup.sh` stops when the bucket already has rules other than its own. Old versions are not a backup: after a
day, an overwritten or deleted file cannot be restored from the bucket.

`mvn package` (7 s) and `gradle build` (20 s) of a one-dependency project worked with their caches and Gradle's build
directory on local disk. The tools above put no cache directory of their own under `/workspace` (`uv` writes a `CACHEDIR.TAG` file in a venv).

### Python tools

For a Python tool that must survive a pod delete, use pipx or a venv under `/workspace`. Do not use `uv tool install`.

```bash
pipx install cowsay==6.1                 # venv in /workspace/.home/pipx/venvs/cowsay, command in ~/.local/bin
uv venv /workspace/tools/cowsay          # a venv you place yourself (any folder under /workspace)
uv pip install --python /workspace/tools/cowsay/bin/python cowsay==6.1
/workspace/tools/cowsay/bin/cowsay -t hi # run it by its path, or link it into ~/.local/bin
```

Measured on the running pod: `pipx install cowsay==6.1` took 2.1 s, and `uv venv` plus `uv pip install` 0.4 s and 0.6 s, against 10 s
for `python -m venv`, which runs `ensurepip`. A package with many files is slower on S3 Files: `uv pip install pyfiglet==1.0.2` took 12 s.
Neither pipx nor `uv venv` printed `Too many links` or a hard-link warning. After `suspend.sh` and `resume.sh` (a new pod), `cowsay`
from pipx and `pyfiglet` from a venv under `/workspace` both ran, while `~/.local/bin/pyfiglet` from `uv tool install` pointed at nothing.
`pipx` is the image's `/usr/local/bin/pipx`, the release's `pipx.pyz` checked against its SHA-256 at build time. With `PIPX_HOME` set,
pipx would put its logs and its `pipx run` cache under that folder, on S3 Files, so the entrypoint links those two to `/cache/pipx`, unless a folder of that name is already there.
`PIPX_MAN_DIR` stays at its default, `~/.local/share/man`, on local disk.

A venv's `bin/python` is a symbolic link into `/opt/mise/installs/python/<version>/`, a path of the image. After an image that has
another Python version the link points at nothing and the tool's command fails with `required file not found`. Tested by pointing the link at a path that
does not exist:

| Tool | After an image with another Python | Repair | Tested |
|---|---|---|---|
| pipx | `pipx list` reports `invalid interpreter ... To fix, execute: pipx reinstall-all` | `pipx reinstall-all` (1.6 s for one tool) | yes |
| `uv venv` | the commands in the venv fail | `uv venv --clear <folder>`, then `uv pip install` again: `--clear` empties the venv, so keep a requirements file (`uv pip freeze > requirements.txt`) | yes |
Not tested: a real image upgrade (the broken interpreter was simulated, above); pipx's man-page links; a project with tens of thousands of files; `pnpm add -g`; Gradle
with its daemon.

### Installing software

The image is Ubuntu 24.04 LTS (24.04.5 at the pinned digest). When a developer needs something the image does not
have, the choices below go from the one that keeps the most to the one that keeps the least:

1. **Is it there already?** `command -v <tool>` and `mise ls`. The image has Go, Python, Java, Rust, Node.js, bun,
   `gh`, `ripgrep`, `fd`, the Docker CLI, Playwright's Chromium and the coding CLIs.
2. **A package from a language's package manager** (`npm install -g`, `pipx install`, `go install`,
   `cargo install`, `bun add -g`): installed under `~/.local`, kept on S3 Files, no root
   ([What persists](#what-persists-and-what-does-not)).
3. **A tool or runtime version mise knows** (`mise use -g hyperfine@1.19.0`, `mise install go@1.26.0`):
   installed in `/cache/mise-data` (local disk, a Go install took 1 s) and recorded in
   `/workspace/.home/config/mise/config.toml`. The record is on S3 Files and stays after a suspend and resume;
   the installed files do not, so after a resume run `mise install` once, which fetches everything the record lists
   (three tools, 9 s). The files could be kept on S3 Files too (`MISE_DATA_DIR=/workspace/.home/mise`), and that works, but
   S3 Files is slow for many small files: Go 1.26.0 (14,986 files) took 420 s there, Node.js 22.12.0 (4,884 files) 281 s, and a
   single-binary tool (hyperfine) 4 s. The image's own tools stay in `/opt/mise`, read-only to `rex` (root can change them, until the pod is replaced), and mise finds them there
   (`MISE_SHARED_INSTALL_DIRS`), so `mise ls` shows the image's versions marked `(shared)` beside yours. A tool the
   image has is chosen by version in that config: `mise use -g go@1.26.0` makes `go` that version in every shell,
   and removing the line brings the image's back.
4. **A system package** (`sudo apt-get update`, then `sudo apt-get install <package>`; the package lists are gone with
   the pod, so run `update` again after each resume; it took 12 s, and installing `tree` 3.5 s): `rex` may use `sudo`
   without a password, and the pod lets root write the file system. **It is temporary.** The package is on
   the pod's local disk and is gone when the pod is replaced (`stop.sh` then `start.sh`, or `suspend.sh` then
   `resume.sh`). Use it to find out whether the package does what you need, then ask the admin to add it
   to the package list in [`image/Dockerfile`](image/Dockerfile) (and a mise tool to `[tools]` in
   [`image/mise.toml`](image/mise.toml)) for the next image. `rex-pkgs` lists what this pod has that the image
   does not: the apt packages you installed (lost with the pod) and the mise lines you added (kept).
5. **Last resort, a container:** `docker run` talks to the sidecar's Docker daemon, for a tool whose
   dependencies you would rather not install in the pod.

#### What `sudo` is, and what it is not

- **What the pod changed.** The `rex` container used to run with no way to become root: a read-only root file
  system, all capabilities dropped and `allowPrivilegeEscalation: false`. To make `sudo apt install` work it now has
  `allowPrivilegeEscalation: true` (`sudo` is a setuid program, and the kernel flag "no new privileges" stops it:
  `The "no new privileges" flag is set, which prevents sudo from running as root`), a writable root file system
  (`dpkg` writes `/usr`, `/etc` and `/var`), and six capabilities added back. Everything else is unchanged:
  the container still starts as uid 1000 (`runAsNonRoot: true`), and no other capability is added.
- **The six capabilities were measured, not guessed.** In a container with the pod's flags, `sudo apt-get install` of a
  few packages (one with a service user, one that sets a file capability, `man-db` and `iputils-ping`)
  was run with all of them, then with each one left out:

  | Capability | What fails without it |
  |---|---|
  | `SETUID`, `SETGID` | `sudo` itself: `setresuid ... Operation not permitted`, `unable to change to root gid` |
  | `CHOWN` | `dpkg`: `error setting ownership of '/var/cache/man.dpkg-new'`, install exits 100 |
  | `FOWNER` | `dpkg`: `error setting permissions of '/var/cache/man.dpkg-new'`, install exits 100 |
  | `DAC_OVERRIDE` | `apt-get update` fails (`provides only weak security information`): it cannot read its own downloaded lists |
  | `AUDIT_WRITE` | only a warning, `sudo: unable to send audit message`, on every `sudo` command |

  `SETFCAP` and `FSETID` were tried and left out: with `SETFCAP`, `dpkg` writes a file capability on `ping` that the
  container's capability bounding set does not allow, and `ping` stops working (`Operation not permitted` on exec);
  without it `dpkg` prints one warning and `ping` works. The Docker default set also holds `NET_RAW`, `KILL`,
  `SYS_CHROOT`, `MKNOD` and others, which this pod does not add.
- **Why the whole root is writable, not a few folders.** `dpkg` writes under `/usr`, `/etc`, `/var` and `/lib`,
  so a read-only root with `emptyDir` volumes would need `/usr` (1.5 GB in this image) copied into a volume at every start (3.9 s
  to copy into memory in a container; it was not built). That leaves only `/opt` (the image's tools,
  4.1 GB) read-only, which does not stop a root user from changing what runs in their own pod, so the blueprint takes the
  simpler form: the writable layer is the pod's own and is gone with the pod.
- **Why `NOPASSWD: ALL` and not a rule for `apt` only.** A rule that allows only `/usr/bin/apt-get`, `apt` and
  `dpkg` was tried: `sudo sh` is refused, but `sudo apt-get -o APT::Update::Pre-Invoke::="<command>" update` runs
  any command as root, and so does any package's install script. A narrower rule would look like a limit and not be one,
  so the sudoers file is `rex ALL=(ALL:ALL) NOPASSWD: ALL` and the README says it.
- **What this changes about who can do what.** The pod's isolation is the Nitro sandbox
  (`runtimeClassName: isolated-sandbox`): root here is root inside the sandbox's own guest kernel, not on the node.
  What changed is *inside* the pod. Anyone whose key is in `SSH_PUBLIC_KEY_FILE`, and every coding CLI that runs as `rex`,
  can now run `sudo`: they can install packages, change anything on the pod's local disk (including `/opt/rex` and
  the image's tools, for as long as the pod lives) and read and write any file in the pod. They could already do all of that to
  the workspace, the Rex state and the coding CLIs' sessions, as the same user. **A coding CLI can run `sudo` as well,
  without being asked for a password, so approve its shell commands as you would for any command that can change the system.**
- **What did not change.** The pod has no Pod Identity association and no service account token, so root has no
  role from either. Nothing here limits the network, so any other credential source the pod can reach is as open to root as to `rex`. The volume on `/workspace` is an S3 Files access point that fixes the identity at uid and gid 1000, so
  a file written as root there belongs to 1000 (`sudo touch /workspace/rootfile` gave `rex:rex 1000:1000`, measured on the pod).
  The pod's network is as before. The Docker group
  was already equivalent to root inside the sandbox.

#### Where an install goes, and how long it lasts

| What | Where | After `stop.sh`/`start.sh` or `suspend.sh`/`resume.sh` |
|---|---|---|
| `sudo apt-get install` | `/usr`, `/etc`, `/var` of the pod | gone |
| `mise install`, `mise use -g` | the tools in `/cache/mise-data` (local), the list in `/workspace/.home/config/mise/config.toml` | the list is kept; run `mise install` to fetch the tools again |
| `npm -g`, `pipx`, `go install`, `cargo install`, `bun add -g` | `~/.local` on S3 Files | kept |

To see what you added, run `rex-pkgs`. To make it permanent, give the admin the apt names and the mise lines it prints:
they go in `image/Dockerfile`'s package list and `image/mise.toml`, then `./scripts/build-image.sh`, and `suspend.sh` and `resume.sh`
(or `stop.sh` and `start.sh`) bring the pod up on the new image.

### The AI gateway

The coding CLIs do not call Amazon Bedrock themselves. Each one asks the blueprint's AI gateway
for a model by name, at `http://rex-gateway.<NAMESPACE>.svc.cluster.local`, and the gateway calls
Bedrock. The gateway is an [agentgateway](https://agentgateway.dev/) proxy that the shared
agentgateway controller runs for the `Gateway` in
[`charts/rex-platform/templates/gateway.yaml`](charts/rex-platform/templates/gateway.yaml), on the
Kubernetes Gateway API. The controller names its Deployment, Service and service account
`rex-gateway`, after the `Gateway`:

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayParameters
metadata:
  name: {{ include "rex.gateway" . }}
  labels:
    {{- include "rex.labels" $ | nindent 4 }}
spec:
  # Claude Code sends anthropic-beta values that Bedrock rejects with 400; `default` makes the proxy
  # pass on only the ones Bedrock accepts.
  env:
    - name: AGENTGATEWAY_BEDROCK_ANTHROPIC_BETA_HEADERS
      value: "default"
  # The controller's default Service type is LoadBalancer. This gateway is for the pods in the cluster.
  service:
    spec:
      type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: {{ include "rex.gateway" . }}
  labels:
    {{- include "rex.labels" $ | nindent 4 }}
spec:
  gatewayClassName: agentgateway
  infrastructure:
    parametersRef:
      group: agentgateway.dev
      kind: AgentgatewayParameters
      name: {{ include "rex.gateway" . }}
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces:
          from: Same
        kinds:
          - group: agentgateway.dev
            kind: AgentgatewayModel
```

The listener takes `AgentgatewayModel` resources only, which give it the Anthropic Messages API
(`/v1/messages`), the OpenAI Responses API (`/v1/responses`) and `/v1/models` with no route of
their own. Each `AgentgatewayModel` is one name a CLI may send, mapped to one Bedrock model; the
names are in the platform chart's values ([The model name table](#the-model-name-table)).
The gateway serves those names and nothing else: a request for any other name gets a 404 with
the error code `model_not_found`, and nothing reaches Bedrock. `setup.sh` checks that the
gateway's Service is `ClusterIP`.

**Only the gateway has an AWS role.** The gateway's service account `rex-gateway` has an EKS Pod
Identity association with one role, `rex-bedrock`. `setup.sh` writes that role's policy from the
name table, from the objects as the cluster would store them (a server-side dry run of the
model names that `helm template` renders from the platform chart) and before it changes the role. It fills the lists in
[`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json): the US inference profiles
the table maps to, their foundation models only through those profiles (the pattern in the
Amazon Bedrock guide's
[prerequisites for inference profiles](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-prereq.html)),
and `bedrock-mantle:CreateInference` limited by the `bedrock-mantle:Model` condition key to the
GPT models the table maps to. A model that is not in the table is not in the policy.

**The developer's pod has no AWS credentials.** Its service account `rex` has no Pod Identity
association, and the pod does not mount a service account token
(`automountServiceAccountToken: false`), so it has no `/var/run/secrets` and none of the
`AWS_CONTAINER_*` variables through which EKS Pod Identity hands a role's credentials to a pod.
The image has the `aws` command, and the pod gives it no credentials. `setup.sh` stops if `rex` has an association that is not the
blueprint's.

Claude Code, OpenCode, Pi and Oh My Pi send a placeholder key (`ANTHROPIC_AUTH_TOKEN=not-a-key`
for Claude Code and Oh My Pi, the `apiKey` option set to `not-a-key` for OpenCode and Pi); it is
not a secret and gives access to nothing. The gateway removes the `x-api-key` header, because
Bedrock refuses a request that has it beside the gateway's own SigV4 `Authorization` header.

This blueprint adds no network policy, so a pod in the cluster can reach the gateway's Service;
the [network policy](../../isolation/network-policy/README.md) blueprint shows how to let only
the developers' pods reach it.

### The coding CLIs

The entrypoint points each CLI at the gateway on every start, and Rex's resume rules in
[`image/init.lua`](image/init.lua) bring each one back to its conversation after a stop and
start, or a suspend and resume. Codex and OpenCode come back to the most recent conversation in the
folder, so two panes of either one in the same folder can swap conversations; the others come back to
their own session:

| CLI | How it reaches the gateway | How Rex resumes it |
|---|---|---|
| Claude Code | `ANTHROPIC_BASE_URL`, set in the `Sandbox`; the Messages API | Claude Code reports its own session through Rex's hook; the rule trusts it under `/workspace`. |
| Codex | the provider `agentgateway` in `~/.codex/config.toml`; the Responses API; starts on `CODEX_MODEL` | A rule detects Codex and restarts it as `codex resume --last`, the most recent conversation in that folder. |
| OpenCode | the providers `gateway` (Claude names) and `gateway-gpt` (GPT names) in `opencode.json` | A rule restarts it through `image/opencode-resume.sh`, which waits up to 45 s until OpenCode lists a session for the folder, then runs `opencode --continue`, the most recent conversation in that folder. |
| Pi | the providers `gateway` and `gateway-gpt` in its `models.json` | Pi reports its own session; the rule trusts it under `/workspace`. |
| Oh My Pi (`omp`) | the providers `gateway` and `gateway-gpt` in its `models.yml` | Oh My Pi reports `--restore <session file>`; a rule trusts it for a session file in the developer's settings. |
| Kiro CLI | cannot use the gateway (below) | Kiro CLI reports `kiro-cli chat --agent-engine=v3 --resume-id sess_<uuid>`; a rule trusts it under `/workspace`. |

Claude Code, Pi, Oh My Pi and OpenCode start on `DEFAULT_MODEL` (`sonnet`), and the other CLIs'
providers use the short names, so a family that moves to a newer model needs no change in the pod.
A Claude Code, Pi or Oh My Pi pane that was never given a prompt has no session to report, and
comes back as a shell in the same folder.

**Claude Code** runs without the `ANTHROPIC_DEFAULT_*_MODEL` overrides: for `opus`, `sonnet` or
`haiku` it sends its own versioned ID, such as `claude-opus-5-5`, for the main model and for sub
agents, and the table's long names serve those IDs. A new project folder opens straight to Claude Code's prompt, with no
"Do you trust the files in this folder?" question. The pod records Claude Code's trust for
`/workspace` and the git repositories below it when it starts, and the image's `claude` shim
([`image/claude-shim.sh`](image/claude-shim.sh)) records it for the repository that holds the
current folder, right before Claude Code starts.

**Codex** starts on `gpt-5.6-terra` (`CODEX_MODEL`), a name in Codex's own model catalog. The
short GPT names work for its main model and with `codex exec -m`, but Codex checks a sub agent's
model name against its catalog, which has the long GPT names and not the short ones, so name
Codex sub agents by the long names in the table, such as `gpt-5.6-terra`, `gpt-5.6-luna` or
`gpt-6-astra`. Codex picks sub-agent models from its own catalog, which also lists newer models
that the gateway does not map; the gateway answers a request for one of them with 404
`model_not_found`. On its first start Codex offers to move `gpt-5.6-terra` or `gpt-5.6-luna` to a newer
model that the gateway does not serve, and the first Enter typed would accept it, so the pod's
Codex configuration records the offer as seen (`[notice.model_migrations]`). Codex opens
`/workspace` straight to its prompt, but asks "Trust this folder?" in each git repository, and a
record for `/workspace` does not cover the repositories below it. `image/rex-trust.sh` adds a
`[projects."<path>"] trust_level = "trusted"` table to Codex's configuration for `/workspace` and
each repository up to three levels below it at every pod start. A repository you clone later asks
once; Enter accepts.

**Oh My Pi** keeps its runtime state on local disk. Its daemon makes a hard link in its runtime
folder, which S3 Files does not support, so the image sets `XDG_STATE_HOME` to
`/home/rex/.local/state`: the daemon's folder `run/daemon` and Oh My Pi's logs are there. Its
settings and sessions stay in `/workspace/.home/omp/agent` on S3 Files. On its first start Oh My
Pi asks whether to copy Claude Code's settings into its own, and that question would take the
first keys typed into the pane, so the pod answers it: Oh My Pi reads its own settings only.

**Kiro CLI** cannot use the gateway: Kiro CLI 3.12.1 has a model option and no base URL, endpoint
or provider option. It uses the models Kiro serves to a Kiro account. It stays in the image for a
developer who has a Kiro account. Its model access is Kiro's own: its requests go to Kiro, not to
the gateway or to this account's Bedrock, and the blueprint's gateway, model names and IAM role do
not cover it. The blueprint injects no Kiro credential; sign in once from a Rex pane (the sign-in is then saved on the developer's volume and is available inside the pod):

```bash
kiro-cli login --use-device-flow
```

The command prints a code and a `view.awsapps.com` address, and you open the address in any
browser (on your phone, for example) and enter the code, so the pod needs no browser. `kiro-cli
login --help` also offers `--license free` (Builder ID), `--license pro --identity-provider <URL>
--region <REGION>` (IAM Identity Center) and `--social google|github`. Check it with `kiro-cli
whoami`. Kiro CLI keeps the sign-in in the `auth_kv` table of
`~/.local/share/kiro-cli/data.sqlite3`, and the entrypoint links that folder to
`/workspace/.home/kiro-cli` on S3 Files, so the sign-in survives a stop and start; without it the
CLI has no model access. Its conversations are in `~/.kiro/sessions`. Kiro CLI's session locks use
hard links, which S3 Files does not support, so the entrypoint links that folder into the Rex state
on local disk (`/data/kiro-sessions`), which is copied to S3 Files when the pod stops and back when
it starts. Kiro CLI reports `kiro-cli chat --agent-engine=v3 --resume-id sess_<uuid>` for its pane,
and the Rex rule `kiro` restarts that command. Kiro CLI 3.x asks "Trust this workspace?" the first
time it opens a folder, and keeps the answer for that exact folder (a parent or the repository root does
not cover a subfolder), in `~/.kiro/workspace-roots/<hash of the folder path>/permissions.yaml`. That
folder is local to the pod, so the pod records the answer itself: `image/rex-trust.sh` writes it at
every start for `/workspace` and each git repository up to three levels below it, and the `kiro-cli`
shim on PATH writes it for the folder Kiro CLI is started in, when that is under `/workspace`. Kiro CLI
then opens straight to its prompt. A folder outside `/workspace` still asks.

Kiro CLI 3.x asks a developer with saved V2 sessions to choose between V3 and V2 on first launch. `image/rex-kiro-engine.sh` saves
`chat.agentEngine` as `v3` in `~/.kiro/settings/cli.json` at every start, so Kiro CLI opens on V3 without asking;
`kiro-cli --v2` still runs V2 for one session.

### GitHub CLI

`gh` is in the image (a pinned release, installed by mise from its checksummed release). Sign in once from a Rex pane or an SSH login:

```bash
gh auth login --web
```

The command prints a one-time code and `https://github.com/login/device`; open the address in any browser and enter the code, so the pod needs no browser. Check it with `gh auth status`. `gh` keeps the sign-in in `hosts.yml` in `GH_CONFIG_DIR`, which the image sets to `/workspace/.home/config/gh` (the folder `~/.config/gh` links to), on S3 Files. The pod has no keyring, so `gh` writes the token to that file. The sign-in is therefore there after the pod is deleted and started again, in a Rex pane, an SSH login and a restored session alike. The entrypoint makes the folder mode 0700 and `gh` writes the file 0600.

At every start the entrypoint also tells git to ask `gh` for the token of `github.com` and `gist.github.com` (what `gh auth setup-git` does), so HTTPS clones and pushes work after the sign-in. It adds one entry for a host only when no credential helper is set for that host at any level (system or `/workspace/.home/gitconfig`), so a helper of your own, your other helpers and every other setting stay as they are, and it never adds the helper twice. To sign out, run `gh auth logout`. To stop git using `gh`, run `git config --global --unset-all credential.https://github.com.helper` and the same for `credential.https://gist.github.com.helper`; the entries are added again at the next start unless you set a helper of your own for those hosts.

Anyone who can read `/workspace` (one S3 Files access point per developer) can read the token in `hosts.yml`, as with the Kiro CLI sign-in. Authorize a fine-grained token limited to the repositories and permissions you need. To sign in with a token, read it from a file or standard input (`gh auth login --with-token < token.txt`), never from the command line.

### Browser tools for the coding CLIs

Every coding CLI can drive a browser two ways, and the pod sets both up at every start
([`image/rex-browser.sh`](image/rex-browser.sh)):

- **Playwright, headless, from the command line.** The CLI runs `playwright-cli` in its shell tool, as the
  `playwright-cli` skill tells it to ([Playwright skills](#playwright-skills)). The command uses the
  headless Chromium that is already in the image under `/opt/ms-playwright`. The image has no Playwright MCP
  server: a CLI that lists MCP servers shows none for Playwright.
- **[terminal-browser](https://github.com/zenbu-labs/terminal-browser), in a pane.** `terminal-browser open
  <url> --split right` shows a page in a new Rex pane beside the CLI, and `terminal-browser action --
  <command>` clicks, fills and evaluates in it, with a visible mark in the pane while the agent acts.
  It is an Electron app that carries its own Chromium and draws with the kitty graphics protocol. Playwright
  drives Chromium builds, not an Electron app, so the image keeps both browsers: the headless shell
  (about 300 MB) for Playwright and terminal-browser's own (about 330 MB). Its release tarball is pinned
  and checked against its SHA-256 and unpacked under `/opt/terminal-browser`; the installer script is not
  used. It passes frames to the pane through `/dev/shm`, about 15 MiB for each open browser, so the
  chart mounts a 2 GiB in-memory `/dev/shm` (`POD_SHM`) in place of the container's 64 MiB one; that memory counts
  against the pod's. Telemetry is off (`TERMINAL_BROWSER_NO_TELEMETRY=1`). Chromium's own sandbox needs
  unprivileged user namespaces or a root-owned setuid helper, and the pod has neither: the sandbox's
  guest kernel allows no user namespaces, and the image has no setuid sandbox helper (`sudo` does not add one). The image
  sets `ELECTRON_DISABLE_SANDBOX=1`, so terminal-browser's Chromium starts without that inner sandbox,
  as Playwright's does by default. With the inner sandbox off, a page that compromised the browser would
  run as the `rex` user and could read what that user can read: the workspace, the SSH keys and the
  coding CLIs' configuration. The variable is set for every process in the pod, not only the browser.
  The pod's Nitro sandbox keeps a compromised browser off the node, but it does not limit the pod's network,
  so the browser can still reach whatever the pod reaches (see
  [network policy](../../isolation/network-policy/README.md)). Browse only sites you trust, as you trust what the
  agents run.

What each CLI gets:

| CLI | terminal-browser skill | Playwright skills | Where it lives |
|---|---|---|---|
| Claude Code | `skills/terminal-browser` in its config folder | `skills` in its config folder | `/workspace/.home/claude`, kept on S3 Files |
| Codex | `terminal-browser setup` (`~/.agents/skills`) | `~/.agents/skills` | `/workspace/.home/codex` and `/workspace/.home/agents`, kept on S3 Files |
| OpenCode | `terminal-browser setup` (`~/.agents/skills`) | `~/.agents/skills` | `/workspace/.home/config/opencode` and `/workspace/.home/agents`, kept on S3 Files |
| Pi | `terminal-browser setup` (`~/.agents/skills`) | `~/.agents/skills` | `/workspace/.home/pi` and `/workspace/.home/agents`, kept on S3 Files |
| Oh My Pi | `terminal-browser setup` (`~/.agents/skills`) | `~/.agents/skills` | `/workspace/.home/omp/agent` and `/workspace/.home/agents`, kept on S3 Files |
| Kiro CLI | copied to `~/.kiro/skills` | `~/.kiro/skills` | `/workspace/.home/kiro`, kept on S3 Files |

The Rex skill is also copied to Kiro CLI's skills folder, because `rex skill setup` has no Kiro CLI
target. Oh My Pi reads the shared `~/.agents/skills` folder, where the Rex skill already is.

**An earlier image wrote a Playwright MCP entry for each CLI, and this one removes it.** At every start
`rex-browser.sh` deletes an entry named `playwright` from Claude Code's `.claude.json`, OpenCode's
`opencode.json`, Pi's, Oh My Pi's and Kiro CLI's `mcp.json` and Codex's `config.toml`, but only when the entry
is exactly what the earlier image wrote: the same fields, with the command `/opt/rex/pw-mcp`, which no longer
exists. An entry that differs in any field (your own `playwright` server, or one you edited), every other
server and setting, and a file that is not valid JSON are left as they are. In Codex's `config.toml` the three lines are found by text, not by parsing the file, so a file with a NUL byte, or a block inside a multi-line string, is left as it is. The edit goes through a temporary file next to the real file and a rename, so a link into S3 Files stays a link. If you pointed one of your own
servers at `/opt/rex/pw-mcp` with exactly those fields, it is removed too, because it could not start. The
earlier image also turned Oh My Pi's own browser tool off in the overlay the pod writes at every start; the
pod no longer does, so Oh My Pi's own browser tool is on again.

terminal-browser adds no hook to any CLI, so nothing needs approving in Codex. (If `rex skill setup`
is run for Codex, Codex asks for approval of the Rex hook it adds: type `/hooks` in Codex and press
`t`. The hook, in `hooks.json`, and the approval, in `config.toml`, are both kept on S3 Files.)

A browser needs memory. On the default pod size ([Pod size](#pod-size)), with twelve coding-CLI sessions
open, each terminal-browser added about 75 MiB, and five of them brought the pod's working set to about
7 GiB of its 8 GiB. `playwright-cli` starts its own Chromium for each browser session it opens, so close it
(`playwright-cli close`) when the task is done.

#### Playwright skills

The image carries the Playwright command line, `playwright-cli`
([@playwright/cli](https://www.npmjs.com/package/@playwright/cli) 0.1.26, pinned, its npm integrity and the
`playwright-core` it brings checked in the build). A small launcher, `/usr/local/bin/playwright-cli`, passes
the headless shell and headless mode, because the CLI otherwise looks for a Google Chrome the image does not
have.
Two skills from the packages tell a coding CLI how to use it: `playwright-cli` and `playwright-trace`. The
`playwright-component-testing` skill is left out: it scaffolds React and Vue story galleries and needs a project
the pod does not have.

An agent drives the command line one command per tool call, and the commands share a browser session that
stays open between them:

```bash
playwright-cli open http://localhost:8000/login   # starts the browser and prints the page as a snapshot with element refs
playwright-cli fill e3 "ada" ; playwright-cli click e7   # a ref from the snapshot
playwright-cli screenshot --filename=login.png
playwright-cli eval "document.title"
playwright-cli tracing-start                       # then the steps to record
playwright-cli tracing-stop                        # writes .playwright-cli/traces/trace-<time>.trace, .network and resources
playwright-cli video-start video.webm ; playwright-cli video-stop
playwright-cli close
npx playwright trace open .playwright-cli/traces/trace-<time>.trace   # the playwright-trace skill reads it
npx playwright trace actions                       # then: action, requests, console, errors, snapshot
```

The skill's own pages (`references/tracing.md`, `video-recording.md`, `session-management.md`) give the full
set of commands; the agent reads them on demand.

The `playwright-trace` skill speaks of `.zip` traces, but `playwright-cli` writes `.trace` files, and `npx playwright trace open`
accepts those as they are. The image has no `zip` command, so an agent that wants a zip makes one with Python's `shutil`.

At every start the pod puts both skills in the folders the CLIs read: `skills` in Claude Code's config folder,
`~/.kiro/skills` for Kiro CLI, and the shared `~/.agents/skills` for Codex, OpenCode, Pi and Oh My Pi. All
three are kept on S3 Files. A skill folder the image installed holds a `.rex-image-skill` file with the skill
version and a hash of its files: it is copied again only when the image carries a new version, and only if you
have not changed its files. A folder with the same name and no such file is yours, and the pod never changes
it. To keep your own version of a skill, edit the installed folder or replace it with your own.

```text
$ playwright-cli --version
0.1.26
$ ls ~/.agents/skills
playwright-cli  playwright-trace  rex  terminal-browser
```

#### agent-browser

[agent-browser](https://github.com/vercel-labs/agent-browser) is a second browser command line for the coding
CLIs: a native binary that drives Chromium over the DevTools protocol and answers with a compact accessibility
snapshot whose elements carry refs (`@e2`) the next command can click or fill. The image pins version 0.45.1 and
installs it with npm's install scripts turned off, checking the npm integrity of the package and of the platform
package that holds the binary. Turning the scripts off matters because the package's install script can download
the binary from a GitHub release; here it comes only from the checked package.

The launcher `/usr/local/bin/agent-browser` points it at the image's headless shell, the same browser
`playwright-cli` uses, so you never run `agent-browser install` and the pod downloads no Chrome for Testing. It
also turns off the update check. The `agent-browser` skill goes to the same three folders as the Playwright
skills, with the same rule about your own copy. The skill is a short stub that tells the coding CLI to run
`agent-browser skills get core`, which prints the full guide for the installed version.

The first command starts a background daemon that keeps the browser open between commands. The CLI talks to it
through a Unix socket in `~/.agent-browser`, which is on the pod's local disk. agent-browser's
[README](https://github.com/vercel-labs/agent-browser#how-it-works) says the daemon closes a headless browser
after an hour without commands. The TCP ports a session opens listen on
loopback only.

The launcher starts Chromium with `--no-sandbox`, added to any `AGENT_BROWSER_ARGS` you set, because Chromium's
own sandbox needs unprivileged user namespaces or a setuid helper and the pod has neither. Playwright starts its
Chromium the same way. That removes the isolation between the browser and the rest of the pod: a page that
compromised the browser could use what your user in the pod can, including its files, its network access and
any credentials in it. The Nitro sandbox separates the pod from the node, not the browser from the rest of the pod, and it does not
limit the pod's network, so the browser can reach what the pod reaches (see the
[network policy sample](../../isolation/network-policy/README.md)). Open pages you do not trust in a pod that holds no credentials or files you would mind
losing. agent-browser and `playwright-cli` run side by side, each with its own
browser.

```text
$ agent-browser open http://127.0.0.1:8301/
✓ AB probe
$ agent-browser snapshot -i
- heading "Probe" [level=1, ref=e1]
- textbox "Name" [ref=e2]
- button "Go" [ref=e3]
```

### Web search for the coding CLIs

Out of the box, only two of the six CLIs can search the web, and both send the query to a service outside AWS: Oh My Pi
to a search provider it picks, Kiro CLI to its own service. Claude Code's `WebSearch` is a tool that Anthropic's API runs
on its side, which Amazon Bedrock does not, so in this pod it returns nothing. Codex has its search switched off in the
config the pod writes. OpenCode asks for a search provider and an API key on first use. Pi has no search tool.

With `WEB_SEARCH=on` (the default) the blueprint gives five of them one search that stays inside your account:

```text
coding CLI ──MCP over HTTP──▶ rex-search (agentgateway, ClusterIP) ──SigV4──▶ AgentCore gateway ──▶ Web Search connector
 in the pod                   Pod Identity role: InvokeGateway on one gateway     AWS_IAM inbound
```

- **`rex-search` is a second agentgateway proxy**, apart from the model gateway `rex-gateway`. It is a `Gateway` in
  [`charts/rex-platform/templates/websearch.yaml`](charts/rex-platform/templates/websearch.yaml) with its own service
  account, a `ClusterIP` Service and an `AgentgatewayBackend` that forwards one MCP tool to the AgentCore gateway,
  signing each request with the proxy's own EKS Pod Identity credentials. The pod holds no key and no AWS role, and the
  model role `rex-bedrock` is not changed. Nothing is published outside the cluster.
- **The AgentCore gateway** (`rex-web-search`, MCP, `AWS_IAM` inbound) has one target, the
  [Web Search connector](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/gateway-target-connector-web-search-tool.html).
  Its tool is `web-search___WebSearch`: a `query` of up to 200 characters, `maxResults` from 1 to 25, and optional filters.
  `setup.sh` creates the gateway, its target and both roles, tags each `ManagedBy=rex` and with `EXTRA_TAGS` (see [Tags](#tags)), creates the
  Pod Identity association before the proxy pod starts, and reuses what it finds only when it carries the tag.
- **Two roles, each with one job.** The gateway's service role lets AgentCore call the search tool
  ([`deploy/websearch-gateway-policy.json`](deploy/websearch-gateway-policy.json); its trust policy,
  [`deploy/websearch-gateway-trust.json`](deploy/websearch-gateway-trust.json), names this account and its gateways).
  The proxy's role may invoke the one gateway and nothing else
  ([`deploy/websearch-proxy-policy.json`](deploy/websearch-proxy-policy.json)):

  ```json
  {"Effect": "Allow", "Action": "bedrock-agentcore:InvokeGateway",
   "Resource": "arn:aws:bedrock-agentcore:<AWS_REGION>:<ACCOUNT_ID>:gateway/<GATEWAY_ID>"}
  ```

  The gateway role holds `bedrock-agentcore:InvokeGateway` on the account's gateways in the Region and
  `bedrock-agentcore:InvokeWebSearch` on `arn:aws:bedrock-agentcore:<AWS_REGION>:aws:tool/web-search.v1`. Without
  `InvokeWebSearch` the target is created and lists its tool, and only a call fails.

What each CLI gets, written by [`image/rex-websearch.sh`](image/rex-websearch.sh) at every start. An entry the pod wrote is
replaced only while it still points at a `rex-search` address, so a `websearch` entry of your own, a file that is not
valid JSON, and a skill you edited stay as they are:

| CLI | Route | Its own search |
|---|---|---|
| Claude Code | an MCP server `websearch` in `.claude.json` (user scope) | `WebSearch` is denied in `settings.json`, so the model does not reach for a tool that returns nothing |
| Codex | `[mcp_servers.websearch]` in `config.toml`, between two marker lines | `web_search = false` stays |
| OpenCode | a remote MCP server `websearch` in `opencode.json` | `"websearch": false`, so the tool that needs a provider key is not offered (a value you set stays) |
| Oh My Pi | an MCP server `websearch` in its user-level `agent/mcp.json` | turned off in the pod's overlay, because it prefers its own search when both are on. It lists an MCP tool as a shell command, `mcp__websearch_web_search_websearch`, which it runs with `bash` |
| Pi | no MCP client: the `web-search` skill and the `web-search "<query>"` command | none |
| Kiro CLI | none | keeps its own `web_search`. It loads an MCP server, but its model did not offer the tool when both were present |

The MCP tool costs about 400 tokens of every turn's context (an estimate, not a measurement); the Pi skill costs its
description only.

**Headless Claude Code needs the tool allowed.** In a terminal, Claude Code asks before it uses the `websearch` MCP
tool. `claude -p` has nobody to ask, so it answers that the search "needs permission" and does not search. Allow the
tool in the command, after the prompt:

```bash
claude -p "Use the websearch MCP tool to find the latest stable Kubernetes release and answer in one line." --allowedTools "mcp__websearch"
```

Pi searches without a flag.

**Search results are text from the internet.** They go into the model's context like any web page, so a page can carry
instructions meant for the model. The tool only returns snippets with their URLs and fetches nothing itself; the skill
and the CLIs' answers should name the URL of what they rely on.

**Who can call it.** `rex-search` has no client authentication: any pod that can reach the Service can run a search on
your account. This blueprint ships no network policy; to limit which pods reach it, see the
[network policy sample](../../isolation/network-policy/README.md). The default quota is 10 requests per second per
Region for the account.

**What it costs.** Per the [AgentCore pricing page](https://aws.amazon.com/bedrock/agentcore/pricing/), the first 5,000
Web Search queries a month are free and later ones are $7.00 per 1,000, plus the gateway's tool-call charge. This blueprint
has not measured a bill; an agent that loops can use queries fast.

**Region.** The Web Search connector is available in `us-west-2`, `eu-central-1` and `ap-southeast-1`. In another Region
`setup.sh` stops and tells you to set `WEB_SEARCH=off`, which creates nothing and writes no entries. Changing a running
install to `off` removes the proxy at the next `setup.sh`, and the entries at the next pod start. The AgentCore gateway
and roles stay until the last install's `clean.sh` run with `WEB_SEARCH=on` (see Clean up).

```text
$ web-search "kubernetes-sigs gateway-api latest release" 1
- Releases · kubernetes-sigs/gateway-api
  https://github.com/kubernetes-sigs/gateway-api/releases
  [List Releases · kubernetes-sigs/gateway-api] davidjumani released this 29 Oct 18:19 - Immutable release. ...
```

### The Sandbox lifecycle

A developer's pod can be stopped, or suspended, and brought back. Both keep the workspace and
the Rex state, and on both ways down and up the pod does the same: Rex saves its sessions on
SIGTERM, and the new pod restores them before Rex starts. They differ in what happens to the
`Sandbox`:

| | `stop.sh` / `start.sh` | `suspend.sh` / `resume.sh` |
|---|---|---|
| Helm | `helm uninstall <developer> --wait`, then `helm upgrade --install --create-namespace --namespace <NAMESPACE> <developer> charts/rex-developer --wait` | `helm upgrade <developer> --set suspended=true`, then `false` |
| The `Sandbox` | deleted, then created again | kept; the chart sets its `spec.operatingMode` to `Suspended` and back to `Running` |
| The workspace volume and claim | the objects are deleted and created again; the files on S3 Files stay (`Retain`) | kept, `Bound` |
| The pod | deleted, then created | deleted by the agent-sandbox controller, then created again from the `Sandbox` |
| A change to `.env` or the image | applies at `start.sh` | applies at `resume.sh`: the upgrade changes the `Sandbox`, and the new pod is made from it |
| Use it for | a stop with no plan to come back soon | a schedule, such as nights and weekends |

The developer's values go in `tmp/rex/values-<DEVELOPER>.json` (written by the scripts from `.env`
and the state file), so every `helm` call gets the same values. Suspend and resume call
`helm upgrade` without `--wait`, because a suspended `Sandbox` reports `Ready` false and Helm would
wait until its timeout; the scripts wait for the pod themselves. They also pass
`--force-conflicts`, so a `Sandbox` an older version of this blueprint patched with `kubectl`
is taken over by Helm. Nothing but Helm writes `operatingMode`.

The volume is a static `PersistentVolume` in the developer's release, with `Retain` and a
`claimRef` that names only the claim and the namespace. `helm uninstall` removes the volume object
with the claim, and the next install makes both again; the new claim binds at once and the files
are there, because they live in the developer's S3 Files access point, which the release does not
own. The chart does not keep the volume object with `helm.sh/resource-policy: keep`: a kept volume
stays `Released`, still pointing at the old claim, and the new claim never binds.

`spec.operatingMode` is a field of agent-sandbox v1.0.10. The four scripts take no input, bound each
wait (five minutes for each wait for the pod to go, fifteen for each wait for it to come back and
be Ready), and exit non-zero when the change does not happen in time. Run a second time, each one changes nothing:
`stop.sh` says the release is not installed, `start.sh` says the release exists, and `suspend.sh` and
`resume.sh` say the `Sandbox` is already suspended or already running. A release whose install
failed or never finished (for example an image that cannot start, past the 15-minute wait) is not
reported as started: `start.sh` stops and says to run `stop.sh`, then `start.sh`.
`connect.sh` and `expose.sh` stop while the `Sandbox` is suspended, since there is no pod to reach.

While the pod is stopped or suspended, its compute is not billed. These still are:

- the S3 Files file system and the S3 bucket under it;
- the image in Amazon ECR;
- the gateway's proxy pod (on a node that also runs other pods, it keeps a share of that node);
- if `expose.sh` ran, the Network Load Balancer, which has no healthy target while there is no pod.

*Figure 2: The developer's pod is stopped or suspended. No developer pod runs; the workspace and
the saved Rex state are on S3 Files. (After `stop.sh` the volume object is removed with the release
and made again by `start.sh`; the files stay.)*

![Inside the Amazon EKS cluster no developer pod runs; the AI gateway is still there. A note says stop.sh deleted the Sandbox, or suspend.sh suspended it, and that on SIGTERM Rex saved its sessions and the pod copied its state to .rex-data in the workspace on S3 Files. The persistent volume is kept with the Retain policy and points, as a static volume, at Amazon S3 Files, which holds the workspace and the saved state.](images/rex-stopped.png)

*Figure 3: The pod started again. A new pod on the same volume restores the Rex state before Rex
starts, and Rex resumes the coding CLIs in their panes.*

![The same layout as Figure 1, in a new Nitro sandbox pod on the same volume. Step 1: the saved state is restored from the workspace on S3 Files into the Rex state emptyDir at /data. Step 2: the Rex server resumes the coding CLIs, which are back in their CLI. The developer connects through ssh and port-forward as before, and the CLIs call the AI gateway, which calls Amazon Bedrock with its Pod Identity role.](images/rex-started-again.png)

## Versions

| Component | Version |
|---|---|
| [Rex server](https://www.superlogical.com/rex/docs/linux/installation) | 1.0.1 stable |
| [mise](https://github.com/jdx/mise) | 2026.12.6 |
| [GitHub CLI](https://github.com/cli/cli) (`gh`) | 2.107.0 |
| [agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) | v1.0.10 (on the cluster, reused as it is) |
| [Amazon EFS CSI driver](https://github.com/kubernetes-sigs/aws-efs-csi-driver) add-on | 3.6.0 (3.5.1 or newer for S3 Files) |
| Docker Engine, sidecar (`docker:dind`) | 29.9.2 |
| Docker CLI and Buildx, in the image | 29.9.2, 0.39.1 |
| Kiro CLI | 3.12.1 |
| [terminal-browser](https://github.com/zenbu-labs/terminal-browser) | 0.19.0 |
| [@playwright/cli](https://www.npmjs.com/package/@playwright/cli) | 0.1.26 |
| [agent-browser](https://github.com/vercel-labs/agent-browser) | 0.45.1 |
| [Gateway API](https://gateway-api.sigs.k8s.io/) CRDs | v1.7.0 (on the cluster, reused as it is) |
| [agentgateway](https://agentgateway.dev/) CRDs and controller | v1.8.1 (on the cluster, reused as it is) |
| Base image | `ubuntu:24.04` (24.04.5), pinned by digest, from the ECR Public mirror |

The languages, build tools and coding CLIs are in [`image/mise.toml`](image/mise.toml); here is an excerpt of its `[tools]` table (the full file also pins `gh`):

```toml
[tools]
# Languages and build tools
go = "1.27.5"
python = "3.15.3"
uv = "0.13.13"
java = "corretto-25.0.5.1.2"
maven = "3.10.2"
gradle = "9.9.3"
rust = { version = "1.100.1", profile = "minimal" }   # rustc, cargo and the standard library
node = "26.15.0"
bun = "1.4.5"   # the Dockerfile checks the binary's SHA-256
pnpm = "12.29.0"   # checked by mise against GitHub's artifact attestation
"npm:yarn" = "1.22.22"   # Yarn Classic, from the npm registry at an exact version

# Coding CLIs, as native binaries (checked by mise's aqua backend)
claude = "2.1.341"
codex = "0.175.0"
opencode = "2.5.1"
pi = "1.9.0"
"github:can1357/oh-my-pi" = "19.7.0"   # Oh My Pi (omp); the Dockerfile checks the binary's SHA-256

# Playwright, for headless Chromium (the browser is installed by the image build)
"npm:playwright" = "1.65.2"

# Search tools the coding CLIs call
ripgrep = "16.0.0"
fd = "10.5.2"

# AWS and EKS IaC tools: Kubernetes, GitOps, AWS, Terraform and CloudFormation (x86_64 only, for now)
kubectl = "1.38.0"
helm = "4.3.3"
kustomize = "5.8.3"
kubectx = "0.11.0"
kubens = "0.11.0"
kubelogin = "1.36.5"   # int128/kubelogin, the OIDC plugin (kubectl oidc-login)
k9s = "0.60.0"
kubebuilder = "4.16.0"
argocd = "3.6.7"
flux2 = "2.10.2"
eksctl = "0.234.0"
aws-iam-authenticator = "0.7.25"
"aqua:aws/aws-cli" = "2.44.3"   # AWS CLI v2; the PyPI awscli package is the old v1 line
"aqua:aws/aws-sam-cli" = "1.175.0"
terraform = "1.17.3"   # tfenv is not installed: mise pins terraform
tflint = "0.66.0"
terraform-docs = "0.25.1"
pre-commit = "4.7.0"   # a Python launcher
# PyPI tools at an exact version, installed on the image's Python
"pypi:cfn-lint" = "1.63.0"
"pypi:cloudformation-cli" = "0.2.41"
"pypi:checkov" = "3.4.15"
```

## Files

| File | What it is |
|---|---|
| [`image/Dockerfile`](image/Dockerfile) | The developer's image: mise and every tool in `mise.toml`, Rex, sshd, Kiro CLI, the Docker CLI |
| [`image/mise.toml`](image/mise.toml) | The mise version file: languages, build tools, Claude Code, Codex, OpenCode, Pi, Oh My Pi, Playwright, the AWS and EKS tools |
| [`image/init.lua`](image/init.lua) | Rex's resume rules, which bring each coding CLI back after a stop and start |
| [`image/entrypoint.sh`](image/entrypoint.sh) | Restores the Rex state, points each CLI at the gateway, starts sshd and Rex, and saves the state on SIGTERM |
| [`image/rex-pkgs.sh`](image/rex-pkgs.sh) | `/usr/local/bin/rex-pkgs`: lists the apt packages and mise tools a developer added, to hand to the admin |
| [`image/ready.sh`](image/ready.sh) | The readiness probe: Rex answers and sshd accepts connections |
| [`image/claude-shim.sh`](image/claude-shim.sh), [`image/rex-trust.sh`](image/rex-trust.sh) | Record Claude Code's and Kiro CLI's trust for the folder they start in under `/workspace` before they start, and Codex's and Kiro CLI's for `/workspace` and its repositories at pod start |
| [`image/opencode-resume.sh`](image/opencode-resume.sh) | Run by the OpenCode resume rule: waits until OpenCode lists a session for the folder, then runs `opencode --continue` |
| [`image/rex-browser.sh`](image/rex-browser.sh), [`image/playwright-cli.sh`](image/playwright-cli.sh) | At pod start, remove the Playwright MCP entries an earlier image wrote and add the terminal-browser and Playwright skills to each coding CLI; `playwright-cli` is the command the Playwright skill uses |
| [`image/rex-websearch.sh`](image/rex-websearch.sh), [`image/web-search.sh`](image/web-search.sh), [`image/websearch-skills/`](image/websearch-skills/web-search/skill-body.md) | At pod start, write each coding CLI's web search entry; `web-search` is the command the Pi skill uses |
| [`image/agent-browser.sh`](image/agent-browser.sh) | `/usr/local/bin/agent-browser`: runs the pinned agent-browser binary on the image's headless shell, with its skill guides and no update check |
| [`image/gradle/`](image/gradle/gradle.properties) | The pod's Gradle property and init script, which keep its project cache and build directories under `/cache`; the entrypoint adds them to your kept files |
| [`charts/rex-platform/`](charts/rex-platform/values.yaml) | Once per namespace: the AI gateway (`templates/gateway.yaml`), its name table (`values.yaml`, `templates/models.yaml`) and the developers' service account |
| [`charts/rex-developer/`](charts/rex-developer/values.yaml) | Once per developer: the `Sandbox`, the static S3 Files volume and its claim, the `authorized_keys` ConfigMap, the `ClusterIP` SSH Service, and the optional NLB Service |
| [`charts/rex-developer/values.schema.json`](charts/rex-developer/values.schema.json) | What a developer's values may be: the name, the keys, `suspended`, the disk sizes, `expose` |
| [`deploy/storage-class.yaml`](deploy/storage-class.yaml) | The blueprint's own EBS `StorageClass` for the pod's two volumes, created by `setup.sh` only when no default class fits |
| `deploy/websearch-*.json` | The web search roles: the AgentCore gateway's trust and policy, and the search proxy's policy |
| [`scripts/websearch.sh`](scripts/websearch.sh) | Creates and removes the AgentCore gateway, its Web Search target, both roles and the proxy's Pod Identity association |
| [`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json) | What the gateway's role may do |
| [`deploy/external-dns-policy.json`](deploy/external-dns-policy.json), [`deploy/external-dns-config.json`](deploy/external-dns-config.json) | Optional: the ExternalDNS role's policy, scoped to one hosted zone, and the add-on's configuration |
| [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) | An ordinary pod on the same node, for the comparison in Step 3 |
| [`deploy/namespace.yaml`](deploy/namespace.yaml), [`deploy/pod-identity-trust.json`](deploy/pod-identity-trust.json) | The namespace, and the trust policy of the gateway's role and of the ExternalDNS role |
| `deploy/s3f-*.json` | The bucket, file system and synchronization policies for S3 Files, and the bucket's lifecycle rule (`s3f-lifecycle.json`) |
| [`scripts/setup.sh`](scripts/setup.sh) | Creates the AWS side, installs `rex-platform` and starts the developer |
| [`scripts/build-image.sh`](scripts/build-image.sh) | Builds the image from `image/` and pushes it to ECR |
| [`scripts/stop.sh`](scripts/stop.sh), [`scripts/start.sh`](scripts/start.sh) | `helm uninstall` and `helm upgrade --install` of the developer's release |
| [`scripts/suspend.sh`](scripts/suspend.sh), [`scripts/resume.sh`](scripts/resume.sh) | `helm upgrade` with `suspended=true` or `false`, for a schedule |
| [`scripts/connect.sh`](scripts/connect.sh) | `kubectl port-forward` to sshd on `127.0.0.1` |
| [`scripts/expose.sh`](scripts/expose.sh), [`scripts/unexpose.sh`](scripts/unexpose.sh), [`scripts/external-dns.sh`](scripts/external-dns.sh) | Optional: set and unset `expose` on the release, and the ExternalDNS checks |
| [`scripts/clean.sh`](scripts/clean.sh) | Removes everything the blueprint created |
| [`scripts/check-chart-constants.sh`](scripts/check-chart-constants.sh) | No cluster, run by hand before a change goes in: fails when the old user name is used, when the chart's home directory and the image's `HOME` differ or the rendered Sandbox does not mount it, or when the scripts, `deploy/`, `image/` or the charts spell `/home/...` a second time, when the `CARGO_HOME` that `mise env` exports is not a writable folder (`MISE_CARGO_HOME`, the rustup proxies linked into it), or when `podAnnotations` and `expose.annotations` do not merge over the defaults (each with mutants) |
| [`rex-state-on-s3-files.md`](rex-state-on-s3-files.md) | Why Rex's state is copied rather than kept on S3 Files |

## Configuration

### `.env`

Every value has a default; copy [`.env.example`](.env.example) to `.env` to change one.

| Variable | Default | What it sets |
|---|---|---|
| `CLUSTER_NAME`, `AWS_REGION` | `sandbox-demo`, `us-west-2` | The cluster, as on the home page |
| `NAMESPACE` | `rex` | The blueprint's namespace: the developers' releases and the gateway |
| `DEVELOPER` | `dev1` | The developer's name, and the name of their Helm release: the `Sandbox` is `rex-<DEVELOPER>`. Lower case letters, digits and dashes, starting with a letter, 22 characters at most; not `rex-platform` or `gateway`, and not ending in `-ssh`, `-ssh-public` or `-ssh-keys`. |
| `SSH_PUBLIC_KEY_FILE` | `~/.ssh/id_ed25519.pub` | The public keys that may log in, one per line; the private keys stay on your devices |
| `POD_CPU`, `POD_MEMORY` | `2`, `8Gi` | The pod's size ([Pod size](#pod-size)) |
| `POD_SHM` | `2Gi` | The pod's in-memory `/dev/shm`, whole `Mi` or `Gi`, at most half of `POD_MEMORY` ([Pod size](#pod-size)) |
| `POD_DISK`, `POD_CACHE_DISK`, `POD_DOCKER_DISK` | `10Gi`, `20Gi`, `40Gi` | The pod's disks, whole numbers of `Gi` or `Ti` ([The pod's disks](#the-pods-disks)) |
| `STORAGE_CLASS` | unset | Optional: the EBS `StorageClass` of the two volumes. Unset: the one default class that fits, or the blueprint's own `rex-gp3`, and only one that carries `ManagedBy=rex` and the `EXTRA_TAGS` |
| `EXTRA_TAGS` | `auto-delete=no` | Tags on every AWS resource the blueprint makes, next to the fixed `ManagedBy=rex`: comma-separated `key=value`. Your own list replaces the default; empty means none. See [Tags](#tags) |
| `DEFAULT_MODEL` | `sonnet` | The model Claude Code, Pi, Oh My Pi and OpenCode start on: `opus`, `sonnet` or `haiku` |
| `CODEX_MODEL` | `gpt-5.6-terra` | The model Codex starts on: a GPT name the gateway serves |
| `WEB_SEARCH` | `on` | `on` makes the AgentCore web search and the search proxy ([Web search for the coding CLIs](#web-search-for-the-coding-clis)); `off` makes nothing |
| `AWS_PROFILE`, `KUBE_CONTEXT` | unset | The AWS CLI profile and `kubectl` context the scripts use |
| `SOURCE_RANGES`, `DOMAIN`, `HOSTED_ZONE_ID` | unset | Optional: who may reach the load balancer, and the zone its name goes in ([Optional: an address for Rex for iOS](#optional-an-address-for-rex-for-ios)) |
| `EXTRA_VALUES_FILE` | unset | Optional: your own Helm values file, added before the generated one, so it cannot change what the scripts manage, such as `podAnnotations` or `expose.annotations` ([Network and annotations](#network-and-annotations)). A relative path is from this folder |
| `S3F_BUCKET`, `S3F_ROLE`, `S3F_SG_NAME`, `ROLE_NAME`, `REPOSITORY`, `EDNS_ROLE` | `rex-s3f`, `rex-s3f-sync`, `rex-s3f-nfs`, `rex-bedrock`, `rex`, `rex-external-dns-<CLUSTER_NAME>` | The names of the AWS resources the blueprint creates |

**IAM role names belong to the whole account, not to a cluster.** The blueprint's roles (`ROLE_NAME`,
`S3F_ROLE`, and the two web search roles `rex-web-search-gw` and `rex-web-search-proxy`), its ECR
repository, its S3 bucket (which carries the account and Region) and the AgentCore gateway
`rex-web-search` are shared by every cluster in the account and Region. Run one Rex install per account and
Region. A second cluster's `setup.sh` finds them marked `ManagedBy=rex`, reuses them, and its `clean.sh` then
removes them from under the first. To run Rex on two clusters in one account, give the second its own
`S3F_BUCKET`, `S3F_ROLE`, `S3F_SG_NAME`, `ROLE_NAME` and `REPOSITORY` in `.env`, and set `WEB_SEARCH=off`: the
web search names are fixed. The external-dns role is the exception, since `EDNS_ROLE` already carries the cluster
name. The Amazon EFS CSI driver roles on the home page also carry the cluster name.

`setup.sh` and `start.sh` stop if `DEFAULT_MODEL` is not a Claude name or `CODEX_MODEL` is not a
GPT name that the gateway's table serves. The chart's
[`values.schema.json`](charts/rex-developer/values.schema.json) checks the developer's values
before Helm creates anything: a name that breaks the rule, a line of the key file that is not one
public key (a key with options such as `command="..."` is refused too), and an `expose` block
without its source ranges or domain all stop the install with the field that is wrong. The
values the pod uses go into its `Sandbox`, so a change applies at the next `start.sh`, or at the
next `suspend.sh` and `resume.sh`.

### Pod size

The developer's pod asks for 2 CPU and 8Gi by default (`POD_CPU` and `POD_MEMORY`), with the
memory limit equal to the request. With five CLIs working at once, each building its own project (Go,
Python with pytest, Rust with cargo, Java with Maven, and Node.js with npm), the pod used about 1.7
cores on average and peaked near 4 cores, so at 2 CPU builds that overlap take longer. Its processes
stayed under about 2 GiB of memory with all five. The rest of the default is room for the browsers
([Browser tools](#browser-tools-for-the-coding-clis)) beside the agents, which a 4Gi pod does not leave.
The 8Gi request needs a larger node than a 4Gi one and costs more while the pod runs. A developer who runs one or two CLIs and no
browser can set `POD_MEMORY=4Gi`. A larger JVM or Rust build uses more than the default leaves.

A sandbox is sized when it boots and cannot be resized in place, and the node reserves the pod's
full memory for the sandbox's lightweight VM when it boots, whether the developer uses it or not.
Size the pod for what the developer needs. To raise it, set the values in `.env`, for example:

```bash
POD_CPU=4
POD_MEMORY=12Gi
```

Then restart the pod, which boots a new sandbox at the new size:

```bash
./scripts/suspend.sh
./scripts/resume.sh
```

The workspace and the Rex sessions come back after the restart, as after any suspend and resume.
`stop.sh` and `start.sh` apply it too. A `helm upgrade` on a running pod changes the `Sandbox`
only, and the pod keeps its size until it is made again.

`/dev/shm` is 2Gi by default (`POD_SHM`). Each open terminal-browser keeps about 15 MiB of frames there, and Chromium and
Playwright use it too, so raise it for a developer who keeps many browsers open (`POD_SHM=4Gi`). It is memory: nothing is
reserved until something is written. The size is enforced in the sandbox, so a write past `POD_SHM` fails with
`No space left on device` (unlike the `emptyDir.sizeLimit` on a disk folder, which is not enforced:
[The pod's disks](#the-pods-disks)). What is written counts against `POD_MEMORY`: a full
`/dev/shm` takes that much memory from the processes, so with the default 8Gi a full one leaves 6Gi for everything else.
When the pod runs out of memory the container is OOM-killed, and the files stay in `/dev/shm` until the pod is replaced,
so the restarted container starts with that memory already used; remove the stale frames, or suspend and resume. Every
script therefore refuses a `POD_SHM` above half of `POD_MEMORY`. A pod with `POD_MEMORY` under 4Gi needs a smaller
`POD_SHM` too (`POD_MEMORY=2Gi` alone stops at the 2Gi default). It is fixed when the pod boots, so a change takes the
same `suspend.sh` and `resume.sh` as the CPU and memory.

### The model name table

The `models` list in [`charts/rex-platform/values.yaml`](charts/rex-platform/values.yaml) is the
gateway's name table: [`templates/models.yaml`](charts/rex-platform/templates/models.yaml) makes one
`AgentgatewayModel` for each name a CLI may send, 24 in all. Each family has a short name, which the CLIs' providers
use, and the long names of the model it maps to, which Claude Code sends on its own and Codex
uses for sub agents.
Each long name means exactly one model:

| Names a CLI may send | Bedrock model |
|---|---|
| `opus`, `claude-opus-5-5`, `anthropic.claude-opus-5-5`, `us.anthropic.claude-opus-5-5` | `us.anthropic.claude-opus-5-5` |
| `sonnet`, `claude-sonnet-5-5`, `anthropic.claude-sonnet-5-5`, `us.anthropic.claude-sonnet-5-5` | `us.anthropic.claude-sonnet-5-5` |
| `haiku`, `claude-haiku-5-5`, `anthropic.claude-haiku-5-5`, `us.anthropic.claude-haiku-5-5` | `us.anthropic.claude-haiku-5-5` |
| `terra`, `gpt-5.6-terra`, `openai.gpt-5.6-terra` | `openai.gpt-5.6-terra` |
| `luna`, `gpt-5.6-luna`, `openai.gpt-5.6-luna` | `openai.gpt-5.6-luna` |
| `astra`, `gpt-6-astra`, `openai.gpt-6-astra` | `openai.gpt-6-astra` |
| `gpt-5.4`, `gpt-5.4-2026-03-05`, `openai.gpt-5.4-2026-03-05` | `openai.gpt-5.4-2026-03-05` |

The Claude models are the US cross-Region inference profiles. The GPT models are on Bedrock's
OpenAI-compatible endpoint, Bedrock Mantle; `gpt-5.4` maps to the dated
`openai.gpt-5.4-2026-03-05`. Here are two entries of the list:

```yaml
models:
  - {name: opus, match: "opus", label: short, target: us.anthropic.claude-opus-5-5, mantle: false}
  - {name: terra, match: "terra", label: short, target: openai.gpt-5.6-terra, mantle: true}
```

The template turns each entry into one `AgentgatewayModel`; here is the one for `opus`, as
`helm template -n rex` renders it (like every template here, it sets no namespace; Helm puts the object in the namespace `-n` names):

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayModel
metadata:
  name: opus
  labels:
    app.kubernetes.io/managed-by: Helm
    app.kubernetes.io/part-of: rex
    rex/name: short
spec:
  parentRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: rex-gateway
      sectionName: http
  match:
    model: "opus"
  provider: Bedrock
  bedrock:
    region: us-west-2
    endpointPreference: RuntimeOnly
  policies:
    headers:
      request:
        remove: [x-api-key]
    transformations:
      - field: model
        expression: '"us.anthropic.claude-opus-5-5"'
```

`match.model` is the name the CLI sends, and the transformation replaces it with the Bedrock
model. A GPT entry (`mantle: true`) has `endpointPreference: MantleOnly`, and, because agentgateway
v1.8.1 needs them named, Mantle's host and signing service:

```yaml
  baseURL: https://bedrock-mantle.us-west-2.api.aws
  policies:
    auth:
      aws:
        serviceName: bedrock-mantle
        region: us-west-2
```

**To move a family to a newer model**, point its short name at the newer model in
`charts/rex-platform/values.yaml`, add the newer model's long names, and run `setup.sh`. It
writes the gateway role's policy from the same list, then upgrades the `rex-platform` release,
which removes the names the list no longer has; the developer's pod does not need a restart. When a Claude Code release moves its aliases
to a newer version, that version's long name goes into the table in the same way.

### The toolchain

To change a version, edit [`image/mise.toml`](image/mise.toml), run `./scripts/build-image.sh`
(or `setup.sh`), then `suspend.sh` and `resume.sh`: the pod's image is fixed when the sandbox boots,
and the developer's sessions and workspace carry over to the new one.
[`scripts/build-image.sh`](scripts/build-image.sh) tags the image with a hash of the files in
`image/`, so a changed version is a new tag and the previous image stays in the repository. The
image build installs every tool, so nothing is installed when the pod starts, and it stops if a
tool is missing, if the Oh My Pi or bun binary does not match the release's SHA-256 (mise's `github`
backend does not check a checksum, and its bun backend only compares GitHub's own digest; the Dockerfile's
`OMP_SHA256_*` and `BUN_SHA256_*` arguments hold them), or if
Rex's resume rules in `init.lua` have a mistake.

The Dockerfile puts the steps that change least first (apt, Docker, the user, mise and terminal-browser), then
`mise.toml` and the mise tools, then Playwright and agent-browser, and last Kiro CLI and Rex, and each `ARG` sits right above
the step that reads it. Docker reruns a changed step and every step below it, so a Rex or Kiro CLI bump reruns only those
two steps and the small ones after them, and a `mise.toml` edit does not download terminal-browser again. The mise tools
install in three steps (languages, coding CLIs, the rest), so a failed download repeats one step. The image has no sshd host key:
the package's keys are deleted in the apt step, and the entrypoint makes the pod's own key in the Rex state, which is the only
key sshd uses. Every `curl` download retries up to five times. The Java install has no `jmods` folder and no `src.zip` (about 140 MB),
so `jlink` and source lookup in an IDE do not work, and the `locales` package is not installed because the image uses `LANG=C.UTF-8`.

## Quick start

The scripts read `.env`. The `kubectl` commands below use the default namespace `rex` and the
default developer `dev1`, whose pod is `rex-dev1`; if you changed `NAMESPACE` or `DEVELOPER`,
replace them.

**Step 1: Configure `.env` and run setup.** `setup.sh` checks Helm, the cluster and the shared
installs, creates the namespace and the S3 Files workspace with the developer's access point,
builds and pushes the image, creates the gateway's Bedrock role, installs the `rex-platform`
release (the gateway and its name table) and then calls `start.sh`, which installs the
developer's `rex-developer` release.

```bash
cp .env.example .env    # optional
mkdir -p ../../../tmp/rex
./scripts/setup.sh 2>&1 | tee ../../../tmp/rex/setup.log
```

The last lines show the platform release ready and the pod's first start (abridged; `<NODE>`
stands for the node's name):

```text
  release rex-platform deployed; gateway rex-gateway is Programmed; Service rex-gateway is ClusterIP; 24 model names
...
  pod rex-dev1 Ready 269 s after helm install started, on node <NODE>
[rex-pod 05:03:33] no saved state in /workspace/.rex-data: first start
[rex-pod 05:03:33] machine-id f013e69c4ac943f990388b5481884686, host key SHA256:sL2xuKW5FEpzRnXvB/pANNE9ADVNYpVWWXuFGqZ5x/w
[rex-pod 05:03:35] sshd listening on 2222
[rex-pod 05:03:35] Rex server started (pid 105), 2090 ms after the pod started
```

A first start has no saved Rex state, so the pod makes a machine ID and an SSH host key, then
starts sshd and the Rex server as `rex`. A first start on a new node includes the node's launch
and the pull of the image, about four minutes in all ([Good to know](#good-to-know)). `setup.sh`
run again builds and pushes the image only when its tag is not in ECR yet, upgrades the platform
release, and leaves an installed developer as it is. With Helm 3 first on `PATH` it stops before
it changes anything:

```text
ERROR: Helm v3.17.3 is too old: this blueprint needs Helm 4 or newer (it relies on server-side apply). Install it, then run this again:
  https://helm.sh/docs/intro/install/
```

With a second developer added, as the next paragraph says, the namespace holds one release
for each developer and the platform:

```bash
helm list -n rex
```

```text
NAME        	NAMESPACE	REVISION	UPDATED                                	STATUS  	CHART              	APP VERSION
dev1        	rex      	1       	2026-12-14 13:58:09.313456502 +0000 UTC	deployed	rex-developer-0.1.0	1.0.1
dev2        	rex      	1       	2026-12-14 14:03:56.743442072 +0000 UTC	deployed	rex-developer-0.1.0	1.0.1
rex-platform	rex      	2       	2026-12-14 14:03:40.84905529 +0000 UTC 	deployed	rex-platform-0.1.0 	1.0.1
```

To add a second developer to the same namespace, run `DEVELOPER=dev2 ./scripts/setup.sh` with
that developer's key file in `SSH_PUBLIC_KEY_FILE`: it makes their access point and installs
their release. Each developer has their own volume and files, and `helm uninstall` of one
leaves the other's pod as it is.

**Step 2: Connect from Rex for Mac.** [`scripts/connect.sh`](scripts/connect.sh) forwards a port
on `127.0.0.1` of your Mac to sshd's `ClusterIP` Service. Leave it running, and in Rex for Mac
add the host it prints.

```bash
./scripts/connect.sh
```

```text
In Rex for Mac, add the host ssh://rex@127.0.0.1:2222 (key: the one for <SSH_PUBLIC_KEY_FILE>)
Forwarding from 127.0.0.1:2222 -> 2222
```

`<SSH_PUBLIC_KEY_FILE>` stands for the path the script prints. The host key Rex for Mac sees is
the one the pod printed at its first start, and it stays the same after a stop and start.

**Step 3: Look inside the sandbox.** Put an ordinary pod on the same node and ask both the same
questions. [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) has no runtime class and no
privileges, and it is placed by `nodeName` on the node the developer's pod landed on.

```bash
NODE=$(kubectl get pod rex-dev1 -n rex -o jsonpath='{.spec.nodeName}')
sed -e "s|<NAMESPACE>|rex|g" -e "s|<NODE_NAME>|$NODE|g" deploy/pod-ordinary.yaml | kubectl apply -f -
kubectl wait --for=condition=Ready pod/rex-ordinary-pod -n rex --timeout=5m
for p in rex-dev1:rex rex-ordinary-pod:shell; do
  echo "--- ${p%%:*} ---"
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- uname -rv
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- sh -c 'ls /sys/block | tr "\n" " "; echo'
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- cat /sys/class/dmi/id/product_name
done
kubectl delete pod rex-ordinary-pod -n rex
```

```text
--- rex-dev1 ---
6.18.65 #1 SMP PREEMPT_DYNAMIC Thu Dec 10 02:18:38 UTC 2026
dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc vdd
c6i.enclave
--- rex-ordinary-pod ---
6.18.65 #2 SMP PREEMPT_DYNAMIC Thu Dec 10 02:24:14 UTC 2026
dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 nvme0n1 nvme1n1 zram0
c6i.xlarge
```

The two pods share a node and get different answers. The developer's pod has its own kernel,
built at a different time from the node's, virtio disks (`vda` to `vdd`), and a machine that
reports itself as `c6i.enclave`. The ordinary pod sees the node: its kernel, its NVMe disks and
its instance type, here `c6i.xlarge`.

**Step 4: Ask the coding CLIs.** In a Rex pane, or from your machine through a login shell in
the pod:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace && claude -p "Reply with the single word READY." < /dev/null'
```

```text
READY
```

Each family by its short name, and the other CLIs by a Claude or GPT name:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/proj-new && cd /workspace/proj-new && for m in opus sonnet haiku; do echo "== $m"; claude -p --model $m "Reply with one word: pong" < /dev/null 2>&1 | tail -1; done'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /tmp && echo "== codex"; codex exec --skip-git-repo-check -m gpt-5.6-terra "Reply with one word: pong" < /dev/null 2>&1 | tail -1; echo "== pi"; pi -p --no-session --model gateway/opus "Reply with one word: pong" < /dev/null | tail -1; echo "== opencode"; opencode run -m gateway-gpt/luna "Reply with one word: pong" < /dev/null 2>&1 | tail -1; echo "== omp"; omp -p --model gateway/haiku "Reply with one word: pong" < /dev/null | tail -1'
```

Each one answers `pong`; the first command prints:

```text
== opus
pong
== sonnet
pong
== haiku
pong
```

For `--model opus` Claude Code sends `claude-opus-5-5`, its own ID for the alias, and the gateway
calls `us.anthropic.claude-opus-5-5`. The gateway's log has one line per request, with the name
the CLI sent (`agw.ai.original_model`) and the Bedrock model it called (`gen_ai.request.model`):
`kubectl logs -n rex deploy/rex-gateway`.

**Step 5: Build and run a container from a pane.**

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'docker version --format "client {{.Client.Version}} server {{.Server.Version}}"; docker info --format "storage {{.Driver}} root {{.DockerRootDir}}"'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/t-docker && cd /workspace/t-docker && printf "FROM public.ecr.aws/docker/library/busybox:1.37\nRUN echo built-in-sandbox > /hello\nCMD cat /hello\n" > Dockerfile && docker build -q -t t-docker . && docker run --rm t-docker'
```

Abridged (the image ID that `docker build -q` prints is left out):

```text
client 29.9.2 server 29.9.2
storage overlayfs root /var/lib/docker
built-in-sandbox
```

**Step 6: Stop the pod and start it again.** Start a program in its own Rex session under
`/workspace`, from Rex for Mac or with the command below, and type into its pane. Here it is a
shell; a coding CLI goes the same way, and Rex's resume rules bring it back to its conversation
([The coding CLIs](#the-coding-clis)).

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/app-sh && rex new proof-shell --cwd /workspace/app-sh -- bash'
```

Then stop the pod, and start it again:

```bash
./scripts/stop.sh
./scripts/start.sh
```

Abridged (`<NODE>` stands for the node's name):

```text
release "dev1" uninstalled
  release dev1, its pod and its volume object are gone after 32 s; the files on S3 Files stay
  pod rex-dev1 Ready 26 s after helm install started, on node <NODE>
[rex-pod 05:48:17] restored 11 files (72 KiB) from /workspace/.rex-data
[rex-pod 05:48:17] machine-id f013e69c4ac943f990388b5481884686, host key SHA256:sL2xuKW5FEpzRnXvB/pANNE9ADVNYpVWWXuFGqZ5x/w
```

`helm uninstall` removed the release's objects, the volume object included, and
`helm upgrade --install` made them again; the files came back from S3 Files. The new pod has the same machine ID and SSH
host key as the first one (Step 1), and its Rex server has the same session, with its program started
again in its folder:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'rex ls; rex capture -s proof-shell | grep -v "^$" | tail -4'
```

```text
LABEL        ID
proof-shell  6cbefa
rex@rex-dev1:/workspace/app-sh$
```

The pod was Ready in under half a minute because the node already had the image.

**Step 7: Suspend the pod, and resume it.**

```bash
./scripts/suspend.sh
```

Abridged:

```text
2026-12-14T14:10:46Z Sandbox rex-dev1 set to Suspended
2026-12-14T14:10:51Z pod rex-dev1 is gone after 11 s; Sandbox kept, claim workspace-rex-dev1 Bound, volume rex-rex-dev1 Bound
```

The developer's pod is gone; the `Sandbox`, the claim and the volume stay. To bring it back:

```bash
./scripts/resume.sh
```

Abridged (`<NODE>` stands for the node's name):

```text
2026-12-14T14:11:04Z Sandbox rex-dev1 set to Running
2026-12-14T14:11:29Z pod rex-dev1 is Ready 30 s after the Sandbox was set to Running, on node <NODE>
[rex-pod 14:11:15] restored 7 files (52 KiB) from /workspace/.rex-data
```

`rex ls` lists the same session again.

**To suspend the developer's pod on a schedule**, such as every Friday at 7 PM, and resume it
every Monday at 7 AM, add two lines to the crontab of the machine that runs the scripts
(`crontab -e`). `CRON_TZ` sets the time zone the times are in (cronie and Debian's cron read it;
with another cron, write the times in the machine's own time zone). Cron starts with a short
`PATH` and none of your shell's settings, so the lines set `PATH` to where `aws`, `kubectl` and
`jq` are, and the AWS profile and kube context go in `.env` (`AWS_PROFILE`, `KUBE_CONTEXT`):

```text
CRON_TZ=America/New_York
PATH=/usr/local/bin:/usr/bin:/bin
0 19 * * 5  cd /path/to/sample-eks-nitro-sandbox/examples/integrations/rex && ./scripts/suspend.sh >>../../../tmp/rex/cron.log 2>&1
0 7 * * 1   cd /path/to/sample-eks-nitro-sandbox/examples/integrations/rex && ./scripts/resume.sh >>../../../tmp/rex/cron.log 2>&1
```

The credentials must still be valid when cron runs: a profile that needs an interactive sign-in
fails, and the script exits non-zero with the AWS CLI's message in the log. A Kubernetes
`CronJob` can do the same inside the cluster, but it needs a service account with RBAC to read the
namespace and to upgrade the release; this blueprint does not ship one.

## Rex features in the cloud

Two Rex features need a change in the image, and this blueprint makes it. Three need no change:
they work from a Rex client connected through `connect.sh` (Rex for Mac, or the `rex` CLI on
another machine). The rest are left out, each for the reason in the table.

| Feature | In this blueprint | Why |
|---|---|---|
| [Rex's agent skill](https://www.superlogical.com/rex/docs/automate/agent-skill) for Claude Code, OpenCode and Pi (Codex reads the same `~/.agents/skills`) | set up by the entrypoint on every start | A CLI in the pod can open a pane beside it, read another pane's screen, or start a dev server in a tab. Codex's hook is left out: Codex asks to approve a new hook, and its settings are local, so it would ask in every new pod. |
| [Program resume](https://www.superlogical.com/rex/docs/customize/resume-rules) for Oh My Pi, Codex, OpenCode and Kiro CLI | rules in `image/init.lua` | Each CLI comes back to its conversation after a stop and start, or a suspend and resume ([The coding CLIs](#the-coding-clis)). |
| [`rex open`](https://www.superlogical.com/rex/docs/reference/cli) | no change needed | Rex's documentation: a URL or file opened in the pod opens on the client's machine, so a sign-in page that a CLI opens (such as `kiro-cli login`) opens in the developer's browser. |
| [`rex forward`](https://www.superlogical.com/rex/docs/reference/cli) | no change needed | It reaches a dev server in the pod, such as an app on port 8080, from the client's machine over the same SSH connection, with no second port-forward. Clicking a `localhost` link in a Rex for Mac terminal opens the forward; `rex forward open` opens one from the command line. |
| File transfer: drag and drop, and [`rex cp`](https://www.superlogical.com/rex/docs/reference/cli) | no change needed | A file dropped onto a pane in Rex for Mac, or copied with `rex cp`, goes to the pod over the same connection. A dropped file is not kept (below). A server started with `--no-fs` refuses `rex cp`. |
| `rex forward ssh-agent` | left out | It lets every program in the pod's terminals use the developer's SSH keys while it runs. A developer may choose it for one session; the blueprint does not turn it on. |
| Tailscale (`--tailscale`, `rex tailscale`) | left out | It adds a way into the pod that is outside the blueprint's exposure: a `ClusterIP` Service, and the optional load balancer that admits only `SOURCE_RANGES`. |
| `rex login-server` | left out | It signs people in to the accounts of a shared host; the pod has one account. |
| [Device policy](https://www.superlogical.com/rex/docs/server/device-policy) | left out | Rex 1.0.1, the version this blueprint pins, does not have it. |
| Push notifications to Rex for iOS | left out | Rex's [program status](https://www.superlogical.com/rex/docs/build/program-status) documentation lists them as planned. |
| `--exit-empty` | left out | The server would stop when the last session closes, and the pod's readiness probe asks the Rex server. |

The skill is in `~/.agents/skills/rex` for Codex, OpenCode and Pi, and in
`$CLAUDE_CONFIG_DIR/skills/rex` for Claude Code. Ask a CLI, for example, to "use the rex CLI to
list the sessions on this Rex server".

**A dropped file is not kept.** Rex puts a file dropped onto a pane in its uploads folder,
`/data/rex/uploads/`, on the pod's local disk, readable only by `rex`, and types the file's path
into the shell. The pod neither saves nor restores the uploads folder, so the file is gone when
the pod stops or is suspended. To keep it, move it into the workspace: type `mv `, drop the file onto the pane,
then type ` /workspace/` and press Enter. The line reads like this, with Rex's own folder names
in place of the placeholders:

```bash
mv /data/rex/uploads/<n>/<block>/<id>/notes.txt /workspace/
```


## Optional: an address for Rex for iOS

Rex for iOS cannot use `kubectl port-forward`. `expose.sh` sets `expose` on the developer's
release, which adds one internet-facing Network Load Balancer for SSH, port 22 to the pod's 2222,
that only the addresses in `SOURCE_RANGES` can reach. The load balancer's Service carries the
annotation `external-dns.alpha.kubernetes.io/hostname: <DEVELOPER>.<DOMAIN>`, and
[ExternalDNS](https://kubernetes-sigs.github.io/external-dns/) makes that name in your zone. The
default stays `connect.sh` and a `ClusterIP` Service.

*Figure 4: The optional address. The NLB admits only the source ranges, and ExternalDNS writes
the developer's name in your zone.*

```mermaid
flowchart LR
  ios["Rex for iOS, from an address in SOURCE_RANGES"] -->|"ssh rex@&lt;developer&gt;.&lt;DOMAIN&gt;, port 22"| nlb["Internet-facing NLB"]
  nlb -->|"port 2222"| pod["The developer's pod"]
  edns["ExternalDNS add-on"] -->|"reads the Service annotation"| nlb
  edns -->|"A alias and its TXT ownership record"| zone["Your hosted zone &lt;DOMAIN&gt;"]
```

What you provide:

- **A public hosted zone for a domain you own**, `<DOMAIN>`, with ID `<HOSTED_ZONE_ID>`, and the
  domain delegated to that zone's four name servers at your registrar. A zone that is not
  delegated resolves nowhere.
- **ExternalDNS on the cluster**, as the EKS community add-on `external-dns`. Other workloads may
  share it, so the blueprint installs it only through Step 1, which you run, and reuses an
  existing install unchanged. `expose.sh` checks it and stops when it is missing or set up
  differently, and when ExternalDNS is installed some other way (a Helm chart, for example),
  which this blueprint does not use. `clean.sh` removes only an add-on tagged `ManagedBy=rex`
  that no Service, Ingress or DNSEndpoint uses.

`expose.sh` needs the install to have:

| Setting | Why |
|---|---|
| `policy: sync` | The add-on's default is `upsert-only`, which leaves the record pointing at a deleted load balancer after `unexpose.sh`. |
| `domainFilters` covering `<DOMAIN>` | ExternalDNS considers only those zones. |
| `managedRecordTypes: ["A"]` | The load balancer is IPv4 only. The add-on's default also manages `AAAA` and `CNAME` records. |
| a `txtOwnerId` | ExternalDNS marks the records it owns with it, and `expose.sh` reads it for the name check below. |

**Step 1: Install the add-on, if your cluster does not have it.** First check, since another
workload may have one: `aws eks list-addons --cluster-name <CLUSTER_NAME>` lists `external-dns`
when the add-on is there, and `kubectl get deploy -A -l app.kubernetes.io/name=external-dns`
finds an install that is not the add-on. When the add-on is missing, `expose.sh` stops, points to
this step and exits non-zero. When ExternalDNS is installed some other way, it stops too, prints
that install's `--policy`, `--domain-filter` and `--txt-owner-id`, and exits non-zero: this
blueprint uses only the add-on.

The add-on gets an EKS Pod Identity role that may change records in your one zone and list
zones and records, and nothing else. It is not `AmazonRoute53FullAccess`, the managed policy the
add-on's catalog entry recommends. Here is
[`deploy/external-dns-policy.json`](deploy/external-dns-policy.json):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ChangeRecordsInTheOneHostedZone",
      "Effect": "Allow",
      "Action": "route53:ChangeResourceRecordSets",
      "Resource": "arn:aws:route53:::hostedzone/<HOSTED_ZONE_ID>"
    },
    {
      "Sid": "ReadZonesAndRecords",
      "Effect": "Allow",
      "Action": ["route53:ListHostedZones", "route53:ListResourceRecordSets"],
      "Resource": "*"
    }
  ]
}
```

Fill in your zone, domain and a unique owner ID, then create the role, its association and the
add-on (from this folder, with the values of your `.env`). The block reads `CLUSTER_NAME`,
`DOMAIN` and `HOSTED_ZONE_ID` from the environment, so load `.env` first: `set -a; source .env; set +a`
(a plain `source` sets them without exporting them, and the block runs in a subshell that does not see them).
`EDNS_ROLE` is the role's name, the one `clean.sh` looks for; its default is `rex-external-dns-<CLUSTER_NAME>`.

```bash
set -a; source .env; set +a
```

The block stops at the first failure. It leaves an existing role that lacks the `ManagedBy=rex`
tag, and an existing association, alone. It runs in a subshell, so a stop does not close your
terminal:

```bash
(
set -euo pipefail
EDNS_ROLE="${EDNS_ROLE:-rex-external-dns-$CLUSTER_NAME}"
# The tags of every resource: ManagedBy=rex and your EXTRA_TAGS (auto-delete=no unless you set your own), in the two forms the CLI takes.
EXTRA_TAGS="${EXTRA_TAGS-auto-delete=no}"
MAP_TAGS="ManagedBy=rex${EXTRA_TAGS:+,$EXTRA_TAGS}"
IAM_TAGS="$(printf '%s' "$MAP_TAGS" | tr ',' '\n' | sed 's/^\([^=]*\)=\(.*\)$/Key=\1,Value=\2/')"
mkdir -p ../../../tmp/rex
sed "s|<HOSTED_ZONE_ID>|${HOSTED_ZONE_ID##*/}|" deploy/external-dns-policy.json > ../../../tmp/rex/external-dns-policy.json
sed -e "s|<DOMAIN>|$DOMAIN|" -e "s|<TXT_OWNER_ID>|rex-$CLUSTER_NAME|" deploy/external-dns-config.json > ../../../tmp/rex/external-dns-config.json
if MARK="$(aws iam get-role --role-name "$EDNS_ROLE" --query "Role.Tags[?Key=='ManagedBy'].Value | [0]" --output text 2>/dev/null)"; then
  [ "$MARK" = rex ] || { echo "Role $EDNS_ROLE exists and is not tagged ManagedBy=rex; set EDNS_ROLE to another name." >&2; exit 1; }
else
  aws iam create-role --role-name "$EDNS_ROLE" --assume-role-policy-document file://deploy/pod-identity-trust.json \
    --tags $IAM_TAGS
fi
ASSOC="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" --namespace external-dns \
  --service-account external-dns --query 'associations[0].associationId' --output text)"
[ "$ASSOC" = None ] || { echo "A Pod Identity association already exists for external-dns: $ASSOC." >&2; exit 1; }
aws iam put-role-policy --role-name "$EDNS_ROLE" --policy-name external-dns \
  --policy-document file://../../../tmp/rex/external-dns-policy.json
aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" --namespace external-dns \
  --service-account external-dns --role-arn "arn:aws:iam::$(aws sts get-caller-identity --query Account --output text):role/$EDNS_ROLE" \
  --tags "$MAP_TAGS"
aws eks create-addon --cluster-name "$CLUSTER_NAME" --addon-name external-dns --addon-version v0.24.0-eksbuild.2 \
  --configuration-values file://../../../tmp/rex/external-dns-config.json --tags "$MAP_TAGS"
aws eks wait addon-active --cluster-name "$CLUSTER_NAME" --addon-name external-dns
)
```

[`deploy/external-dns-config.json`](deploy/external-dns-config.json) holds the settings above:

```json
{
  "domainFilters": ["<DOMAIN>"],
  "txtOwnerId": "<TXT_OWNER_ID>",
  "policy": "sync",
  "sources": ["service"],
  "managedRecordTypes": ["A"]
}
```

The `ManagedBy=rex` tag on the add-on, the association and the role is how `clean.sh` knows it
may remove them; it removes none of an install without it.

**Step 2: Expose the developer.** Each `SOURCE_RANGES` entry is an IPv4 CIDR from `/1` to `/32`. A
`/32` is one address, such as your public address. A wider range, such as `<IP>/16` for a provider
whose addresses change often, admits every address in it; that is your choice, and the blueprint
refuses only `0.0.0.0/0`. The load balancer's security group gets one inbound rule for each entry,
on port 22 only. Get your public IPv4 address with `curl -s https://checkip.amazonaws.com`, run from
the network the SSH client will connect from (for a phone, open that URL in its browser, on cellular
or Wi-Fi, whichever it will use), and append `/32`. A phone or laptop address can change between
networks, so rerun `./scripts/expose.sh` with the new address or range when it does; that replaces the old ones.

```bash
SOURCE_RANGES=<IP_1>/32,<IP_2>/32 DOMAIN=<DOMAIN> HOSTED_ZONE_ID=<HOSTED_ZONE_ID> ./scripts/expose.sh
```

The last lines (abridged; your zone and addresses in place of `<DOMAIN>`, `<IP_1>` and `<IP_2>`):

```text
== 3/3 the record, made by ExternalDNS
  records for dev1.<DOMAIN>: a-dev1.<DOMAIN>. TXT, dev1.<DOMAIN>. A
In Rex for iOS (or Rex for Mac), add the host ssh://rex@dev1.<DOMAIN>
The name resolves once the load balancer is active. Only <IP_1>/32,<IP_2>/32 can open a connection to port 22; sshd accepts only the developer's key.
```

ExternalDNS makes two records, the `A` alias and its `TXT` ownership record, `a-dev1.<DOMAIN>`,
which names this install's owner ID; with `managedRecordTypes: ["A"]` there is no `AAAA`. The name
answers once the load balancer is active, about two minutes after the Service is made. Before it
makes anything, `expose.sh` stops, says why and exits non-zero when the add-on is set up
differently (for example with its default `policy: upsert-only`), and when `dev1.<DOMAIN>` already
exists in the zone and its ownership record does not name this install and this Service:
ExternalDNS would skip such a name without a word at its default log level.

**Step 3: Connect.** In Rex for iOS, add the host `expose.sh` prints, with a developer key. From
an address in `SOURCE_RANGES`, a key in the developer's list logs in as `rex` and any other key is
refused; from an address that is not in `SOURCE_RANGES`, the connection does not open.

**Check the path without a client.** Before you open Rex for iOS, three reads show the address is right. The
load balancer's target group lists the pod as `healthy` (`aws elbv2 describe-target-health`, with the target group
of the Service's load balancer). `getent hosts dev1.<DOMAIN>` returns the same addresses as the load balancer's DNS name.
And the pod's log, `kubectl logs -n rex rex-dev1 -c rex`, shows the SSH host key (`SHA256:...`) to compare with the one your client shows on first connect.
None of them opens an SSH session, which needs your key and an address in `SOURCE_RANGES`.

`unexpose.sh` unsets `expose`, waits for the load balancer to go, and checks the zone until
ExternalDNS has removed the records. It needs no key file: the release keeps its other values. It
ends with:

```text
  no record for dev1.<DOMAIN> is left in the zone
```

## Network and annotations

Be aware of what the blueprint limits on the network, and what it leaves open:

- **Inbound: only the optional load balancer is limited.** With `expose.enabled`, `expose.sourceRanges`
  is required, becomes the load balancer's `loadBalancerSourceRanges`, and the schema refuses
  `0.0.0.0/0`. Without it, sshd is a `ClusterIP` Service.
- **Outbound is open.** The pod carries no network annotation and the namespace has no network policy.
  On the live pod, `proxy.golang.org`, `sum.golang.org`, `index.crates.io` and `github.com` answered
  with HTTP 200, and `go install` and `cargo install` both work. That is why they work.
- **No network policy ships with this blueprint.** To restrict where the pod connects, see the
  [network policy](../../isolation/network-policy/README.md) blueprint.

Every annotation the charts set is a values entry that you can add to or change. `podAnnotations`
goes on the developer's pod and `expose.annotations` on the load balancer's Service. Each is merged
over the chart's defaults (`karpenter.sh/do-not-disrupt` on the pod; the `aws-load-balancer-*`
annotations and the `external-dns` hostname on the Service), and the same key in your file replaces
the default. Values must be strings. For example, `~/rex-values.yaml`:

```yaml
podAnnotations:
  sandbox.amazonaws.com/network-isolated: "true"   # a pod with no network at all
expose:
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-name: my-rex-nlb
```

Set `EXTRA_VALUES_FILE=~/rex-values.yaml` in `.env`; `start.sh`, `suspend.sh`, `resume.sh` and
`expose.sh` pass it to Helm before the values they generate, or pass the file with `-f` to your own
`helm upgrade`. A pod with `network-isolated` has no network, so it cannot reach the AI gateway or
the package registries: it is not tested here and is not a setting for a working Rex pod.

*Tested:* a harmless annotation in a values file reached the live pod and the load balancer's
Service. Removing it from the file and running `helm upgrade` took it off both, without
replacing the pod. *Not tested:* `network-isolated` on a Rex pod, changing a load balancer
annotation that the load balancer controller applies to the running load balancer (some replace
it), and outbound ports other than 443.

## Good to know

- **The first start on a new node takes about four minutes.** Auto Mode launches the node, and
  the node pulls the image, which is 5.07 GB unpacked and 2.20 GB compressed. On a node that
  already has it, the pod is Ready in less than half a minute.
- **Caches start empty after each start.** `/cache` is a volume that goes with the pod, so the first build after a
  start downloads its dependencies again. The workspace and each CLI's configuration and history
  are on S3 Files and carry over.
- **A stop that is not graceful loses the Rex changes since the start.** The pod saves the Rex
  state when it gets SIGTERM; see [Limitation: Rex state on S3 Files](#limitation-rex-state-on-s3-files).
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches: package registries and anything else. It has no
  Pod Identity association and no service account token, so the blueprint gives it no AWS role. To restrict where it
  connects, see the [network policy](../../isolation/network-policy/README.md) blueprint.
- **The developer can use `sudo`, and what that installs is temporary.** `sudo apt-get install` writes the pod's own local disk, so
  the package is gone after `stop.sh` and `start.sh` or `suspend.sh` and `resume.sh`; for mise the list of tools (`mise use -g`)
  is kept and `mise install` fetches the tools again.
  See [Installing software](#installing-software) for what the pod gives up to allow it.
- **The Docker daemon is privileged inside the sandbox.** A privileged container in the pod has
  the whole guest: the developer's container, its files and its credentials. It does not reach
  the node.

## Upgrade from the earlier version of this blueprint

The earlier version created its objects with `kubectl` and ran as a different user, with a
different home directory under `/home`. Move each developer like this:

1. **Run the earlier `unexpose.sh` first, for an exposed developer.** Its record in your zone is
   not ExternalDNS's, so nothing removes it later.
2. **Run the earlier `stop.sh`**, which deletes the `Sandbox` and keeps the files on S3 Files.
3. **Pull this version.** The namespace label is now `app.kubernetes.io/part-of=rex` (it was
   `app.kubernetes.io/managed-by=rex`), and the scripts refuse a namespace without it:

   ```bash
   kubectl label namespace rex app.kubernetes.io/part-of=rex
   ```

4. **Remove the earlier objects from the namespace, and run `setup.sh`.** The earlier version
   made the gateway, its model names, the service account, the SSH Service, the key ConfigMap
   and the volume with `kubectl`, and Helm refuses to take over an object it did not make
   (`invalid ownership metadata`). Deleting them leaves the files, which are in the developer's
   access point (`Retain`), and the releases make each object again:

   ```bash
   kubectl -n rex delete agentgatewaymodels,gateways.gateway.networking.k8s.io,agentgatewayparameters,services,configmaps \
     -l app.kubernetes.io/managed-by=rex
   kubectl -n rex delete serviceaccount rex
   kubectl -n rex delete configmap rex-dev1-ssh-keys
   kubectl delete pv rex-rex-dev1
   ./scripts/setup.sh
   ```

   The gateway's proxy pod is made again, so the coding CLIs cannot reach a model for the
   minute or so this takes.

The new pod restores the saved Rex state and the workspace, with the same machine ID and SSH
host key, so Rex for Mac connects without a host key warning; log in as `rex`. The restore copies
files as they are, so a path the earlier image wrote into a file keeps the earlier home
directory. That a saved Rex session with such paths resumes under the new one has not been tried.

Labelling the earlier objects so that Helm adopts them in place also works, but it is not
recommended: the first `helm upgrade --install` stops on conflicts with the earlier `kubectl` field owners
until it is run with `--force-conflicts`, and the `Sandbox` keeps the earlier mount of the home
directory and its `volumeClaimTemplates`. The name rule is also stricter: a developer name must
start with a letter. A developer named, for example, `1dev` needs a new name; with the earlier
`stop.sh` run, set the new `DEVELOPER` and run `setup.sh`, which gives the new name a new access
point (move the files across from a pod that mounts both, or keep the old name's access point).

## Tags

Every AWS resource the blueprint makes carries `ManagedBy=rex`, which is fixed, and the pairs in `EXTRA_TAGS` in `.env`. That is the
IAM roles, the ECR repository, the AgentCore gateway, the Pod Identity associations, the S3 Files bucket, file system, access points
and security group, the optional load balancer, and the pod's two EBS volumes. The default is `EXTRA_TAGS=auto-delete=no`. That
default is a rule of the maintainers' own accounts, not something AWS or this blueprint needs: set your organization's tags
instead, as comma-separated `key=value` pairs, or set `EXTRA_TAGS=` for none.

```bash
EXTRA_TAGS=owner=team-a,cost-center=42
```

`setup.sh` stops on a pair that is not `key=value`, a key that starts with `aws:` or `eks:` (AWS reserves them), `ManagedBy`, or a key
that appears twice, an empty value, or more than 20 pairs (a resource holds 50 tags, and AWS and the driver add some). Keys and values
hold letters, digits and `_ . : / @ + -` only, so no spaces.

**The EBS volumes.** The EBS CSI driver creates them, not the blueprint, so the tags come from the StorageClass: one
`tagSpecification_N` parameter per tag. A StorageClass is used only when it carries `ManagedBy=rex` and every pair of `EXTRA_TAGS`.
A default class that lacks them does not fit, and `setup.sh` creates `rex-gp3` with them instead and says so. A `STORAGE_CLASS`
you name that lacks them stops `setup.sh`, and says which. An existing `rex-gp3` that the blueprint marked but whose tags differ from
`EXTRA_TAGS` also stops it, with the command to delete it: class parameters cannot be edited and the blueprint never changes a class.
The blueprint needs no EC2 permission for this. Two things to know:

- The cluster's IAM role must allow the tags. For tags that do not start with `eks:`, Auto Mode needs the permission described in
  the Amazon EKS User Guide, [*Amazon EKS Auto Mode cluster IAM role*](https://docs.aws.amazon.com/eks/latest/userguide/auto-cluster-iam-role.html)
  (section *Custom AWS tags for EKS Auto resources*). On the test cluster it already did. Without it the expected result is a volume claim that stays `Pending` (not run).
- A pod that started before you changed the tags keeps its volumes' old tags. The next start (`stop.sh`, `start.sh`) makes new volumes
  with the new ones. See [*Create a storage class*](https://docs.aws.amazon.com/eks/latest/userguide/create-storage-class.html) in the same guide.

Resources that exist already keep the tags they were made with: the scripts tag at creation and do not change them later.

## Clean up

The commands use the values in `.env`, or the defaults. `clean.sh` unsets the optional address
for every exposed developer, uninstalls every developer's release and then `rex-platform`, removes
anything left in the namespace with the `app.kubernetes.io/part-of=rex` mark, then the namespace,
any volume of the blueprint left over, the AWS side and the developers' files on S3 Files.

```bash
./scripts/clean.sh
```

It ends with:

```text
Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay.
```

When it could not remove or check something, it says what with a `SKIPPED:` line, ends with
`Clean up is incomplete: see the SKIPPED lines above.` and exits non-zero. A volume that carries
the blueprint's mark and a claim in the namespace but belongs to no release is one of those: it
is reported, not deleted.

**Account-wide resources.** Some names are one per account, not one per namespace: the Bedrock role `rex-bedrock`, the web
search gateway `rex-web-search` and its roles, the ECR repository `rex`, and the S3 Files file system, bucket and role. Every
install in the account shares them, so `clean.sh` for one namespace or developer removes them only when no other install uses
them. It counts another install when a namespace other than yours carries `app.kubernetes.io/part-of=rex`, or when another
namespace has a Pod Identity association for `rex-gateway` or `rex-search`; a lookup that fails counts as in use. Then each of
them gets a `SKIPPED:` line that says what it found, the rest of your install is still removed, and the script exits non-zero.
The last install to be cleaned removes them. It looks at the cluster in `.env` only: another cluster of the same account that
uses these names is not visible to it. With `WEB_SEARCH=off`, `clean.sh` does not touch the web search gateway or roles at
all; to remove an earlier web search of the last install, set `WEB_SEARCH=on` for that run.

`clean.sh` empties the bucket's versions and delete markers, 1000 at a time, until the listing is empty, and then
deletes the bucket. A large bucket takes several minutes: an earlier version of `clean.sh`, which stopped after 25,000 entries a run, took 3 minutes for each run and seven runs for one developer's bucket. If it has not finished after
30 minutes (`S3F_EMPTY_SECONDS`), it prints a `SKIPPED:` line, exits non-zero and leaves the bucket; run `clean.sh` again.

The web search part is removed in order: the gateway's target, then the gateway once it has no target, the proxy's Pod Identity
association, and last the two roles. Each is removed only when it carries `ManagedBy=rex`; one that does not, or a lookup that
fails, is reported as `SKIPPED:` and makes the clean up exit non-zero.

agent-sandbox, the Amazon EFS CSI driver, the Gateway API CRDs and agentgateway stay installed,
because other blueprints share them. To remove agentgateway and the Gateway API CRDs when nothing
else uses them:

```bash
helm uninstall agentgateway -n agentgateway-system
helm uninstall agentgateway-crds -n agentgateway-system
kubectl delete -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
```

`clean.sh` removes the external-dns add-on, its Pod Identity association and its role only when
the add-on carries the `ManagedBy=rex` tag, as the step above creates it, and nothing on the
cluster still uses it: no Service with its hostname annotations, no Ingress (when the add-on reads
them) and no `DNSEndpoint`, and the add-on reads no source other than `service`, `ingress` and
`crd`. Otherwise they stay, and `clean.sh` says so and exits non-zero. It also
says so when an earlier, interrupted clean up removed the add-on and left its association or
role. Removing the add-on removes its CRD `dnsendpoints.externaldns.k8s.io`, and its namespace
`external-dns` can stay behind. When nothing else uses it:

```bash
kubectl delete namespace external-dns
```

If this is the last blueprint you ran, follow the
[hello sandbox](../../getting-started/hello-sandbox/README.md#clean-up) clean up to remove the
cluster.

## Limitation: Rex state on S3 Files

Rex makes one hard link in its state directory, when it first creates `host-id`, and S3 Files
does not support hard links, so a Rex server with its state directory on S3 Files saves no
sessions. This blueprint keeps the live state on a local `emptyDir`, restores it from S3 Files
before Rex starts and saves it back on SIGTERM, so a stop that is not graceful loses what changed
since the pod started. [Rex state on a file system without hard links](rex-state-on-s3-files.md)
explains the behaviour and the change in Rex that would remove the need.
