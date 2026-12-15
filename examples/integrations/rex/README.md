# Run a Rex terminal server for each developer in its own Nitro sandbox

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. This blueprint builds on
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
- Docker with Buildx on the machine that builds the image, and `jq`. The scripts also use the
  AWS CLI and `kubectl` from the home page.
- The agent-sandbox controller, from the
  [warm pool](../../getting-started/warm-pool/README.md) blueprint's step 1.
- The Amazon EFS CSI driver add-on, 3.5.1 or newer, with a Pod Identity association for its
  node service account, as the [S3 Files](../../storage/s3-files/README.md) blueprint sets up.
  Auto Mode does not include it.
- The Kubernetes Gateway API CRDs v1.7.0 and [agentgateway](https://agentgateway.dev/) v1.8.1
  (its CRDs and its controller, in `agentgateway-system`), which give the cluster the
  GatewayClass `agentgateway`. Other blueprints may share them, so this blueprint does not
  install or remove them: `setup.sh` checks for them first, and `clean.sh` leaves them. To
  install them:

  ```bash
  kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
  helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version v1.8.1 --namespace agentgateway-system --create-namespace
  helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version v1.8.1 --namespace agentgateway-system --wait
  ```

- Access in [Amazon Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html),
  in your Region, to the models in the gateway's [name table](#the-model-name-table): Claude
  Opus, Sonnet and Haiku 5.5 through their US inference profiles, and the OpenAI GPT models on
  Bedrock's OpenAI-compatible endpoint (Bedrock Mantle).

A run costs the developer's pod while it runs (2 CPU and 4Gi by default), the gateway's proxy
pod, which keeps running while the developer's pod is stopped or suspended, the S3 bucket's
storage and requests, the image in Amazon ECR, and the Bedrock tokens the CLIs use. The optional
step adds one Network Load Balancer while it exists, and a Route53 hosted zone if it creates one.

## Overview

[Rex](https://www.superlogical.com/rex/docs/what-is-rex) is a terminal multiplexer. Its server
keeps every session, tab, pane and its history, and the Rex apps for Mac and iPhone and the
`rex` CLI attach to it and detach again. This blueprint runs one Rex server per developer in a
Nitro sandbox: a pod with `runtimeClassName: isolated-sandbox`, owned by an agent-sandbox
`Sandbox`. The pod is a full development environment whose languages, build tools and coding
CLIs come from one mise version file, with a Docker daemon of its own.

- **One developer, one sandbox.** Rex, sshd, the developer's shells, the coding CLIs, their
  builds and a privileged Docker daemon run in the pod's own lightweight VM, with its own
  kernel. A container escape from any of them reaches that VM, not the node or another
  developer's pod.
- **Stop the pod, keep the work.** `stop.sh` deletes the `Sandbox`, which removes the pod and
  stops the compute cost. The developer's workspace stays on Amazon S3 Files, and `start.sh`
  brings the same Rex sessions back in a new pod, with each coding CLI back in its pane.
  `suspend.sh` and `resume.sh` do the same on a schedule without deleting the `Sandbox`.
- **The toolchain is one file.** [`image/mise.toml`](image/mise.toml) pins every language and
  build tool, and Claude Code, Codex, OpenCode, Pi and Oh My Pi. The Dockerfile pins the rest:
  Rex, Kiro CLI, the Docker CLI and Buildx. The image is tagged by a hash of the files in `image/`.
- **By default, nothing is published.** sshd is a `ClusterIP` Service, and Rex for Mac reaches it
  through `kubectl port-forward` on `127.0.0.1`. Login is by key only. The optional `expose.sh`
  adds a load balancer for Rex for iOS that only the addresses you name can reach.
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
[`deploy/sandbox.yaml`](deploy/sandbox.yaml). Its pod runs with
`runtimeClassName: isolated-sandbox`, in a lightweight VM with its own kernel, and has two
containers:

- **`rex`**: sshd on port 2222, the Rex server, and the developer's shells and coding CLIs, all
  as the user `rex1` (uid 1000). sshd accepts only the keys in `SSH_PUBLIC_KEY_FILE`, and refuses
  passwords, keyboard-interactive login and `root`.
- **`dind`**: a Docker daemon, privileged inside the sandbox, on a Unix socket in a volume the
  `rex` container shares, with no TCP listener. The developer, in the `docker` group, uses it
  with the ordinary `docker` CLI. Its data root is an `emptyDir`, so images and build cache last
  until the pod stops.

Where the pod keeps what:

| Path | Volume | What is there |
|---|---|---|
| `/workspace` | a static Amazon S3 Files volume (`Retain`) | The developer's projects, and under `/workspace/.home` each CLI's settings and session history. It outlives the pod and the `Sandbox`. |
| `/data` | local `emptyDir` | The live Rex state, the pod's machine ID and SSH host key ([next section](#rex-state-on-local-disk-saved-at-shutdown)). |
| `/home/rex1` (`HOME`) | local `emptyDir` | Generated configuration, with links into `/workspace/.home` for what must persist. |
| `/cache`, `/tmp` | local `emptyDir` | The runtimes' caches and temporary directories: Go, `uv` and pip, Maven, Gradle, Cargo, npm, mise. |

Playwright's browser is installed in the image, under `/opt/ms-playwright`. The cache variables are set in the image and kept for login shells by
`/etc/profile.d/rex-pod.sh`, and Gradle's project cache and build directories go to `/cache` too
([`image/gradle/`](image/gradle/gradle.properties)). Builds then write their downloads and
intermediate files to local disk instead of S3 Files. What stays in a project is its own build
output by design, such as Maven's `target/`, `node_modules/` or a `uv` `.venv`.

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

### The AI gateway

The coding CLIs do not call Amazon Bedrock themselves. Each one asks the blueprint's AI gateway
for a model by name, at `http://rex-gateway.<NAMESPACE>.svc.cluster.local`, and the gateway calls
Bedrock. The gateway is an [agentgateway](https://agentgateway.dev/) proxy that the shared
agentgateway controller runs for the `Gateway` in [`deploy/gateway.yaml`](deploy/gateway.yaml),
on the Kubernetes Gateway API. The controller names its Deployment, Service and service account
`rex-gateway`, after the `Gateway`:

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayParameters
metadata:
  name: rex-gateway
  namespace: <NAMESPACE>
  labels:
    app.kubernetes.io/managed-by: rex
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
  name: rex-gateway   # the generated Deployment, Service and ServiceAccount take this name
  namespace: <NAMESPACE>
  labels:
    app.kubernetes.io/managed-by: rex
spec:
  gatewayClassName: agentgateway
  infrastructure:
    parametersRef:
      group: agentgateway.dev
      kind: AgentgatewayParameters
      name: rex-gateway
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
names are in [`deploy/models.yaml`](deploy/models.yaml) ([The model name table](#the-model-name-table)).
The gateway serves those names and nothing else: a request for any other name gets a 404 with
the error code `model_not_found`, and nothing reaches Bedrock. `setup.sh` checks that the
gateway's Service is `ClusterIP`.

**Only the gateway has an AWS role.** The gateway's service account `rex-gateway` has an EKS Pod
Identity association with one role, `rex-bedrock`. `setup.sh` writes that role's policy from the
name table, from the objects as the cluster would store them (a server-side dry run of
`deploy/models.yaml`) and before it changes the role. It fills the lists in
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
The image has no `aws` command. `setup.sh` stops if `rex` has an association that is not the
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
start, or a suspend and resume:

| CLI | How it reaches the gateway | How Rex resumes it |
|---|---|---|
| Claude Code | `ANTHROPIC_BASE_URL`, set in the `Sandbox`; the Messages API | Claude Code reports its own session through Rex's hook; the rule trusts it under `/workspace`. |
| Codex | the provider `agentgateway` in `~/.codex/config.toml`; the Responses API; starts on `CODEX_MODEL` | A rule detects Codex and restarts it as `codex resume --last`, the most recent conversation in that folder. |
| OpenCode | the providers `gateway` (Claude names) and `gateway-gpt` (GPT names) in `opencode.json` | A rule restarts it as `opencode --continue`. |
| Pi | the providers `gateway` and `gateway-gpt` in its `models.json` | Pi reports its own session; the rule trusts it under `/workspace`. |
| Oh My Pi (`omp`) | the providers `gateway` and `gateway-gpt` in its `models.yml` | Oh My Pi reports `--restore <session file>`; a rule trusts it for a session file in the developer's settings. |
| Kiro CLI | cannot use the gateway (below) | A rule restarts it as `kiro-cli chat --resume`. |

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
Codex configuration records the offer as seen (`[notice.model_migrations]`).

**Oh My Pi** keeps its runtime state on local disk. Its daemon makes a hard link in its runtime
folder, which S3 Files does not support, so the image sets `XDG_STATE_HOME` to
`/home/rex1/.local/state`: the daemon's folder `run/daemon` and Oh My Pi's logs are there. Its
settings and sessions stay in `/workspace/.home/omp/agent` on S3 Files. On its first start Oh My
Pi asks whether to copy Claude Code's settings into its own, and that question would take the
first keys typed into the pane, so the pod answers it: Oh My Pi reads its own settings only.

**Kiro CLI** cannot use the gateway: Kiro CLI 3.10.2 has a model option and no base URL, endpoint
or provider option. It uses the models Kiro serves to a Kiro account. It stays in the image for a
developer who has a Kiro account: its sign-in is kept on S3 Files with the developer's other
settings, and its requests go to Kiro, not to this account's Bedrock. Without that sign-in it has
no model access.

### The Sandbox lifecycle

A developer's pod can be stopped, or suspended, and brought back. Both keep the workspace and
the Rex state, and on both ways down and up the pod does the same: Rex saves its sessions on
SIGTERM, and the new pod restores them before Rex starts. They differ in what happens to the
`Sandbox`:

| | `stop.sh` / `start.sh` | `suspend.sh` / `resume.sh` |
|---|---|---|
| The `Sandbox` | deleted, then created again from `deploy/sandbox.yaml` and the image `setup.sh` recorded | kept; its `spec.operatingMode` changes to `Suspended` and back to `Running` |
| The workspace claim | deleted; the volume is `Released`, then bound again | kept, `Bound` |
| The pod | deleted, then created | deleted by the agent-sandbox controller, then created again with the same spec |
| A change to `.env` or the image | applies at `start.sh` | does not apply: the `Sandbox` keeps its spec |
| Use it for | a change to the pod, or a stop with no plan to come back soon | a schedule, such as nights and weekends |

`spec.operatingMode` is a field of agent-sandbox v1.0.10. The four scripts take no input, bound each
wait (five minutes for each wait for the pod to go, fifteen for each wait for it to come back and
be Ready), and exit non-zero when the change does not happen in time. Run a second time, each one changes nothing:
`stop.sh` reports the `Sandbox` gone, `start.sh` says the `Sandbox` exists, and `suspend.sh` and
`resume.sh` say it is already suspended or already running.
While the `Sandbox` is suspended, `start.sh` says so and points at `resume.sh`, and `connect.sh`
and `expose.sh` stop with the same pointer, since there is no pod to reach.

While the pod is stopped or suspended, its compute is not billed. These still are:

- the S3 Files file system and the S3 bucket under it;
- the image in Amazon ECR;
- the gateway's proxy pod (on a node that also runs other pods, it keeps a share of that node);
- if `expose.sh` ran, the Network Load Balancer, which has no healthy target while there is no pod.

*Figure 2: The developer's pod is stopped or suspended. No developer pod runs; the workspace and
the saved Rex state are on S3 Files, and the volume is kept.*

![Inside the Amazon EKS cluster no developer pod runs; the AI gateway is still there. A note says stop.sh deleted the Sandbox, or suspend.sh suspended it, and that on SIGTERM Rex saved its sessions and the pod copied its state to .rex-data in the workspace on S3 Files. The persistent volume is kept with the Retain policy and points, as a static volume, at Amazon S3 Files, which holds the workspace and the saved state.](images/rex-stopped.png)

*Figure 3: The pod started again. A new pod on the same volume restores the Rex state before Rex
starts, and Rex resumes the coding CLIs in their panes.*

![The same layout as Figure 1, in a new Nitro sandbox pod on the same volume. Step 1: the saved state is restored from the workspace on S3 Files into the Rex state emptyDir at /data. Step 2: the Rex server resumes the coding CLIs, which are back in their CLI. The developer connects through ssh and port-forward as before, and the CLIs call the AI gateway, which calls Amazon Bedrock with its Pod Identity role.](images/rex-started-again.png)

## Versions

| Component | Version |
|---|---|
| [Rex server](https://www.superlogical.com/rex/docs/linux/installation) | 1.0.1 stable |
| [mise](https://github.com/jdx/mise) | 2026.12.6 |
| [agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) | v1.0.10 (on the cluster, reused as it is) |
| [Amazon EFS CSI driver](https://github.com/kubernetes-sigs/aws-efs-csi-driver) add-on | 3.6.0 (3.5.1 or newer for S3 Files) |
| Docker Engine, sidecar (`docker:dind`) | 29.9.2 |
| Docker CLI and Buildx, in the image | 29.9.2, 0.39.1 |
| Kiro CLI | 3.10.2 |
| [Gateway API](https://gateway-api.sigs.k8s.io/) CRDs | v1.7.0 (on the cluster, reused as it is) |
| [agentgateway](https://agentgateway.dev/) CRDs and controller | v1.8.1 (on the cluster, reused as it is) |
| Base image | `debian:bookworm-slim` |

The languages, build tools and coding CLIs are in [`image/mise.toml`](image/mise.toml); here is its `[tools]` table:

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

# Coding CLIs, as native binaries (checked by mise's aqua backend)
claude = "2.1.341"
codex = "0.175.0"
opencode = "2.5.1"
pi = "1.9.0"
"github:can1357/oh-my-pi" = "19.5.0"   # Oh My Pi (omp); the Dockerfile checks the binary's SHA-256

# Playwright, for headless Chromium (the browser is installed by the image build)
"npm:playwright" = "1.65.2"

# Search tools the coding CLIs call
ripgrep = "16.0.0"
fd = "10.5.2"
```

## Files

| File | What it is |
|---|---|
| [`image/Dockerfile`](image/Dockerfile) | The developer's image: mise and every tool in `mise.toml`, Rex, sshd, Kiro CLI, the Docker CLI |
| [`image/mise.toml`](image/mise.toml) | The mise version file: languages, build tools, Claude Code, Codex, OpenCode, Pi, Oh My Pi, Playwright |
| [`image/init.lua`](image/init.lua) | Rex's resume rules, which bring each coding CLI back after a stop and start |
| [`image/entrypoint.sh`](image/entrypoint.sh) | Restores the Rex state, points each CLI at the gateway, starts sshd and Rex, and saves the state on SIGTERM |
| [`image/ready.sh`](image/ready.sh) | The readiness probe: Rex answers and sshd accepts connections |
| [`image/claude-shim.sh`](image/claude-shim.sh), [`image/rex-trust.sh`](image/rex-trust.sh) | Record Claude Code's trust for each project under `/workspace` before it starts |
| [`image/gradle/`](image/gradle/gradle.properties) | Gradle settings that keep its project cache and build directories under `/cache` |
| [`deploy/sandbox.yaml`](deploy/sandbox.yaml) | The developer's `Sandbox`: the pod, the Docker sidecar, the workspace claim |
| [`deploy/workspace-pv.yaml`](deploy/workspace-pv.yaml) | The static S3 Files volume for the workspace (`Retain`) |
| [`deploy/ssh-service.yaml`](deploy/ssh-service.yaml) | The `ClusterIP` Service for sshd |
| [`deploy/ssh-nlb.yaml`](deploy/ssh-nlb.yaml) | Optional: the internet-facing NLB for Rex for iOS |
| [`deploy/gateway.yaml`](deploy/gateway.yaml) | The AI gateway: a `Gateway` of class `agentgateway` and its `ClusterIP` Service |
| [`deploy/models.yaml`](deploy/models.yaml) | The gateway's name table: each model name a CLI may ask for, and the Bedrock model it gets |
| [`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json) | What the gateway's role may do |
| [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) | An ordinary pod on the same node, for the comparison in Step 3 |
| [`deploy/namespace.yaml`](deploy/namespace.yaml), [`deploy/service-account.yaml`](deploy/service-account.yaml), [`deploy/pod-identity-trust.json`](deploy/pod-identity-trust.json) | The namespace, the developer pod's service account (no role) and the gateway role's trust policy |
| `deploy/s3f-*.json` | The bucket, file system and synchronization policies for S3 Files |
| [`scripts/setup.sh`](scripts/setup.sh) | Creates everything and starts the pod |
| [`scripts/build-image.sh`](scripts/build-image.sh) | Builds the image from `image/` and pushes it to ECR |
| [`scripts/stop.sh`](scripts/stop.sh), [`scripts/start.sh`](scripts/start.sh) | Delete and recreate the developer's `Sandbox` |
| [`scripts/suspend.sh`](scripts/suspend.sh), [`scripts/resume.sh`](scripts/resume.sh) | Suspend the developer's `Sandbox` (no pod) and bring its pod back, for a schedule |
| [`scripts/connect.sh`](scripts/connect.sh) | `kubectl port-forward` to sshd on `127.0.0.1` |
| [`scripts/expose.sh`](scripts/expose.sh), [`scripts/unexpose.sh`](scripts/unexpose.sh) | Optional: add and remove the NLB and its Route53 name |
| [`scripts/clean.sh`](scripts/clean.sh) | Removes everything the blueprint created |
| [`rex-state-on-s3-files.md`](rex-state-on-s3-files.md) | Why Rex's state is copied rather than kept on S3 Files |

## Configuration

### `.env`

Every value has a default; copy [`.env.example`](.env.example) to `.env` to change one.

| Variable | Default | What it sets |
|---|---|---|
| `CLUSTER_NAME`, `AWS_REGION` | `sandbox-demo`, `us-west-2` | The cluster, as on the home page |
| `NAMESPACE` | `rex` | The blueprint's namespace: the developer's `Sandbox` and the gateway |
| `DEVELOPER` | `dev1` | The developer's name: the `Sandbox` is `rex-<DEVELOPER>`. Lower case letters, digits and dashes. |
| `SSH_PUBLIC_KEY_FILE` | `~/.ssh/id_ed25519.pub` | The public key that may log in; the private key stays on your Mac |
| `POD_CPU`, `POD_MEMORY` | `2`, `4Gi` | The pod's size ([Pod size](#pod-size)) |
| `DEFAULT_MODEL` | `sonnet` | The model Claude Code, Pi, Oh My Pi and OpenCode start on: `opus`, `sonnet` or `haiku` |
| `CODEX_MODEL` | `gpt-5.6-terra` | The model Codex starts on: a GPT name the gateway serves |
| `AWS_PROFILE`, `KUBE_CONTEXT` | unset | The AWS CLI profile and `kubectl` context the scripts use |
| `SOURCE_RANGES`, `HOSTED_ZONE_NAME`, `CREATE_ZONE` | unset | Optional: who may reach the load balancer, and where its name goes ([Optional: an address for Rex for iOS](#optional-an-address-for-rex-for-ios)) |

`setup.sh` and `start.sh` stop if `DEFAULT_MODEL` is not a Claude name or `CODEX_MODEL` is not a
GPT name that the gateway's table serves. The values the pod uses go into its `Sandbox`, so a
change applies at the next `stop.sh` and `start.sh`; `resume.sh` brings back the pod the
`Sandbox` already describes.

### Pod size

The developer's pod asks for 2 CPU and 4Gi by default (`POD_CPU` and `POD_MEMORY`), with the
memory limit equal to the request. That suits a developer who runs one or two coding CLIs at a
time. With five CLIs working at once, each building its own project (Go, Python with pytest, Rust
with cargo, Java with Maven, and Node.js with npm), the pod used about 1.7 cores on average and
peaked near 4 cores, so at 2 CPU builds that overlap take longer. Its processes stayed under about
2 GiB of memory with all five, so 4Gi leaves headroom; a larger JVM or Rust build uses more.

A sandbox is sized when it boots and cannot be resized in place, and the node reserves the pod's
full memory for the sandbox's lightweight VM when it boots, whether the developer uses it or not.
Size the pod for what the developer needs. To raise it, set the values in `.env`, for example:

```bash
POD_CPU=4
POD_MEMORY=8Gi
```

Then restart the pod, which boots a new sandbox at the new size:

```bash
./scripts/stop.sh
./scripts/start.sh
```

The workspace and the Rex sessions come back after the restart, as after any stop and start.
`resume.sh` does not apply a new size: a suspended `Sandbox` keeps its spec.

### The model name table

[`deploy/models.yaml`](deploy/models.yaml) is the gateway's name table: one `AgentgatewayModel`
for each name a CLI may send, 24 in all. Each family has a short name, which the CLIs' providers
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
`openai.gpt-5.4-2026-03-05`. Here is one entry:

```yaml
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayModel
metadata:
  name: opus
  namespace: <NAMESPACE>
  labels:
    app.kubernetes.io/managed-by: rex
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
    region: <AWS_REGION>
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
model. A GPT entry has `endpointPreference: MantleOnly`, and, because agentgateway v1.8.1 needs
them named, Mantle's host and signing service:

```yaml
  baseURL: https://bedrock-mantle.<AWS_REGION>.api.aws
  policies:
    auth:
      aws:
        serviceName: bedrock-mantle
        region: <AWS_REGION>
```

**To move a family to a newer model**, point its short name at the newer model in
`deploy/models.yaml`, add the newer model's long names, and run `setup.sh`. It applies the table,
removes the names the file no longer has, and writes the gateway role's policy from the same
file; the developer's pod does not need a restart. When a Claude Code release moves its aliases
to a newer version, that version's long name goes into the table in the same way.

### The toolchain

To change a version, edit [`image/mise.toml`](image/mise.toml), run `./scripts/build-image.sh`
(or `setup.sh`), then `stop.sh` and `start.sh`: the pod's image is fixed when the sandbox boots,
and the developer's sessions and workspace carry over to the new one.
[`scripts/build-image.sh`](scripts/build-image.sh) tags the image with a hash of the files in
`image/`, so a changed version is a new tag and the previous image stays in the repository. The
image build installs every tool, so nothing is installed when the pod starts, and it stops if a
tool is missing, if the Oh My Pi binary does not match the release's SHA-256 (mise's `github`
backend does not check a checksum; the Dockerfile's `OMP_SHA256_*` arguments hold it), or if
Rex's resume rules in `init.lua` have a mistake.

## Quick start

The scripts read `.env`. The `kubectl` commands below use the default namespace `rex` and the
default developer `dev1`, whose pod is `rex-dev1`; if you changed `NAMESPACE` or `DEVELOPER`,
replace them.

**Step 1: Configure `.env` and run setup.** `setup.sh` checks the cluster and the shared installs,
creates the S3 Files workspace, builds and pushes the image, creates the AI gateway, its name
table and its Bedrock role, adds sshd's `ClusterIP` Service and starts the developer's pod.

```bash
cp .env.example .env    # optional
mkdir -p ../../../tmp/rex
./scripts/setup.sh 2>&1 | tee ../../../tmp/rex/setup.log
```

The last lines show the gateway ready and the pod's first start (abridged; `<NODE>` stands for
the node's name):

```text
  gateway rex-gateway is Programmed; Service rex-gateway is ClusterIP; 24 model names
...
  pod rex-dev1 Ready 233 s after the Sandbox was created, on node <NODE>
[rex-pod 17:31:57] no saved state in /workspace/.rex-data: first start
[rex-pod 17:31:57] machine-id 4dd184591bbc485db612eead32bc2ef9, host key SHA256:q7+gplgGSGbCYze26GZQq9DT9JN4K1QsdRFwjKR1inU
[rex-pod 17:31:59] sshd listening on 2222
[rex-pod 17:31:59] Rex server started (pid 104), 2139 ms after the pod started
```

A first start has no saved Rex state, so the pod makes a machine ID and an SSH host key, then
starts sshd and the Rex server as `rex1`. A first start on a node includes the pull of the image
([Good to know](#good-to-know)). `setup.sh` run again builds and pushes the image only when
its tag is not in ECR yet, applies the table, and leaves a running pod as it is.

**Step 2: Connect from Rex for Mac.** [`scripts/connect.sh`](scripts/connect.sh) forwards a port
on `127.0.0.1` of your Mac to sshd's `ClusterIP` Service. Leave it running, and in Rex for Mac
add the host it prints.

```bash
./scripts/connect.sh
```

```text
In Rex for Mac, add the host ssh://rex1@127.0.0.1:2222 (key: the one for <SSH_PUBLIC_KEY_FILE>)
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

The two pods share a node and get different answers. The developer's pod has its own kernel,
built at a different time from the node's, virtio disks (`vda` to `vdd`), and a machine that
reports itself as `c6i.enclave`. The ordinary pod sees the node: its kernel, its NVMe disks and
its instance type, such as `c6i.2xlarge`.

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

**Step 6: Stop the pod and start it again.** Start each coding CLI in its own Rex session under
`/workspace`, from Rex for Mac or with the commands below, and give it a prompt in its pane:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'for c in claude pi omp codex opencode; do mkdir -p /workspace/app-$c && rex new agent-$c --cwd /workspace/app-$c -- $c; done'
```

Then stop the pod, and start it again:

```bash
./scripts/stop.sh
./scripts/start.sh
```

Abridged (`<NODE>` stands for the node's name):

```text
  Sandbox rex-dev1 and its pod are gone after 7 s; volume rex-rex-dev1 is Released
...
  pod rex-dev1 Ready 26 s after the Sandbox was created, on node <NODE>
[rex-pod 17:48:14] restored 13 files (112 KiB) from /workspace/.rex-data
```

The new pod has the same machine ID and SSH host key as the first one. Its Rex server restores
the saved sessions and resumes each CLI, and each pane is back in its own conversation. The pod
was Ready in 26 seconds because the node already had the image.

**Step 7: Suspend the pod, and resume it.**

```bash
./scripts/suspend.sh
```

```text
2026-12-11T17:53:43Z Sandbox rex-dev1 set to Suspended
2026-12-11T17:54:03Z pod rex-dev1 is gone after 21 s; Sandbox kept, claim workspace-rex-dev1 Bound, volume rex-rex-dev1 Bound
```

The only pod left in the namespace is the gateway's. To bring the developer's pod back:

```bash
./scripts/resume.sh
```

Abridged (`<NODE>` stands for the node's name):

```text
2026-12-11T17:54:29Z Sandbox rex-dev1 set to Running
2026-12-11T17:54:54Z pod rex-dev1 is Ready 26 s after the Sandbox was set to Running, on node <NODE>
[rex-pod 17:54:41] restored 19 files (140 KiB) from /workspace/.rex-data
```

Each CLI is back in its pane, with the reply it gave before the suspend. Oh My Pi's pane, for
example, the last lines of `rex capture -s agent-omp` (abridged):

```text
 OTTER-omp
 Restored: nothing was left unfinished.
```

`Restored: nothing was left unfinished.` means that Oh My Pi's `--restore` found no turn that its
last process left unfinished.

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
namespace and the volume and to patch the `Sandbox`; this blueprint does not ship one.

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
`/data/rex/uploads/`, on the pod's local disk, readable only by `rex1`, and types the file's path
into the shell. The pod neither saves nor restores the uploads folder, so the file is gone when
the pod stops or is suspended. To keep it, move it into the workspace: type `mv `, drop the file onto the pane,
then type ` /workspace/` and press Enter. The line reads like this, with Rex's own folder names
in place of the placeholders:

```bash
mv /data/rex/uploads/<n>/<block>/<id>/notes.txt /workspace/
```


## Optional: an address for Rex for iOS

Rex for iOS cannot use `kubectl port-forward`. `expose.sh` adds one internet-facing Network
Load Balancer for SSH, port 22 to the pod's 2222, that only the addresses in `SOURCE_RANGES`
can reach, and a Route53 name for it in a hosted zone you already have (`HOSTED_ZONE_NAME`), or
in a new zone it creates for a domain you name (`CREATE_ZONE`). With a new zone, delegate the
domain to the name servers it prints, at your registrar. Each `SOURCE_RANGES` entry is one IPv4
address as a `/32`, such as your public address; the load balancer's security group gets one
inbound rule for each, on port 22 only. Run `expose.sh` again with other addresses to replace
them.

```bash
SOURCE_RANGES=<IP_1>/32,<IP_2>/32,<IP_3>/32 HOSTED_ZONE_NAME=<YOUR_ZONE> ./scripts/expose.sh
```

The last lines (abridged; `<YOUR_ZONE>` and `<IP_1>` to `<IP_3>` replace the zone and the
addresses):

```text
In Rex for iOS (or Rex for Mac), add the host ssh://rex1@rex-dev1.<YOUR_ZONE>
Only <IP_1>/32,<IP_2>/32,<IP_3>/32 can open a connection to port 22; sshd accepts only the developer's key.
```

In Rex for iOS, add the host `expose.sh` prints, with the developer's key. Rex for iOS and Rex
for Mac can be attached to the same Rex server at once, and both see the same sessions. In the
pod, `rex client ls` lists the clients attached (`<MAC_ID>` replaces the label Rex for Mac
chose):

```bash
kubectl exec -n rex rex-dev1 -c rex -- rex client ls
```

```text
LABEL         CLIENT     KIND  PRINCIPAL           AGE     ID
iPhone        Rex 1.0.1  app   uid 1000 over unix  3m ago  888f65
<MAC_ID>      Rex 1.0.0  app   uid 1000 over unix  2m ago  932592
```

`iPhone` is Rex for iOS, which reaches sshd through the load balancer. The other is Rex for Mac,
which reaches it through `connect.sh`'s port-forward. Both log in as `rex1` (uid 1000).

`unexpose.sh` removes the record, the load balancer and a zone `expose.sh` created, and leaves
the pod running.

## Good to know

- **The first start on a node pulls a large image.** The image is 5.07 GB unpacked and 2.20 GB
  compressed. On a node that already has it, the pod is Ready in less than half a minute.
- **Caches start empty after each start.** `/cache` is an `emptyDir`, so the first build after a
  start downloads its dependencies again. The workspace and each CLI's configuration and history
  are on S3 Files and carry over.
- **A stop that is not graceful loses the Rex changes since the start.** The pod saves the Rex
  state when it gets SIGTERM; see [Limitation: Rex state on S3 Files](#limitation-rex-state-on-s3-files).
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches: package registries and anything else. It has no
  AWS credentials, so a call to an AWS API from the pod is not signed. To restrict where it
  connects, see the [network policy](../../isolation/network-policy/README.md) blueprint.
- **The Docker daemon is privileged inside the sandbox.** A privileged container in the pod has
  the whole guest: the developer's container, its files and its credentials. It does not reach
  the node.

## Clean up

The commands use the values in `.env`, or the defaults. `clean.sh` removes the optional load
balancer and record first, then everything `setup.sh` created, the developer's files on S3 Files
included.

```bash
./scripts/clean.sh
```

It ends with:

```text
Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay.
```

agent-sandbox, the Amazon EFS CSI driver, the Gateway API CRDs and agentgateway stay installed,
because other blueprints share them. To remove agentgateway and the Gateway API CRDs when nothing
else uses them:

```bash
helm uninstall agentgateway -n agentgateway-system
helm uninstall agentgateway-crds -n agentgateway-system
kubectl delete -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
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
