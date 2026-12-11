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
  GatewayClass `agentgateway`. Other blueprints may share them, so this blueprint only checks
  them: `setup.sh` stops with these commands when one is missing, and `clean.sh` leaves them.

  ```bash
  kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
  helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version v1.8.1 --namespace agentgateway-system --create-namespace
  helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version v1.8.1 --namespace agentgateway-system --wait
  ```

- Access in [Amazon Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html),
  in your Region, to the models in the gateway's name table (Step 3): Claude Opus, Sonnet and
  Haiku 5.5 through their US inference profiles, and the OpenAI GPT models on Bedrock's
  OpenAI-compatible endpoint (Bedrock Mantle).

A run costs the developer's pod while it runs (4 vCPU and 8 GiB by default), the gateway's proxy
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
  the models in the gateway's name table. Kiro CLI cannot use the gateway (Step 3).

*Figure 1: A developer's Rex server while it runs. The pod holds the live Rex state on local
disk and the workspace on S3 Files.*

![Rex for Mac on the developer's machine connects over SSH, through kubectl port-forward, to sshd on port 2222 in a Nitro sandbox pod inside an Amazon EKS cluster in the AWS Cloud. In the pod, sshd connects to the Rex server, which keeps sessions and panes, runs the coding CLIs in its panes and reads and writes its state on an emptyDir at /data. The coding CLIs call the AI gateway, an agentgateway proxy with a ClusterIP Service inside the cluster and outside the sandbox pod, by model name, and the gateway calls Amazon Bedrock with its Pod Identity role. The workspace is a static volume on Amazon S3 Files, which holds the workspace and the saved Rex state.](images/rex-running.png)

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
| [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) | An ordinary pod on the same node, for the comparison in Step 5 |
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

**Step 1: Configure `.env` and run setup.** Every value has a default; copy
[`.env.example`](.env.example) to `.env` to change one, such as `DEVELOPER` or
`SSH_PUBLIC_KEY_FILE`. Setup checks the cluster and the shared installs, creates the S3 Files
workspace, builds and pushes the image, creates the AI gateway and its Bedrock role, and starts
the pod.

```bash
cp .env.example .env    # optional
mkdir -p ../../../tmp/rex
./scripts/setup.sh 2>&1 | tee ../../../tmp/rex/setup.log
```

<!-- LIVE: setup.sh output from the fresh run (abridged as before: the image build's own lines left out), steps 1/7 to 7/7, with step 1's gateway line and step 5's gateway lines -->
<details><summary>Output (abridged: the image build's own lines are left out)</summary>

```text
TODO: output from the fresh run
```

</details>

<!-- LIVE: the image tag from that run -->
`<TAG>` is the first 12 hex characters of a hash of the files in `image/`; for the files in this
blueprint it is `TODO: tag from the fresh run`. The first start on a node that does not have the
image yet includes the pull. The last lines come from the pod itself: a first start has no saved
Rex state, so it makes a machine ID and an SSH host key, then starts sshd and the Rex server as
uid 1000.

**Step 2: Build the toolchain from one file.** [`image/mise.toml`](image/mise.toml) names one
version of every language and build tool, and of Claude Code, Codex, OpenCode, Pi and Oh My
Pi; the Dockerfile pins Rex, Kiro CLI, the Docker CLI and Buildx. The image build installs all of them, so
nothing is installed when the pod starts, and it stops if any is missing or if Rex's resume rules
have a mistake. [`scripts/build-image.sh`](scripts/build-image.sh) tags the image with a hash of
the files in `image/`, so a changed version is a new tag and the previous image stays in the
repository. Here is the part of [`image/Dockerfile`](image/Dockerfile) that installs the
toolchain and checks the resume rules:

```dockerfile
# Every tool in mise.toml, in the image. The build stops if one is missing afterwards.
COPY mise.toml /etc/mise/config.toml
RUN mkdir -p /cache; \
    mise install; \
    test -z "$(mise ls --missing)" || { mise ls --missing; exit 1; }; \
    mise reshim; mise ls; \
    case "$TARGETARCH" in amd64) s=$OMP_SHA256_AMD64 ;; arm64) s=$OMP_SHA256_ARM64 ;; esac; \
    echo "$s  $(mise which omp)" | sha256sum -c -; omp --version; \
    # omp reports its resume command with the path it finds itself at on PATH. /opt/rex/shims comes
    # first on PATH, so the path is this link, whatever the version: init.lua's rule names it.
    mkdir -p /opt/rex/shims; ln -s "$(mise which omp)" /opt/rex/shims/omp; \
    rm -rf /cache/* /root/.cache
```

Oh My Pi comes from its GitHub release through mise's `github` backend, which does not check a
checksum, so the build checks the binary against the release's SHA-256 (the Dockerfile's
`OMP_SHA256_*` arguments).

```dockerfile
# The Rex configuration, checked here: a rule with a mistake is left out with a warning, so any
# warning stops the build.
COPY init.lua /opt/rex/init.lua
RUN out="$(HOME=/tmp REX_CONFIG=/opt/rex/init.lua rex --autostart=false config check 2>&1)"; echo "$out"; \
    ! grep -qi warning <<<"$out"
```

In the developer's pod, `mise ls` lists what the image holds:

```bash
kubectl exec -n rex rex-dev1 -c rex -- mise ls
```

<!-- LIVE: kubectl exec -n rex rex-dev1 -c rex -- mise ls, from the fresh run (now with github:can1357/oh-my-pi 19.5.0) -->
```text
TODO: output from the fresh run
```

To change a version, edit `mise.toml`, run `./scripts/build-image.sh`, then `stop.sh` and
`start.sh`: the pod's image is fixed when the sandbox boots, and the developer's sessions and
workspace carry over to the new one.

**Step 3: Give the gateway the only AWS role.** The coding CLIs do not call Amazon Bedrock
themselves. Each one asks the blueprint's AI gateway for a model by name, at
`http://rex-gateway.<NAMESPACE>.svc.cluster.local`, and the gateway calls Bedrock. The gateway
is an [agentgateway](https://agentgateway.dev/) proxy that the shared agentgateway controller
runs for the `Gateway` in [`deploy/gateway.yaml`](deploy/gateway.yaml); the controller names its
Deployment, Service and service account `rex-gateway`, after the `Gateway`.
[`deploy/gateway.yaml`](deploy/gateway.yaml), as `setup.sh` applies it:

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
their own. Each `AgentgatewayModel` is one name a CLI may send. The gateway's name table,
[`deploy/models.yaml`](deploy/models.yaml), has a short name for each model family and the long
names of the model it maps to, and each long name means exactly one model:

| Name a CLI sends | Short or long | Bedrock model |
|---|---|---|
| `opus` | short | `us.anthropic.claude-opus-5-5` |
| `claude-opus-5-5`, `anthropic.claude-opus-5-5`, `us.anthropic.claude-opus-5-5` | long | `us.anthropic.claude-opus-5-5` |
| `sonnet` | short | `us.anthropic.claude-sonnet-5-5` |
| `claude-sonnet-5-5`, `anthropic.claude-sonnet-5-5`, `us.anthropic.claude-sonnet-5-5` | long | `us.anthropic.claude-sonnet-5-5` |
| `haiku` | short | `us.anthropic.claude-haiku-5-5` |
| `claude-haiku-5-5`, `anthropic.claude-haiku-5-5`, `us.anthropic.claude-haiku-5-5` | long | `us.anthropic.claude-haiku-5-5` |
| `terra` | short | `openai.gpt-5.6-terra` |
| `gpt-5.6-terra`, `openai.gpt-5.6-terra` | long | `openai.gpt-5.6-terra` |
| `luna` | short | `openai.gpt-5.6-luna` |
| `gpt-5.6-luna`, `openai.gpt-5.6-luna` | long | `openai.gpt-5.6-luna` |
| `astra` | short | `openai.gpt-6-astra` |
| `gpt-6-astra`, `openai.gpt-6-astra` | long | `openai.gpt-6-astra` |
| `gpt-5.4` | short | `openai.gpt-5.4-2026-03-05` |
| `gpt-5.4-2026-03-05`, `openai.gpt-5.4-2026-03-05` | long | `openai.gpt-5.4-2026-03-05` |

The Claude models are the US cross-Region inference profiles. The GPT models are on Bedrock's
OpenAI-compatible endpoint, Bedrock Mantle, which answers the Responses API for the dated
`openai.gpt-5.4-2026-03-05` and not for the undated `openai.gpt-5.4`, so the undated ID is not
in the table. Here are two of the 24 entries, one of each kind:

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
---
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayModel
metadata:
  name: terra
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
    model: "terra"
  provider: Bedrock
  bedrock:
    region: <AWS_REGION>
    endpointPreference: MantleOnly
  baseURL: https://bedrock-mantle.<AWS_REGION>.api.aws
  policies:
    auth:
      aws:
        serviceName: bedrock-mantle
        region: <AWS_REGION>
    headers:
      request:
        remove: [x-api-key]
    transformations:
      - field: model
        expression: '"openai.gpt-5.6-terra"'
```

The transformation replaces the name the CLI sent with the Bedrock model. The CLIs send a
placeholder key (`ANTHROPIC_AUTH_TOKEN=not-a-key` for Claude Code, `"apiKey": "not-a-key"` for
OpenCode and Pi); it is not a secret and gives access to nothing. The gateway removes the
`x-api-key` header, because Bedrock refuses a request that has it beside the gateway's own SigV4
`Authorization` header. In agentgateway v1.8.1, a GPT model with `MantleOnly` alone is sent to
the Bedrock Runtime host, signed for `bedrock`, and refused with 401, so each GPT entry also names
Mantle's host (`baseURL`) and signing service (`auth.aws`).

**One file to change on an upgrade.** To move a family to a newer model, point its short name at
the newer model in `deploy/models.yaml`, add the newer model's long names, and run `setup.sh`.
It applies the table, removes the names the file no longer has, and writes the gateway role's
policy from the same file. Claude Code runs without the `ANTHROPIC_DEFAULT_*_MODEL` overrides:
`/model opus` makes it send its own versioned ID, such as `claude-opus-5-5`, which the long names
serve, and it shows no context-window warning. Setting the overrides to the short names makes the
gateway alone decide the version, but Claude Code then warns that it does not recognize the model
and assumes a context window of 1M tokens. When a Claude Code release moves its aliases to a newer
version, that version's long name goes into the table: the same one file. Codex starts on
`gpt-5.6-terra` (`CODEX_MODEL` in `.env`) rather than `terra`, because Codex prints "Model
metadata for `terra` not found" for a name it does not know; the short GPT names are still served.

The gateway's service account `rex-gateway` has an EKS Pod Identity association with one role,
`rex-bedrock`, and this policy is all the role may do. `setup.sh` fills the lists in
[`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json) from the name table: the US
inference profiles it maps to, their foundation models only through those profiles (the pattern in
the Amazon Bedrock guide's
[prerequisites for inference profiles](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-prereq.html)),
and `bedrock-mantle:CreateInference` limited by the `bedrock-mantle:Model` condition key to the
GPT models it maps to. As `setup.sh` writes it, with the account ID left out:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "InvokeTheMappedClaudeInferenceProfiles",
      "Effect": "Allow",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream"
      ],
      "Resource": [
        "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-haiku-5-5",
        "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-opus-5-5",
        "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-sonnet-5-5"
      ]
    },
    {
      "Sid": "TheirFoundationModelsThroughThoseProfilesOnly",
      "Effect": "Allow",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream"
      ],
      "Resource": [
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-haiku-5-5",
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-opus-5-5",
        "arn:aws:bedrock:*::foundation-model/anthropic.claude-sonnet-5-5"
      ],
      "Condition": {
        "StringEquals": {
          "bedrock:InferenceProfileArn": [
            "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-haiku-5-5",
            "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-opus-5-5",
            "arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-sonnet-5-5"
          ]
        }
      }
    },
    {
      "Sid": "TheMappedGptModelsOnBedrockMantle",
      "Effect": "Allow",
      "Action": [
        "bedrock-mantle:CreateInference"
      ],
      "Resource": "arn:aws:bedrock-mantle:us-west-2:<ACCOUNT_ID>:project/*",
      "Condition": {
        "StringEquals": {
          "bedrock-mantle:Model": [
            "openai.gpt-5.4-2026-03-05",
            "openai.gpt-5.6-luna",
            "openai.gpt-5.6-terra",
            "openai.gpt-6-astra"
          ]
        }
      }
    }
  ]
}
```

The IAM policy simulator (`aws iam simulate-custom-policy`), given that policy, answers each call
as below. "Through" is the inference profile the request names; "Model" is the
`bedrock-mantle:Model` the request carries.

<!-- LIVE: bash tmp/i319/policy-sim-gw.sh (tmp/i319/fresh6/20-policy-sim.log): one row per line, every line OK -->
```text
TODO: output from the fresh run
```

`setup.sh` checks that the gateway's Service is `ClusterIP`, and only that Service fronts the
proxy:

<!-- LIVE: kubectl get gateway,svc,deploy,sa -n rex -l or by name rex-gateway, and kubectl get svc -A | grep -c LoadBalancer for the namespace (none from the gateway) -->
```text
TODO: output from the fresh run
```

**The developer's pod has no AWS credentials.** Its service account `rex` has no Pod Identity
association, and the pod does not mount a service account token
(`automountServiceAccountToken: false`). `setup.sh` removes the association that an earlier
version of this blueprint gave `rex`, and stops if `rex` has one that is not the blueprint's.
Inside the pod, the AWS CLI finds no credentials, and the gateway settings are the only model
settings:

<!-- LIVE: kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'aws sts get-caller-identity; echo "exit $?"' (expect "Unable to locate credentials" and a non-zero exit), then the variable names: kubectl exec ... -- sh -c 'env | cut -d= -f1 | grep -E "^AWS_|^CLAUDE_CODE|^ANTHROPIC|^REX_GATEWAY|^CODEX" | sort' and ls /var/run/secrets 2>&1 -->
```text
TODO: output from the fresh run
```

This blueprint adds no network policy, so a pod in the cluster can reach the gateway's Service;
the [network policy](../../isolation/network-policy/README.md) blueprint shows how to let only
the developers' pods reach it.

**Kiro CLI cannot use the gateway.** Kiro CLI 3.10.2 has no base URL, endpoint or provider
setting (neither `kiro-cli chat --help` nor `kiro-cli settings list` lists one), and it uses only
the models Kiro serves to a Kiro account. It stays in the image for a developer who has a Kiro
account: it signs in with that account, its sign-in is kept on S3 Files with the developer's
other settings, and its requests go to Kiro, not to this account's Bedrock. Without that sign-in
it has no model access.

**Step 4: Connect from Rex for Mac.** sshd listens on port 2222 in the pod, behind a `ClusterIP`
Service, and accepts only the keys in `SSH_PUBLIC_KEY_FILE`. [`scripts/connect.sh`](scripts/connect.sh)
forwards a port on `127.0.0.1` of your Mac to that Service. Leave it running, and in Rex for Mac
add the host it prints.

```bash
./scripts/connect.sh
```

```text
In Rex for Mac, add the host ssh://rex1@127.0.0.1:2222 (key: the one for <SSH_PUBLIC_KEY_FILE>)
Forwarding from 127.0.0.1:2222 -> 2222
```

From a pod in the cluster, a key login reaches the Rex server. Abridged:

<!-- LIVE: the key login check from the fresh run (abridged as before): the ssh Service, rex ls through a key login, and the host key the client saw -->
```text
TODO: output from the fresh run
```

A login that offers no key, only a password, is refused:

```bash
kubectl exec -n rex rex-dev1 -c rex -- sh -c 'ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -p 2222 rex1@rex-dev1-ssh true; echo "ssh exit $?"'
```

```text
rex1@rex-dev1-ssh: Permission denied (publickey).
ssh exit 255
```

The host key the client sees is the one the pod printed at its first start, and it stays the same
after a stop and start (Step 9).

**Step 5: Look inside the sandbox.** Put an ordinary pod on the same node and ask both the same
questions. [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) has no runtime class and no
privileges, and it is placed by `nodeName` on the node the developer's pod landed on.

```bash
NODE=$(kubectl get pod rex-dev1 -n rex -o jsonpath='{.spec.nodeName}')
sed -e "s|<NAMESPACE>|rex|g" -e "s|<NODE_NAME>|$NODE|g" deploy/pod-ordinary.yaml | kubectl apply -f -
kubectl wait --for=condition=Ready pod/rex-ordinary-pod -n rex --timeout=5m
for p in rex-dev1:rex rex-ordinary-pod:shell; do
  echo "--- ${p%%:*} ---"
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- uname -rv
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- cat /proc/uptime
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- sh -c 'ls /sys/block | tr "\n" " "; echo'
  kubectl exec -n rex "${p%%:*}" -c "${p##*:}" -- cat /sys/class/dmi/id/product_name
done
kubectl delete pod rex-ordinary-pod -n rex
```

```text
--- rex-dev1 ---
6.18.65 #1 SMP PREEMPT_DYNAMIC Thu Dec 10 02:18:38 UTC 2026
187.35 545.79
dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc vdd
c6i.enclave
--- rex-ordinary-pod ---
6.18.65 #2 SMP PREEMPT_DYNAMIC Thu Dec 10 02:24:14 UTC 2026
2671.86 20700.42
dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 nvme0n1 nvme1n1 zram0
c6i.2xlarge
```

The two pods share a node and get different answers. The developer's pod has its own kernel,
built at a different time (`#1 ... 02:18:38`), up for 187 seconds since its sandbox booted, with
virtio disks (`vda` to `vdd`), on a machine that reports itself as `c6i.enclave`. The ordinary
pod sees the node: its kernel (`#2 ... 02:24:14`), up for 2,671 seconds, its NVMe disks, and the
instance type `c6i.2xlarge`.

**Step 6: Ask each coding CLI, by model name.** Every CLI reaches Bedrock through the gateway.
In a Rex pane, or from your machine through a login shell in the pod:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace && claude -p "Reply with the single word READY." < /dev/null'
```

<!-- LIVE: that command's output from the fresh run -->
```text
TODO: output from the fresh run
```

A new project folder opens straight to Claude Code's prompt, with no "Do you trust the files in
this folder?" question: the image records Claude Code's trust for `/workspace` and for each git
repository under it, right before Claude Code starts.

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/proj-new && cd /workspace/proj-new && git init -q . && rex new cli-new --cwd /workspace/proj-new -- claude'
kubectl exec -n rex rex-dev1 -c rex -- rex capture -s cli-new
```

<!-- LIVE: the pane from the fresh run (abridged: blank lines removed); it shows the model line Claude Code prints with ANTHROPIC_BASE_URL -->
<details><summary>Output (abridged: blank lines removed)</summary>

```text
TODO: output from the fresh run
```

</details>

Each Claude family answers by its alias, and a sub agent answers on the model its definition
names. The gateway's log has one line per request, with the name the CLI sent
(`agw.ai.original_model`) and the Bedrock model the gateway called (`gen_ai.request.model`):

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && for m in opus sonnet haiku; do echo "== $m"; claude -p --model $m "Reply with one word: pong" < /dev/null 2>&1 | tail -1; done'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && claude -p --agents "{\"ask-opus\":{\"description\":\"answers as opus\",\"prompt\":\"Say: I am the opus sub agent.\",\"model\":\"opus\"},\"ask-sonnet\":{\"description\":\"answers as sonnet\",\"prompt\":\"Say: I am the sonnet sub agent.\",\"model\":\"sonnet\"},\"ask-haiku\":{\"description\":\"answers as haiku\",\"prompt\":\"Say: I am the haiku sub agent.\",\"model\":\"haiku\"}}" "Run the sub agents ask-opus, ask-sonnet and ask-haiku one after another and give each reply." < /dev/null'
kubectl logs -n rex deploy/rex-gateway --since=5m | awk '/request gateway=/ {l = ""; for (i = 1; i <= NF; i++) if ($i ~ /^(http.path|http.status|agw.ai.original_model|gen_ai.request.model)=/) l = l " " $i; print substr(l, 2)}'
```

<!-- LIVE: the three commands' output from the fresh run (in a Nitro sandbox pod): three pongs, three sub agent replies, and the gateway lines, original_model claude-<family>-5-5 -> request.model us.anthropic.claude-<family>-5-5 -->
```text
TODO: output from the fresh run
```

Codex, OpenCode, Pi and Oh My Pi ask by name too: Codex for a GPT model, the others for a Claude
family (their `gateway` provider) or a GPT model (`gateway-gpt`). One long name per family shows
that the long names serve the same model:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && for m in gpt-5.6-terra gpt-5.6-luna gpt-6-astra gpt-5.4-2026-03-05 terra; do echo "== codex $m"; codex exec --skip-git-repo-check -m $m "Reply with one word: pong" < /dev/null 2>&1 | tail -1; done'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /tmp && echo "== pi"; pi -p --no-session --model gateway/opus "Reply with one word: pong" < /dev/null | tail -1; echo "== opencode"; opencode run -m gateway-gpt/luna "Reply with one word: pong" < /dev/null 2>&1 | tail -1; echo "== omp"; omp -p --model gateway/haiku "Reply with one word: pong" < /dev/null | tail -1'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && for m in us.anthropic.claude-opus-5-5 anthropic.claude-sonnet-5-5 claude-haiku-5-5; do echo "== claude $m"; claude -p --model $m "Reply with one word: pong" < /dev/null 2>&1 | tail -1; done'
kubectl logs -n rex deploy/rex-gateway --since=5m | awk '/request gateway=/ {l = ""; for (i = 1; i <= NF; i++) if ($i ~ /^(http.path|http.status|agw.ai.original_model|gen_ai.request.model)=/) l = l " " $i; print substr(l, 2)}'
```

<!-- LIVE: the four commands' output from the fresh run: a pong per CLI and name, then the gateway lines -->
```text
TODO: output from the fresh run
```

A name that is not in the table gets a 404 from the gateway, and nothing reaches Bedrock:

<!-- LIVE: kubectl exec ... -- bash -lc 'claude -p --model claude-opus-4-7 "Reply with OK." < /dev/null 2>&1 | tail -2' and the gateway line (http.status=404, original_model=claude-opus-4-7) -->
```text
TODO: output from the fresh run
```

**Step 7: Build with the toolchain, and keep caches off S3 Files.** `HOME` is on local disk, and
every runtime's cache and temporary directory points at the local `emptyDir` at `/cache` (or
`/tmp`), through variables set in the image and kept for login shells by
`/etc/profile.d/rex-pod.sh`. In a login shell in the pod:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'env | grep -E "^(TMPDIR|XDG_CACHE_HOME|GOPATH|GOMODCACHE|GOCACHE|UV_CACHE_DIR|PIP_CACHE_DIR|PYTHONPYCACHEPREFIX|GRADLE_USER_HOME|CARGO_HOME|CARGO_TARGET_DIR|npm_config_cache|COREPACK_HOME|PLAYWRIGHT_BROWSERS_PATH|MISE_CACHE_DIR|HOME|MAVEN_ARGS)=" | sort'
```

```text
CARGO_HOME=/opt/rustup-cargo
CARGO_TARGET_DIR=/cache/cargo-target
COREPACK_HOME=/cache/corepack
GOCACHE=/cache/go-build
GOMODCACHE=/cache/go/pkg/mod
GOPATH=/cache/go
GRADLE_USER_HOME=/cache/gradle
HOME=/home/rex1
MAVEN_ARGS=-Dmaven.repo.local=/cache/m2
MISE_CACHE_DIR=/cache/mise
PIP_CACHE_DIR=/cache/pip
PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright
PYTHONPYCACHEPREFIX=/cache/pycache
TMPDIR=/tmp
UV_CACHE_DIR=/cache/uv
XDG_CACHE_HOME=/cache/xdg
npm_config_cache=/cache/npm
```

Gradle's project cache and build directories follow too: the pod's
`$GRADLE_USER_HOME/gradle.properties` sets `org.gradle.projectcachedir=/cache/gradle-project`,
and an init script sets each project's build directory under `/cache/gradle-build`. Each
toolchain then built a small project under `/workspace`: Go, Python with `uv`, a Spring Boot web
starter with Maven and with Gradle, Rust, npm, and a Playwright script that drives headless
Chromium with no install of its own.

<details><summary>Output (abridged to each build's result and time)</summary>

```text
== go
go ok
go 5 s
== python
python ok 3.15.3 2.34.2
python 6 s
== spring boot with maven
-rw-r--r--. 1 rex1 rex1 20172229 Feb  1  1980 target/demo-0.0.1-SNAPSHOT.jar
maven cold 10 s
maven warm 4 s
69M	/cache/m2
== spring boot app starts and answers
http 404 after 4s
2026-12-11T11:12:31.114Z  INFO 2529 --- [demo] [           main] com.example.demo.DemoApplication         : Started DemoApplication in 1.68 seconds (process running for 2.71)
== spring boot with gradle
gradle cold 29 s
$ ls -la /cache/gradle-build/workspace/t-sb-gradle/libs/
-rw-r--r--. 1 rex1 rex1 20170876 Dec 11 11:11 demo-0.0.1-SNAPSHOT.jar
== rust
Hello, world!
rust 3 s
== node + playwright
playwright ok: rendered in a sandbox chromium 159.0.8154.6
playwright 1 s
== npm
npm ok   x
npm 2 s
```

</details>

The Spring Boot app starts and answers HTTP on its port, with a 404 because the starter project
has no controller. Gradle's jar is under `/cache/gradle-build`, not in the project. Then the
directories the builds created on `/workspace`, and where the caches went:

<details><summary>Output</summary>

```text
== directories created on /workspace during the run, and any cache-like names
/workspace/t-docker
/workspace/t-go
/workspace/t-npm
/workspace/t-npm/node_modules
/workspace/t-npm/node_modules/left-pad
/workspace/t-pw
/workspace/t-py
/workspace/t-py/.git
/workspace/t-py/.git/branches
/workspace/t-py/.git/hooks
/workspace/t-py/.git/info
/workspace/t-py/.git/objects
/workspace/t-py/.git/refs
/workspace/t-py/.venv
/workspace/t-py/.venv/bin
/workspace/t-py/.venv/lib
/workspace/t-py/src
/workspace/t-py/src/t_py
/workspace/t-rust
/workspace/t-rust/.git
/workspace/t-rust/.git/hooks
/workspace/t-rust/.git/info
/workspace/t-rust/.git/objects
/workspace/t-rust/.git/refs
/workspace/t-rust/src
/workspace/t-sb-gradle
/workspace/t-sb-gradle/gradle
/workspace/t-sb-gradle/gradle/wrapper
/workspace/t-sb-gradle/src
/workspace/t-sb-gradle/src/main
/workspace/t-sb-gradle/src/test
(end of cache-name search)
== where the caches went
0	/cache/m2
0	/cache/mise-state
20K	/cache/mise
48K	/cache/npm
208K	/cache/gradle-project
252K	/cache/xdg
3.3M	/cache/uv
4.5M	/cache/cargo-target
4.6M	/cache/pycache
20M	/cache/gradle-build
34M	/cache/go-build
83M	/cache/gradle
```

</details>

No `.m2`, `.gradle`, `.cargo`, `.npm`, `__pycache__`, Go module cache or browser download was
created in a project; they are all under `/cache`, and the Gradle project has no `build/` or
`.gradle` of its own. What stays in a project is its build output by design: Maven's `target/`, a
Node.js project's `node_modules/` and `uv`'s `.venv`. The Maven cache shows 0 in this list because
the Maven build ran after it; it held 69M afterwards.

What the pod used right after those builds, and the guest's memory:

```bash
kubectl top pod rex-dev1 -n rex --containers
kubectl exec -n rex rex-dev1 -c rex -- grep -E "MemTotal|MemAvailable" /proc/meminfo
```

```text
POD        NAME   CPU(cores)   MEMORY(bytes)
rex-dev1   dind   1m           128Mi
rex-dev1   rex    459m         1773Mi
MemTotal:        8375120 kB
MemAvailable:    7635128 kB
```

**Step 8: Build and run a container from a pane.** The Docker daemon runs in its own sidecar
container in the same pod, on a Unix socket in a volume the Rex container shares, with no TCP
listener. The developer, uid 1000 in the `docker` group, uses it with the ordinary `docker` CLI:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'docker version --format "client {{.Client.Version}} server {{.Server.Version}}"; docker info --format "storage {{.Driver}} root {{.DockerRootDir}}"'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/t-docker && cd /workspace/t-docker && printf "FROM public.ecr.aws/docker/library/busybox:1.37\nRUN echo built-in-sandbox > /hello\nCMD cat /hello\n" > Dockerfile && docker build -q -t t-docker . && docker run --rm t-docker'
```

```text
client 29.9.2 server 29.9.2
storage overlayfs root /var/lib/docker
sha256:a952cc4f685405b960fabfedce20332c667bb3d1f4f92949bc428ab92266c655
built-in-sandbox
```

The daemon's data root is an `emptyDir` of its own, so images and build cache last until the pod
stops.

**Step 9: Stop the pod and start it again.** Start each coding CLI in its own Rex session under
`/workspace` and give it a prompt; here each was asked to reply with one word. Rex records how to
bring each one back: Claude Code, Pi and Oh My Pi report their own session, and the rules in
[`image/init.lua`](image/init.lua) detect Codex and OpenCode and restart them in their "continue"
mode.

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'for c in claude pi omp codex opencode; do mkdir -p /workspace/app-$c && rex new agent-$c --cwd /workspace/app-$c -- $c; done'
# give each CLI a prompt in its pane, then:
for c in claude pi omp codex opencode; do
  kubectl exec -n rex rex-dev1 -c rex -- rex block call -s agent-$c program_resume_records
done
```

<!-- LIVE: the five records from the fresh run; omp's has rule omp and command /opt/rex/shims/omp --restore /workspace/.home/omp/agent/sessions/... -->
<details><summary>Output</summary>

```text
TODO: output from the fresh run
```

</details>

Each record is `"trusted":true`. Now stop the pod, and start it again:

```bash
./scripts/stop.sh
./scripts/start.sh
```

<!-- LIVE: stop.sh output, then start.sh output, from the fresh run -->
```text
TODO: output from the fresh run
```

```text
TODO: output from the fresh run
```

*Figure 2: The developer's pod is stopped (or suspended, Step 10). No developer pod runs; the
workspace and the saved Rex state are on S3 Files, and the volume is kept.*

![Inside the Amazon EKS cluster no developer pod runs; the AI gateway is still there. A note says stop.sh deleted the Sandbox, or suspend.sh suspended it, and that on SIGTERM Rex saved its sessions and the pod copied its state to .rex-data in the workspace on S3 Files. The persistent volume is kept with the Retain policy and points, as a static volume, at Amazon S3 Files, which holds the workspace and the saved state.](images/rex-stopped.png)

*Figure 3: The pod started again. A new pod on the same volume restores the Rex state before Rex
starts, and Rex resumes the coding CLIs in their panes.*

![The same layout as Figure 1, in a new Nitro sandbox pod on the same volume. Step 1: the saved state is restored from the workspace on S3 Files into the Rex state emptyDir at /data. Step 2: the Rex server resumes the coding CLIs, which are back in their CLI. The developer connects through ssh and port-forward as before, and the CLIs call the AI gateway, which calls Amazon Bedrock with its Pod Identity role.](images/rex-started-again.png)

The new pod has the same machine ID and SSH host key as the first one. Its Rex server restores
the saved sessions and resumes each CLI, and each pane is back in its own conversation:

```bash
kubectl exec -n rex rex-dev1 -c rex -- rex ls
echo "--- server log"
kubectl logs -n rex rex-dev1 -c rex | grep -E "restored saved sessions|resuming saved program"
for c in claude pi omp codex opencode; do
  echo "--- $c after start"
  kubectl exec -n rex rex-dev1 -c rex -- rex capture -s agent-$c | grep -v '^\s*$' | tail -10
done
```

<!-- LIVE: rex ls, the server log lines and each pane's last lines from the fresh run (abridged: each pane's last lines) -->
<details><summary>Output (abridged: each pane's last lines)</summary>

```text
TODO: output from the fresh run
```

</details>

Look for `clean_shutdown=true` (Rex saved its sessions on SIGTERM), one `resuming saved program`
line per CLI, and each pane showing the reply it gave before the stop. The sixth session,
`cli-new`, is the Claude Code pane from Step 6.

**Step 10: Suspend the pod on a schedule.** `stop.sh` deletes the `Sandbox`; `start.sh` creates
it again from `deploy/sandbox.yaml` and the image recorded by `setup.sh`. `suspend.sh` keeps the
`Sandbox` and sets its `spec.operatingMode` to `Suspended`, a field of agent-sandbox v1.0.10; the
controller then deletes the pod and keeps the `Sandbox`, the workspace claim and the volume.
`resume.sh` sets `spec.operatingMode` back to `Running`, and the controller creates the pod
again, with the same spec. On the way down and up the pod does what it does on a stop and start:
Rex saves its sessions on SIGTERM, and the new pod restores them before Rex starts.

| | `stop.sh` / `start.sh` | `suspend.sh` / `resume.sh` |
|---|---|---|
| The `Sandbox` | deleted, then created again from `deploy/sandbox.yaml` | kept; `spec.operatingMode` changes |
| The workspace claim | deleted; the volume is `Released`, then bound again | kept, `Bound` |
| The pod | deleted, then created | deleted, then created |
| A change to `.env` or the image | applies at `start.sh` | does not apply: the `Sandbox` keeps its spec |
| Run again | `stop.sh` with no `Sandbox` is a no-op; `start.sh` with a `Sandbox` says so | each exits 0 when the `Sandbox` is already in that mode |

Both scripts take no input, print one line per step with a UTC time, wait a bounded time (five
minutes for the pod to go, fifteen for it to come back and be Ready), and exit non-zero when the
namespace is not the blueprint's, the `Sandbox` does not exist, or the change does not happen in
time. `start.sh` on a suspended `Sandbox` says so and points at `resume.sh`; `connect.sh` and
`expose.sh` stop with the same pointer, since there is no pod to reach.

```bash
./scripts/suspend.sh
./scripts/suspend.sh      # again: nothing to do
kubectl get sandbox,pvc,pod -n rex
kubectl get pv rex-rex-dev1
```

<!-- LIVE: the four commands' output from the fresh run: "set to Suspended", "pod rex-dev1 is gone after N s; Sandbox kept, claim workspace-rex-dev1 Bound, volume rex-rex-dev1 Bound", then "already suspended" and exit 0, the Sandbox and the claim listed and no pod, the volume Bound; also kubectl get sandbox rex-dev1 -n rex -o jsonpath='{.spec.operatingMode} {.status.conditions}' -->
```text
TODO: output from the fresh run
```

```bash
./scripts/resume.sh
./scripts/resume.sh       # again: nothing to do
kubectl logs -n rex rex-dev1 -c rex | grep -E "restored saved sessions|resuming saved program"
```

<!-- LIVE: the three commands' output from the fresh run, after the CLIs of Step 9 had a prompt: "set to Running", "pod rex-dev1 is Ready N s after ...", the pod's [rex-pod] lines with "restored ... from /workspace/.rex-data", "already running", and one "resuming saved program" line per CLI, omp included; then rex capture -s agent-omp | tail -6 showing OTTER-omp -->
```text
TODO: output from the fresh run
```

To suspend the developer's pod every Friday at 7 PM and resume it every Monday at 7 AM, add two
lines to the crontab of the machine that runs the scripts (`crontab -e`). `CRON_TZ` sets the time
zone the times are in (cronie and Debian's cron read it; with another cron, write the times in
the machine's own time zone). Cron starts with a short `PATH` and none of your shell's settings, so
the lines set `PATH` to where `aws`, `kubectl` and `jq` are, and the AWS profile and kube context go
in `.env` (`AWS_PROFILE`, `KUBE_CONTEXT`):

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

While the pod is suspended, its compute is not billed. These still are: the S3 Files file system
and the S3 bucket under it, the image in Amazon ECR, the gateway's proxy pod (on a node that also
runs other pods, it keeps a share of that node), and, if `expose.sh` ran, the Network Load
Balancer, which has no healthy target while the pod is suspended.

**Step 11: Rex features that help in the cloud.** Two need a change in the image, and this
blueprint makes it. Three work with no change once a Rex client is connected through
`connect.sh` (Rex for Mac, or the `rex` CLI on another machine). The rest are left out, each for
the reason in the table.

| Feature | In this blueprint | Why |
|---|---|---|
| [Rex's agent skill](https://www.superlogical.com/rex/docs/automate/agent-skill) for Claude Code, OpenCode and Pi (Codex reads the same `~/.agents/skills`) | set up by the entrypoint on every start | A CLI in the pod can open a pane beside it, read another pane's screen, or start a dev server in a tab. Codex's hook is left out: Codex asks to approve a new hook, and its settings are local, so it would ask in every new pod. |
| [Program resume](https://www.superlogical.com/rex/docs/customize/resume-rules) for Oh My Pi | a rule in `image/init.lua` | Oh My Pi reports its own `--restore` command; the rule trusts it for a session file in the developer's settings. Shown in Steps 9 and 10. |
| [`rex open`](https://www.superlogical.com/rex/docs/reference/cli), and `BROWSER=rex-open` | on by default | A URL or file opened in the pod opens on the client's machine, so a sign-in page that a CLI opens (such as `kiro-cli login`) opens in the developer's browser. |
| [`rex forward open`](https://www.superlogical.com/rex/docs/reference/cli) | on by default | Reaches a dev server in the pod, such as the Spring Boot app of Step 7 on port 8080, from the client's machine over the same SSH connection, with no second port-forward. |
| [`rex cp`](https://www.superlogical.com/rex/docs/reference/cli) | on by default | Copies files to and from the pod over the same connection. A server started with `--no-fs` refuses it. |
| `rex forward ssh-agent` | left out | It lets every program in the pod's terminals use the developer's SSH keys while it runs. A developer may choose it for one session; the blueprint does not turn it on. |
| Tailscale (`--tailscale`, `rex tailscale`) | left out | It adds a way into the pod that is outside the blueprint's exposure: a `ClusterIP` Service, and the optional load balancer that admits only `SOURCE_RANGES`. |
| `rex login-server` | left out | It signs people in to the accounts of a shared host; the pod has one account. |
| [Device policy](https://www.superlogical.com/rex/docs/server/device-policy) | left out | Rex 1.0.1, the version this blueprint pins, does not have it. |
| Push notifications to Rex for iOS | left out | Rex's [program status](https://www.superlogical.com/rex/docs/build/program-status) documentation lists them as planned. |
| `--exit-empty` | left out | The server would stop when the last session closes, and the pod's readiness probe asks the Rex server. |

The skill is in place for each CLI, and a CLI uses it:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'ls -d ~/.agents/skills/rex "$CLAUDE_CONFIG_DIR/skills/rex"'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && opencode run "Use the rex CLI to list the sessions on this Rex server, and reply with their labels only." < /dev/null 2>&1 | tail -8'
```

<!-- LIVE: the two commands' output from the fresh run: both skill folders, then the session labels (agent-claude, agent-pi, ... as rex ls shows them) -->
```text
TODO: output from the fresh run
```

From a Rex client connected through `connect.sh`, a dev server in the pod and a file copy:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace && python3 -m http.server 8080 --bind 127.0.0.1 >/tmp/http.log 2>&1 &'
rex forward open -S <the host you added> --url-only 8080 &   # prints the local URL; leave it running
curl -s <that URL> | head -3
rex cp -S <the host you added> ./README.md :/workspace/copied-README.md
kubectl exec -n rex rex-dev1 -c rex -- ls -l /workspace/copied-README.md
```

<!-- LIVE: from a Rex client (Rex for Mac, or the rex CLI on the conductor's machine, connected to ssh://rex1@127.0.0.1:2222 through connect.sh): the forward's local address and a curl of it returning the directory listing, the rex cp line, and the ls of the copied file. If no client can connect from the run's machine, say so here instead and keep the three rows above as "on by default", without this block. -->
```text
TODO: output from the fresh run
```


## Optional: an address for Rex for iOS

Rex for iOS cannot use `kubectl port-forward`. `expose.sh` adds one internet-facing Network
Load Balancer for SSH, port 22 to the pod's 2222, that only the addresses in `SOURCE_RANGES`
can reach, and a Route53 name for it in a hosted zone you already have, or in a new zone it
creates for a domain you name. With a new zone, delegate the domain to the name servers it
prints, at your registrar. Each `SOURCE_RANGES` entry is one IPv4 address as a `/32`, such as
your public address; this run allowed three:

```bash
SOURCE_RANGES=<IP_1>/32,<IP_2>/32,<IP_3>/32 HOSTED_ZONE_NAME=<YOUR_ZONE> ./scripts/expose.sh
```

```text
== 1/3 the Network Load Balancer
service/rex-dev1-ssh-public created
  k8s-rex-rexdev1s-<id>.elb.us-west-2.amazonaws.com
  state: active
  inbound rules of its security group:
    tcp	22	22	<IP_1>/32
    tcp	22	22	<IP_2>/32
    tcp	22	22	<IP_3>/32

== 2/3 the hosted zone

== 3/3 the address
  rex-dev1.<YOUR_ZONE> -> k8s-rex-rexdev1s-<id>.elb.us-west-2.amazonaws.com

In Rex for iOS (or Rex for Mac), add the host ssh://rex1@rex-dev1.<YOUR_ZONE>
Only <IP_1>/32,<IP_2>/32,<IP_3>/32 can open a connection to port 22; sshd accepts only the developer's key.
```

This run allowed three addresses, so the load balancer's security group has one inbound rule for
each, on port 22 only. The load balancer sends to the pod's IP on 2222:

```text
internet-facing	active
2222	TCP	ip
<POD_IP>	2222	healthy	None
```

TODO: Rex for iOS connecting, and a connection from another address not answering.

`unexpose.sh` removes the record, the load balancer and a zone `expose.sh` created, and leaves
the pod running.

## Good to know

- **A sandbox is sized when it boots.** The pod asks for 4 vCPU and 8 GiB (`POD_CPU` and
  `POD_MEMORY` in `.env`), and the guest has `MemTotal: 8375120 kB`. Right after the builds in
  Step 7 the Rex container used 459m CPU and 1773Mi, the Docker sidecar 1m and
  128Mi, and the guest had 7.6 GB available. To change the size, change the values, then `stop.sh`
  and `start.sh`.
<!-- LIVE: the image sizes (build-image.sh's "built ... unpacked" and "compressed size in ECR" lines) and the Ready times of setup.sh (a node without the image), start.sh in Step 9 and resume.sh in Step 10, from the fresh run -->
- **The first start on a node pulls a large image.** The image is `TODO` GB unpacked and `TODO`
  GB compressed: the pod was Ready `TODO` seconds after the `Sandbox` was created on a node
  without the image, `TODO` seconds after `start.sh` and `TODO` seconds after `resume.sh` on a
  node that had it.
- **A CLI comes back to its conversation once it has one.** Claude Code, Pi and Oh My Pi come back
  to their own session; Codex and OpenCode come back to the most recent conversation in their
  folder. A Claude Code, Pi or Oh My Pi pane that was never given a prompt has no session to
  report, and comes back as a shell in the same folder.
- **Caches start empty after each start.** `/cache` is an `emptyDir`, so the first build after a
  start downloads its dependencies again. The workspace and each CLI's configuration and history
  are on S3 Files and carry over.
- **A stop that is not graceful loses the Rex changes since the start.** The pod saves the Rex
  state when it gets SIGTERM; see [Limitation: Rex state on S3 Files](#limitation-rex-state-on-s3-files).
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches: package registries and anything else. It has no
  AWS credentials, so a call to an AWS API from the pod is not signed. To restrict where it
  connects, see the [network policy](../../isolation/network-policy/README.md) blueprint.
- **The gateway serves the names in its table and nothing else.** A CLI that asks for another
  name gets a 404 from the gateway (Step 6). A new name, or a newer model for a family, is a
  change to `deploy/models.yaml` and a run of `setup.sh` (Step 3); the developer's pod does not
  need a restart.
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

Abridged (the account line that each part prints is left out):

```text
== 1/6 the optional NLB and Route53 record
  deleted record rex-dev1.<YOUR_ZONE>
service "rex-dev1-ssh-public" deleted from rex namespace
  load balancer k8s-rex-rexdev1s-<id>.elb.us-west-2.amazonaws.com is gone

== 2/6 the developer's pod and the namespace
TODO: output from the fresh run (this step now deletes the gateway and its model names first)

== 3/6 the developer's volume
persistentvolume "rex-rex-dev1" deleted

== 4/6 the Pod Identity association and the role
TODO: output from the fresh run (the association of rex-gateway, then the role)

== 5/6 the ECR repository
  deleted ECR repository rex

== 6/6 S3 Files: access point, mount targets, file system, security group, role, bucket
  file system fs-<id> still has data to export to the bucket; waiting

Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay.
```

<!-- LIVE: replace the two TODO lines in the block above with clean.sh's lines from the fresh run, and check the last line still reads as it prints -->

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
has the details, the trace and the state files.
