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
`Sandbox`. The pod is a full development environment whose languages, build tools and Bedrock
coding CLIs come from one mise version file, with a Docker daemon of its own.

- **One developer, one sandbox.** Rex, sshd, the developer's shells, the coding CLIs, their
  builds and a privileged Docker daemon run in the pod's own lightweight VM, with its own
  kernel. A container escape from any of them reaches that VM, not the node or another
  developer's pod.
- **Stop the pod, keep the work.** `stop.sh` deletes the `Sandbox`, which removes the pod and
  stops the compute cost. The developer's workspace stays on Amazon S3 Files, and `start.sh`
  brings the same Rex sessions back in a new pod, with each coding CLI back in its pane.
- **The toolchain is one file.** [`image/mise.toml`](image/mise.toml) pins every language and
  build tool, and Claude Code, Codex, OpenCode and Pi. The Dockerfile pins the rest: Rex, Kiro
  CLI, the Docker CLI and Buildx. The image is tagged by a hash of the files in `image/`.
- **By default, nothing is published.** sshd is a `ClusterIP` Service, and Rex for Mac reaches it
  through `kubectl port-forward` on `127.0.0.1`. Login is by key only. The optional `expose.sh`
  adds a load balancer for Rex for iOS that only the addresses you name can reach.
- **The Bedrock coding CLIs hold no key.** Claude Code, Codex, OpenCode and Pi call Amazon
  Bedrock with the pod's EKS Pod Identity credentials, through a role that may only invoke the
  configured models. Kiro CLI is the exception: it signs in with the developer's own Kiro account,
  and that sign-in is kept on S3 Files with the developer's other settings.

*Figure 1: A developer's Rex server while it runs. The pod holds the live Rex state on local
disk and the workspace on S3 Files.*

![Rex for Mac on the developer's machine connects over SSH, through kubectl port-forward, to sshd on port 2222 in a Nitro sandbox pod inside an Amazon EKS cluster in the AWS Cloud. In the pod, sshd connects to the Rex server, which keeps sessions and panes, runs the coding CLIs in its panes and reads and writes its state on an emptyDir at /data. The coding CLIs call Amazon Bedrock with InvokeModel through Pod Identity. The workspace is a static volume on Amazon S3 Files, which holds the workspace and the saved Rex state.](images/rex-running.png)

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
| [`image/mise.toml`](image/mise.toml) | The mise version file: languages, build tools, Claude Code, Codex, OpenCode, Pi, Playwright |
| [`image/init.lua`](image/init.lua) | Rex's resume rules, which bring each coding CLI back after a stop and start |
| [`image/entrypoint.sh`](image/entrypoint.sh) | Restores the Rex state, starts sshd and Rex, and saves the state on SIGTERM |
| [`image/ready.sh`](image/ready.sh) | The readiness probe: Rex answers and sshd accepts connections |
| [`image/claude-shim.sh`](image/claude-shim.sh), [`image/rex-trust.sh`](image/rex-trust.sh) | Record Claude Code's trust for each project under `/workspace` before it starts |
| [`image/gradle/`](image/gradle/gradle.properties) | Gradle settings that keep its project cache and build directories under `/cache` |
| [`deploy/sandbox.yaml`](deploy/sandbox.yaml) | The developer's `Sandbox`: the pod, the Docker sidecar, the workspace claim |
| [`deploy/workspace-pv.yaml`](deploy/workspace-pv.yaml) | The static S3 Files volume for the workspace (`Retain`) |
| [`deploy/ssh-service.yaml`](deploy/ssh-service.yaml) | The `ClusterIP` Service for sshd |
| [`deploy/ssh-nlb.yaml`](deploy/ssh-nlb.yaml) | Optional: the internet-facing NLB for Rex for iOS |
| [`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json) | What the pod's role may do |
| [`deploy/pod-ordinary.yaml`](deploy/pod-ordinary.yaml) | An ordinary pod on the same node, for the comparison in Step 5 |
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
mkdir -p ../../../tmp/rex
./scripts/setup.sh 2>&1 | tee ../../../tmp/rex/setup.log
```

<details><summary>Output (abridged: the image build's own lines are left out)</summary>

```text
== 1/7 checks
account <ACCOUNT_ID>, cluster sandbox-demo (us-west-2), context <KUBE_CONTEXT>, namespace rex, developer dev1
  agent-sandbox controller agent-sandbox-controller:v1.0.10 (read, not changed)
  driver 3.6.0, node role arn:aws:iam::<ACCOUNT_ID>:role/<EFS_CSI_NODE_ROLE> (read, not changed)

== 2/7 namespace
namespace/rex created

== 3/7 the workspace on S3 Files
  file system fs-<id> is available
  S3 Files file system fs-<id> is available, with its policy
  access point rex-dev1 is available
persistentvolume/rex-rex-dev1 created
  developer dev1: access point fsap-<id>, volume rex-rex-dev1

== 4/7 the image
  created ECR repository rex (scan on push)
  ...
  built in 143 s, 4.74 GB unpacked
  pushed <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/rex:<TAG>
  compressed size in ECR: 2.04 GB
IMAGE=<ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/rex:<TAG>

== 5/7 the Bedrock role, through EKS Pod Identity
  created role rex-bedrock
serviceaccount/rex created
  associated service account rex/rex with role rex-bedrock

== 6/7 SSH: the developer's key, and sshd inside the cluster only
configmap/rex-dev1-ssh-keys created
service/rex-dev1-ssh created

== 7/7 the developer's pod
sandbox.agents.x-k8s.io/rex-dev1 created
  pod rex-dev1 Ready 219 s after the Sandbox was created, on node <NODE>
[rex-pod 10:31:26] no saved state in /workspace/.rex-data: first start
[rex-pod 10:31:26] machine-id 456adc0c41214be5816d35bb0eb153e0, host key SHA256:Xxmw2aYcVHVgkrPSFGXiA4ugjsaIWT4/wJb3MNDqLgE
[rex-pod 10:31:28] sshd listening on 2222
[rex-pod 10:31:28] Rex server started (pid 97), 2080 ms after the pod started
```

</details>

`<TAG>` is the first 12 hex characters of a hash of the files in `image/`; for the files in this
blueprint it is `f79919df125e`. The image is 4.74 GB unpacked and 2.04 GB compressed in Amazon
ECR, so the first start on a node that does not have it yet includes the pull: 219 seconds here. The last lines come from the pod
itself: a first start has no saved Rex state, so it makes a machine ID and an SSH host key, then
starts sshd and the Rex server as uid 1000.

**Step 2: Build the toolchain from one file.** [`image/mise.toml`](image/mise.toml) names one
version of every language and build tool, and of Claude Code, Codex, OpenCode and Pi; the
Dockerfile pins Rex, Kiro CLI, the Docker CLI and Buildx. The image build installs all of them, so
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
    rm -rf /cache/* /root/.cache
```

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

```text
claude          2.1.341              /etc/mise/config.toml  2.1.341
codex           0.175.0              /etc/mise/config.toml  0.175.0
fd              10.5.2               /etc/mise/config.toml  10.5.2
go              1.27.5               /etc/mise/config.toml  1.27.5
gradle          9.9.3                /etc/mise/config.toml  9.9.3
java            corretto-25.0.5.1.2  /etc/mise/config.toml  corretto-25.0.5.1.2
maven           3.10.2               /etc/mise/config.toml  3.10.2
node            26.15.0              /etc/mise/config.toml  26.15.0
npm:playwright  1.65.2               /etc/mise/config.toml  1.65.2
opencode        2.5.1                /etc/mise/config.toml  2.5.1
pi              1.9.0                /etc/mise/config.toml  1.9.0
python          3.15.3               /etc/mise/config.toml  3.15.3
ripgrep         16.0.0               /etc/mise/config.toml  16.0.0
rust            1.100.1 (symlink)    /etc/mise/config.toml  1.100.1
uv              0.13.13              /etc/mise/config.toml  0.13.13
```

To change a version, edit `mise.toml`, run `./scripts/build-image.sh`, then `stop.sh` and
`start.sh`: the pod's image is fixed when the sandbox boots, and the developer's sessions and
workspace carry over to the new one.

**Step 3: Give the pod a role.** The pod's service account `rex` has an EKS Pod Identity
association with one role, `rex-bedrock`, and this policy is all the role may do. Every Bedrock
coding CLI in the pod uses it: Claude Code, Pi and OpenCode call the Anthropic inference profile in
`MODEL_ID` with `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream`, and Codex
calls the OpenAI model on Amazon Bedrock's OpenAI-compatible endpoint, which needs
`bedrock-mantle:CreateInference`. The CLIs run in one pod for one developer, so they share one
role; it grants model invocation and nothing else in the account.
[`deploy/bedrock-role-policy.json`](deploy/bedrock-role-policy.json), as `setup.sh` fills it in:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "InvokeTheConfiguredInferenceProfile",
      "Effect": "Allow",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream"
      ],
      "Resource": "arn:aws:bedrock:<AWS_REGION>:<ACCOUNT_ID>:inference-profile/<MODEL_ID>"
    },
    {
      "Sid": "ItsAnthropicModelsThroughThatProfileOnly",
      "Effect": "Allow",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream"
      ],
      "Resource": "arn:aws:bedrock:*::foundation-model/anthropic.*",
      "Condition": {
        "StringEquals": {
          "bedrock:InferenceProfileArn": "arn:aws:bedrock:<AWS_REGION>:<ACCOUNT_ID>:inference-profile/<MODEL_ID>"
        }
      }
    },
    {
      "Sid": "OpenAIModelsOnBedrockMantleForCodex",
      "Effect": "Allow",
      "Action": [
        "bedrock-mantle:CreateInference"
      ],
      "Resource": "arn:aws:bedrock-mantle:<AWS_REGION>:<ACCOUNT_ID>:project/*"
    }
  ]
}
```

The first two statements follow the pattern in the Amazon Bedrock guide's
[prerequisites for inference profiles](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-prereq.html):
the role may call one inference profile, and the foundation models behind it only through that
profile. Claude Code sends its background tasks to the model in `ANTHROPIC_MODEL`, and OpenCode's
`small_model` is set to the same model, so no CLI needs a second one. Choosing another model in a
CLI (such as `/model` in Claude Code) is refused by Amazon Bedrock. To change the model, run
`stop.sh`, set `MODEL_ID` in `.env`, and run `setup.sh` again: it writes the policy for the new
profile and starts the pod with it, and the pod sets Pi's default model to it. The Codex statement allows `bedrock-mantle:CreateInference` in this
account and Region for any model the account can use on that endpoint, the same resource scope as
the AWS managed policy
[AmazonBedrockMantleInferenceAccess](https://docs.aws.amazon.com/aws-managed-policy/latest/reference/AmazonBedrockMantleInferenceAccess.html).

The IAM policy simulator (`aws iam simulate-custom-policy`), given the policy as `setup.sh` fills
it in for `MODEL_ID=us.anthropic.claude-sonnet-5-5`, answers each call as below. "Through" is the
inference profile the request names, when it names one. Step 6 shows the pod's own Claude Code
refused a second model.

| Action | Resource | Through | Result |
|---|---|---|---|
| `InvokeModel` | `inference-profile/us.anthropic.claude-sonnet-5-5` | | allowed |
| `InvokeModelWithResponseStream` | `inference-profile/us.anthropic.claude-sonnet-5-5` | | allowed |
| `InvokeModel` | `inference-profile/us.anthropic.claude-opus-5-5` | | implicitDeny |
| `InvokeModel` | `foundation-model/anthropic.claude-sonnet-5-5` in us-east-1 | the configured profile | allowed |
| `InvokeModel` | `foundation-model/anthropic.claude-sonnet-5-5` in us-east-1 | (called directly) | implicitDeny |
| `InvokeModel` | `foundation-model/anthropic.claude-sonnet-5-5` in us-east-1 | the Opus profile | implicitDeny |
| `InvokeModel` | `foundation-model/amazon.nova-pro-v1:0` in us-east-1 | the configured profile | implicitDeny |
| `bedrock-mantle:CreateInference` | `project/default` in us-west-2 | | allowed |
| `bedrock-mantle:CreateInference` | `project/default` in us-east-1 | | implicitDeny |

The pod has the Pod Identity credential variables and the Bedrock settings, and no model API
key. Listing the names only:

```bash
kubectl exec -n rex rex-dev1 -c rex -- sh -c 'env | cut -d= -f1 | grep -E "^AWS_|^CLAUDE_CODE|^ANTHROPIC" | sort'
```

```text
ANTHROPIC_MODEL
AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE
AWS_CONTAINER_CREDENTIALS_FULL_URI
AWS_DEFAULT_REGION
AWS_REGION
AWS_STS_REGIONAL_ENDPOINTS
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
CLAUDE_CODE_USE_BEDROCK
```

`AWS_CONTAINER_CREDENTIALS_FULL_URI` and `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE` are how EKS Pod
Identity hands the role's credentials to the pod; there is no `ANTHROPIC_API_KEY` or other key.
Kiro CLI is in the image too, and signs in with your own Kiro account rather than through Bedrock.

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

```text
NAME           TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)    AGE    SELECTOR
rex-dev1-ssh   ClusterIP   <CLUSTER_IP>   <none>        2222/TCP   4m4s   rex/developer=dev1
== key login, rex ls
LABEL  ID
login-ok uid=1000
== host key seen by the client
256 SHA256:Xxmw2aYcVHVgkrPSFGXiA4ugjsaIWT4/wJb3MNDqLgE |1|LW2pwLxh5ycGaoA4cMTdFUMwIwA=|ZtWBHeH6org4mXhO/NEacSqhxG8= (ED25519)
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

**Step 6: Ask Claude Code.** Claude Code runs on Amazon Bedrock with the pod's role. In a Rex
pane, or from your machine through a login shell in the pod:

```bash
kubectl exec -n rex rex-dev1 -c rex -- sh -c 'cd /workspace && claude -p "Reply with the single word READY."'
```

```text
Warning: no stdin data received in 3s, proceeding without it. If piping from a slow command, redirect stdin explicitly: < /dev/null to skip, or wait longer.
READY
```

A new project folder opens straight to Claude Code's prompt, with no "Do you trust the files in
this folder?" question: the image records Claude Code's trust for `/workspace` and for each git
repository under it, right before Claude Code starts.

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'mkdir -p /workspace/proj-new && cd /workspace/proj-new && git init -q . && rex new cli-new --cwd /workspace/proj-new -- claude'
kubectl exec -n rex rex-dev1 -c rex -- rex capture -s cli-new
```

<details><summary>Output (abridged: blank lines removed)</summary>

```text
 ▐▛███▛█   Claude Code v2.1.341
▝▜██████▀  Sonnet 5.5 · Amazon Bedrock
 ▝▝   ▝▝   /workspace/proj-new
▎ Auto mode is now Claude Code's default permission mode.
▎ Auto mode lets Claude handle permission prompts automatically. Claude checks
▎ each tool call for risky actions and prompt injection before executing, runs
▎ the ones it assesses as lower-risk, and blocks the rest.
▎ https://code.claude.com/docs/en/permission-modes
────────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────────
  ⏵⏵ auto mode on (shift+tab to cycle)
```

</details>

Asked for a model other than `MODEL_ID`, Claude Code gets a 403 from Amazon Bedrock, because the
pod's role may call only the configured inference profile (Step 3); the configured model answers:

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && claude -p --model us.anthropic.claude-opus-5-5 "Reply with OK." < /dev/null 2>&1 | tail -4'
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'cd /workspace/proj-new && claude -p "Reply with the single word READY." < /dev/null 2>&1 | tail -2'
```

```text
AWS authentication failed · refresh your AWS credentials (SSO sign-in, access keys, API key or proxy token) and retry · if credentials are current, check AWS permissions and model access · API Error: 403 {"Message":"User: arn:aws:sts::<ACCOUNT_ID>:assumed-role/rex-bedrock/<SESSION> is not authorized to perform: bedrock:InvokeModelWithResponseStream on resource: arn:aws:bedrock:us-west-2:<ACCOUNT_ID>:inference-profile/us.anthropic.claude-opus-5-5 because no identity-based policy allows the bedrock:InvokeModelWithResponseStream action"}
READY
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
bring each one back: Claude Code and Pi report their own session, and the rules in
[`image/init.lua`](image/init.lua) detect Codex and OpenCode and restart them in their "continue"
mode.

```bash
kubectl exec -n rex rex-dev1 -c rex -- bash -lc 'for c in claude pi codex opencode; do mkdir -p /workspace/app-$c && rex new agent-$c --cwd /workspace/app-$c -- $c; done'
# give each CLI a prompt in its pane, then:
for c in claude pi codex opencode; do
  kubectl exec -n rex rex-dev1 -c rex -- rex block call -s agent-$c program_resume_records
done
```

<details><summary>Output</summary>

```text
--- claude
{"records":[{"owner":{"pid":2547,"name":"claude"},"program":"claude","cwd":"/workspace/app-claude","reported_at":"2026-12-11T11:06:44Z","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume","e6a7b62d-9930-4fe0-84a4-7810bda92563"],"env":["CLAUDE_CONFIG_DIR=/workspace/.home/claude"]}]}
--- pi
{"records":[{"owner":{"pid":2602,"name":"pi"},"program":"pi","cwd":"/workspace/app-pi","reported_at":"2026-12-11T11:07:26Z","chosen":true,"trusted":true,"rule":"pi","command":["pi","--session","01a264c8-bad6-71d2-a5b0-396e79048776"]}]}
--- codex
{"records":[{"owner":{"pid":2634,"name":"codex"},"program":"codex","cwd":"/workspace/app-codex","reported_at":"2026-12-11T11:06:46Z","source":"detected","chosen":true,"trusted":true,"rule":"codex-continue","command":["codex","resume","--last"]}]}
--- opencode
{"records":[{"owner":{"pid":2744,"name":"opencode"},"program":"opencode","cwd":"/workspace/app-opencode","reported_at":"2026-12-11T11:06:47Z","source":"detected","chosen":true,"trusted":true,"rule":"opencode-continue","command":["opencode","--continue"]}]}
```

</details>

Each record is `"trusted":true`. Now stop the pod, and start it again:

```bash
./scripts/stop.sh
./scripts/start.sh
```

```text
sandbox.agents.x-k8s.io "rex-dev1" deleted from rex namespace
pod/rex-dev1 condition met
  Sandbox rex-dev1 and its pod are gone after 8 s; volume rex-rex-dev1 is Released
```

```text
sandbox.agents.x-k8s.io/rex-dev1 created
  pod rex-dev1 Ready 26 s after the Sandbox was created, on node <NODE>
[rex-pod 11:09:45] restored 19 files (140 KiB) from /workspace/.rex-data
[rex-pod 11:09:45] machine-id 456adc0c41214be5816d35bb0eb153e0, host key SHA256:Xxmw2aYcVHVgkrPSFGXiA4ugjsaIWT4/wJb3MNDqLgE
[rex-pod 11:09:46] sshd listening on 2222
[rex-pod 11:09:46] Rex server started (pid 100), 2437 ms after the pod started
```

*Figure 2: The developer's pod is stopped. No pod runs; the workspace and the saved Rex state are
on S3 Files, and the volume is kept.*

![Inside the Amazon EKS cluster no pod runs. A note says stop.sh deleted the Sandbox, and that on SIGTERM Rex saved its sessions and the pod copied its state to .rex-data in the workspace on S3 Files. The persistent volume is kept with the Retain policy and points, as a static volume, at Amazon S3 Files, which holds the workspace and the saved state.](images/rex-stopped.png)

*Figure 3: The pod started again. A new pod on the same volume restores the Rex state before Rex
starts, and Rex resumes the coding CLIs in their panes.*

![The same layout as Figure 1, in a new Nitro sandbox pod on the same volume. Step 1: the saved state is restored from the workspace on S3 Files into the Rex state emptyDir at /data. Step 2: the Rex server resumes the coding CLIs, which are back in their CLI. The developer connects through ssh and port-forward as before, and the CLIs call Amazon Bedrock through Pod Identity.](images/rex-started-again.png)

The new pod has the same machine ID and SSH host key as the first one. Its Rex server restores
the saved sessions and resumes each CLI, and each pane is back in its own conversation:

```bash
kubectl exec -n rex rex-dev1 -c rex -- rex ls
echo "--- server log"
kubectl logs -n rex rex-dev1 -c rex | grep -E "restored saved sessions|resuming saved program"
for c in claude pi codex opencode; do
  echo "--- $c after start"
  kubectl exec -n rex rex-dev1 -c rex -- rex capture -s agent-$c | grep -v '^\s*$' | tail -10
done
```

<details><summary>Output (abridged: each pane's last lines)</summary>

```text
LABEL           ID
cli-new         ce997e
agent-claude    93f2dc
agent-pi        1df12d
agent-codex     429862
agent-opencode  a76c66
--- server log
2026/12/11 11:09:46 INFO  restored saved sessions command="rex server run" component=persist sessions=5 skipped_sessions=0 skipped_blocks=0 kept_blocks=0 from_build=1.0.1 clean_shutdown=true
2026/12/11 11:09:46 INFO  terminal: resuming saved program command="rex server run" program=opencode rule=opencode-continue shell=bash shell_kind=bash job=true
2026/12/11 11:09:46 INFO  terminal: resuming saved program command="rex server run" program=pi rule=pi shell=bash shell_kind=bash job=true
2026/12/11 11:09:46 INFO  terminal: resuming saved program command="rex server run" program=codex rule=codex-continue shell=bash shell_kind=bash job=true
2026/12/11 11:09:46 INFO  terminal: resuming saved program command="rex server run" program=claude rule=claude shell=bash shell_kind=bash job=true env=CLAUDE_CONFIG_DIR
--- claude after start
 ▐▛███▛█   Claude Code v2.1.341
▝▜██████▀  Sonnet 5.5 · Amazon Bedrock
 ▝▝   ▝▝   /workspace/app-claude
❯ Reply with the single word OTTER-claude.
● OTTER-claude
✻ Cogitated for 0s · done 11:07 AM
--- pi after start
 Reply with the single word OTTER-pi.
 OTTER-pi
/workspace/app-pi
↑4 ↓9 W2.2k CH0.0% $0.006 0.2%/1.0M (auto)  us.anthropic.claude-sonnet-5-5 • med
--- codex after start
› Reply with the single word OTTER-codex.
• OTTER-codex
  Worked for <1s • 11:07
  GPT-5.6 Terra default · /workspace/app-codex
--- opencode after start
  ┃  Reply with the single word OTTER-opencode.
     OTTER-opencode
     Build · Claude Sonnet 5.5 (US) · 4.0s · 7.1 tok/s
  /workspace/app-opencode                   7.3K (1%) · $0.02  ctrl+p commands
```

</details>

Look for `clean_shutdown=true` (Rex saved its sessions on SIGTERM), one `resuming saved program`
line per CLI, and each pane showing the reply it gave before the stop. The fifth session,
`cli-new`, is the Claude Code pane from Step 6.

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
  `POD_MEMORY` in `.env`), and the guest has 4 CPUs (`nproc`) and `MemTotal: 8375120 kB`. Right
  after the builds in Step 7 the Rex container used 459m CPU and 1773Mi, the Docker sidecar 1m and
  128Mi, and the guest had 7.6 GB available. To change the size, change the values, then `stop.sh`
  and `start.sh`.
- **The first start on a node pulls a large image.** The image is 4.74 GB unpacked and 2.04 GB
  compressed: the pod was Ready 219 seconds after the `Sandbox` was created on a node without
  the image, and 26 seconds after `start.sh` on a node that had it. After a change to one file in
  `image/`, the new image's pod was Ready 105 seconds after the `Sandbox` was created, on a node
  that had the previous image.
- **A CLI comes back to its conversation once it has one.** Claude Code and Pi come back to their
  own session; Codex and OpenCode come back to the most recent conversation in their folder. A
  Claude Code or Pi pane that was never given a prompt has no session to report, and comes back as
  a shell in the same folder.
- **Caches start empty after each start.** `/cache` is an `emptyDir`, so the first build after a
  start downloads its dependencies again. The workspace and each CLI's configuration and history
  are on S3 Files and carry over.
- **A stop that is not graceful loses the Rex changes since the start.** The pod saves the Rex
  state when it gets SIGTERM; see [Limitation: Rex state on S3 Files](#limitation-rex-state-on-s3-files).
- **This blueprint does not restrict where the pod can connect.** It has a network, so it
  reaches what any pod on the cluster reaches: Bedrock, package registries and anything else.
  To restrict it, see the [network policy](../../isolation/network-policy/README.md) blueprint.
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
sandbox.agents.x-k8s.io "rex-dev1" deleted from rex namespace
namespace "rex" deleted

== 3/6 the developer's volume
persistentvolume "rex-rex-dev1" deleted

== 4/6 the Pod Identity association and the role
  deleted Pod Identity association a-<id>
  deleted role rex-bedrock

== 5/6 the ECR repository
  deleted ECR repository rex

== 6/6 S3 Files: access point, mount targets, file system, security group, role, bucket
  file system fs-<id> still has data to export to the bucket; waiting

Everything the blueprint created is gone. agent-sandbox and the Amazon EFS CSI driver stay.
```

agent-sandbox and the Amazon EFS CSI driver stay installed, because other blueprints share
them. If this is the last blueprint you ran, follow the
[hello sandbox](../../getting-started/hello-sandbox/README.md#clean-up) clean up to remove the
cluster.

## Limitation: Rex state on S3 Files

Rex makes one hard link in its state directory, when it first creates `host-id`, and S3 Files
does not support hard links, so a Rex server with its state directory on S3 Files saves no
sessions. This blueprint keeps the live state on a local `emptyDir`, restores it from S3 Files
before Rex starts and saves it back on SIGTERM, so a stop that is not graceful loses what changed
since the pod started. [Rex state on a file system without hard links](rex-state-on-s3-files.md)
has the details, the trace and the state files.
