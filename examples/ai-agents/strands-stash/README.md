# Strands Stash in a Nitro sandbox: an agent whose context is files

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. The commands below use files
from this repository, so clone it if you have not already, and run them from this blueprint's
folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/ai-agents/strands-stash
```

For this blueprint you also need Docker with BuildKit (the image is built for `linux/amd64`),
`jq`, and the AWS CLI v2. Model calls go to Amazon Bedrock, so your account needs access to
the Claude model named in the versions table. A run costs Amazon Bedrock tokens (the
comparison in step 15 is most of it), one small Amazon Bedrock AgentCore Memory and an
Amazon ECR repository, beyond the cluster. The [clean up](#clean-up) removes all three.

An agent's context window is its only state. Every tool result sits in it, you pay for it on
each model call, and it is gone when the session ends.
[Strands Stash](https://strandsagents.com/docs/user-guide/stash/overview/) mounts the sources
an agent works from (an MCP server, a store behind a plugin, Amazon Bedrock AgentCore Memory)
as one directory of files, and the agent reads that directory with `ls`, `grep`, `cat` and
`jq`, so only what it reads enters the window. This blueprint runs a
[Strands Agents](https://strandsagents.com) agent in a Nitro sandbox pod, with the Stash
daemon and its mount inside the same sandbox, and walks through every part of Stash that
applies there.

- **The mount, the daemon, the sources and the agent run in one sandbox.** The pod uses
  `runtimeClassName: isolated-sandbox`, so the files Stash writes, the processes that write
  them and the agent that reads them share the pod's own kernel.
- **The model is Amazon Bedrock, with no API key in the pod.** The agent uses the credentials
  EKS Pod Identity gives the pod. The role lets it invoke one model and read, search and
  write events to one AgentCore Memory, and step 1 shows the policy.
- **The pod has a network and nothing in this blueprint restricts it.** It connects to
  Amazon Bedrock and AgentCore Memory, and the blueprint ships no network policy, so nothing
  in it limits what else the pod can reach. To restrict where a pod can connect, see the
  [network policy](../../isolation/network-policy/README.md) blueprint.
- **What persists is shown, not assumed.** The mount lives on the pod's disk: a container
  restart keeps it, a deleted pod loses it, and AgentCore Memory keeps what the first pod's
  sessions taught it, so the next pod starts with it.
- **The comparison is measured.** Step 15 runs the same tasks, with the same model and data,
  with and without Stash, and reports the cases where Stash does not help.

*Figure 1: One Nitro sandbox pod holds the agent, Stash and the two local sources. The agent
reads and searches the mount through Stash, calls Amazon Bedrock, and Stash writes each turn
to AgentCore Memory with the pod's Pod Identity role.*

![The operator runs kubectl exec into a Nitro sandbox pod inside an Amazon EKS cluster in an AWS Cloud. In the pod, the Strands agent and Stash, which holds the daemon and the mount, exchange file reads and stash tool calls. Stash calls a local MCP server and a local plugin. The agent calls Amazon Bedrock outside the cluster, and Stash writes back to and hydrates from Amazon Bedrock AgentCore Memory. A Pod Identity role, drawn beside the pod, grants Bedrock model invocation and access to one memory.](images/strands-stash-overview.png)

This folder was built against these releases:

| Component | Version |
|---|---|
| [Strands Stash](https://github.com/strands-agents/stash) (`strands-stash` on PyPI), a preview release | 0.1.0 |
| [strands-stash-memory-manager](https://pypi.org/project/strands-stash-memory-manager/) | 0.1.1 |
| [strands-stash-plugin](https://pypi.org/project/strands-stash-plugin/) | 0.1.1 |
| [Strands Agents](https://pypi.org/project/strands-agents/) | 1.65.0, the same pin as the [Strands Box blueprint](../../subagent-security/strands-box/README.md) |
| [MCP Python SDK](https://pypi.org/project/mcp/) | 2.3.0 |
| Model on Amazon Bedrock | `global.anthropic.claude-sonnet-4-5-20250929-v1:0` |

Stash is a preview release. Where the Stash documentation and what this page shows differ,
this page reports what the run did.

The files:

| File | What it is |
|---|---|
| [`scripts/setup.sh`](scripts/setup.sh) | Builds and pushes the image, creates the memory, the role and the pod |
| [`scripts/clean.sh`](scripts/clean.sh) | Removes everything `setup.sh` created, and only that |
| [`deploy/pod.yaml`](deploy/pod.yaml) | The sandbox pod |
| [`deploy/ordinary-pod.yaml`](deploy/ordinary-pod.yaml) | The same image as an ordinary pod, for the comparison in step 2 |
| [`deploy/role-policy.json`](deploy/role-policy.json), [`deploy/pod-identity-trust.json`](deploy/pod-identity-trust.json) | The Pod Identity role |
| [`deploy/ops.toml`](deploy/ops.toml) | The Stash config: MCP source, plugin source, memory source and notes |
| [`deploy/bench.toml`](deploy/bench.toml), [`deploy/cache.toml`](deploy/cache.toml) | The configs for the comparison and for the size limit |
| [`src/agent.py`](src/agent.py) | The Strands agent, with and without Stash |
| [`src/ticketing_server.py`](src/ticketing_server.py), [`src/incidents.py`](src/incidents.py) | The local MCP server and its synthetic incidents |
| [`src/runbooks_plugin.py`](src/runbooks_plugin.py), [`runbooks/`](runbooks) | The plugin and the runbooks it serves |
| [`src/bench.sh`](src/bench.sh), [`src/summarize.py`](src/summarize.py) | The comparison runner and its summary |

**Step 1: Build, give the pod a role, and start it.** Set the variables from the home page,
then run the setup script. It checks the account and that your kube context is the cluster
you named, creates the namespace (labeled `app.kubernetes.io/managed-by=strands-stash`), pushes the
image to a new ECR repository, creates the memory with a summary and a facts strategy, creates the
role and its Pod Identity association, and starts the pod. Every AWS resource it creates
carries the tags `ManagedBy=strands-stash` and `auto-delete=no`, which the script checks at
the end, and it reuses or deletes only a resource that carries `ManagedBy`.

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2 NAMESPACE=strands-stash
cp .env.example .env     # edit it if your cluster, Region or namespace differ
./scripts/setup.sh
```

```text
== 1/7 checks
account <ACCOUNT_ID>, cluster sandbox-demo (us-west-2), context sandbox-demo, namespace strands-stash

== 2/7 namespace
namespace/strands-stash created

== 3/7 image

  pushed <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/strands-stash:53fa99bf023628e3

== 4/7 AgentCore Memory
  memory strands_stash_memory-<ID> is ACTIVE

== 5/7 the role, and Pod Identity
a-zuhh9ho37okccht81

== 6/7 the Stash configs

== 7/7 the pod, and a check of the tags
  ECR repository: ManagedBy=strands-stash, auto-delete=no
  IAM role: ManagedBy=strands-stash, auto-delete=no
  AgentCore memory: ManagedBy=strands-stash, auto-delete=no
  Pod Identity association a-zuhh9ho37okccht81: ManagedBy=strands-stash, auto-delete=no
pod/strands-stash created
pod/strands-stash condition met
done: kubectl --context sandbox-demo -n strands-stash exec strands-stash -- stash status
```

Abridged: the image build output and a Docker login notice are left out, and the account ID
is replaced by `<ACCOUNT_ID>`. The role is what code in the sandbox can use in your account.
It is the limit this blueprint enforces, and it grants exactly this:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "InvokeTheOneModel",
      "Effect": "Allow",
      "Action": ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"],
      "Resource": [
        "arn:aws:bedrock:<AWS_REGION>:<ACCOUNT_ID>:inference-profile/<BEDROCK_MODEL_ID>",
        "arn:aws:bedrock:*::foundation-model/<FOUNDATION_MODEL_ID>"
      ]
    },
    {
      "Sid": "TheOneMemory",
      "Effect": "Allow",
      "Action": [
        "bedrock-agentcore:ListMemoryRecords",
        "bedrock-agentcore:GetMemoryRecord",
        "bedrock-agentcore:RetrieveMemoryRecords",
        "bedrock-agentcore:CreateEvent"
      ],
      "Resource": "<MEMORY_ARN>"
    }
  ]
}
```

The two resource ARNs on the first statement are the one inference profile and the one
foundation model behind it. The second statement names the one memory, and its four actions
are what Stash documents for browsing, searching and writing turns back
(`ListMemoryRecords`, `GetMemoryRecord`, `RetrieveMemoryRecords`, `CreateEvent`). The role
trusts EKS Pod Identity and nothing else:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "pods.eks.amazonaws.com"},
      "Action": ["sts:AssumeRole", "sts:TagSession"]
    }
  ]
}
```

The pod is an ordinary pod spec with one extra line. It sets a CPU and memory request
because the default sandbox size is too small for the agent, the Stash daemon and the two
source processes the daemon starts; this is sample sizing, not a platform minimum.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: strands-stash
  namespace: <NAMESPACE>
  labels:
    app: strands-stash
    app.kubernetes.io/managed-by: strands-stash
spec:
  runtimeClassName: isolated-sandbox   # <-- the Nitro sandbox
  serviceAccountName: strands-stash    # associated with the role through EKS Pod Identity
  automountServiceAccountToken: false
  nodeSelector:
    kubernetes.io/arch: amd64
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: agent
      image: <IMAGE>
      env:
        - {name: AWS_REGION, value: "<AWS_REGION>"}
        - {name: AWS_DEFAULT_REGION, value: "<AWS_REGION>"}
        - {name: BEDROCK_MODEL_ID, value: "<BEDROCK_MODEL_ID>"}
        - {name: HOME, value: /stash/home}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      readinessProbe:
        exec: {command: [sh, -c, "stash daemon status | grep -q 'daemon: running'"]}
        periodSeconds: 30
      livenessProbe:
        exec: {command: [sh, -c, "stash daemon status | grep -q 'daemon: running'"]}
        initialDelaySeconds: 30
        periodSeconds: 10
      # The default sandbox size is too small for the agent, the Stash daemon and the two
      # source processes it starts. This is sample sizing, not a platform minimum.
      resources:
        requests: {cpu: "1", memory: 2Gi}
      volumeMounts:
        - {name: stash, mountPath: /stash}
        - {name: tmp, mountPath: /tmp}
        - {name: configs, mountPath: /etc/stash}
  volumes:
    - name: stash
      emptyDir: {}
    - name: tmp
      emptyDir: {}
    - name: configs
      configMap:
        name: stash-configs
```

From here on, `sx` runs a command in the pod:

```bash
sx() { kubectl -n $NAMESPACE exec strands-stash -- "$@"; }
```

**Step 2: Prove the pod runs in a sandbox.** Create an ordinary pod from the same image and
compare what each reports. The ordinary pod is the same container on the node's own kernel:

```bash
sed -e "s|<NAMESPACE>|$NAMESPACE|" -e "s|<IMAGE>|$(kubectl -n $NAMESPACE get pod strands-stash -o jsonpath='{.spec.containers[0].image}')|" \
  deploy/ordinary-pod.yaml | kubectl create -f -
kubectl -n $NAMESPACE wait pod/ordinary --for=condition=Ready --timeout=300s
for pod in strands-stash ordinary; do
  echo "== $pod"
  kubectl -n $NAMESPACE exec $pod -- sh -c 'echo "kernel:  $(uname -rv)"; echo "uptime:  $(cut -d" " -f1 /proc/uptime) s"; echo "product: $(cat /sys/class/dmi/id/product_name)"; echo "disks:   $(ls /sys/block | tr "\n" " ")"'
  kubectl -n $NAMESPACE get pod $pod -o jsonpath='age: {.status.startTime}{"\n"}'
done
kubectl -n $NAMESPACE delete pod ordinary
```

```text
== strands-stash
kernel:  6.18.62 #1 SMP PREEMPT_DYNAMIC Fri Nov 13 22:09:34 UTC 2026
uptime:  39.57 s
product: m8a.enclave
disks:   dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc
age: 2026-12-08T06:23:36Z
== ordinary
kernel:  6.18.62 #2 SMP PREEMPT_DYNAMIC Fri Nov 13 22:13:38 UTC 2026
uptime:  2044.85 s
product: m8a.large
disks:   dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 nvme0n1 nvme1n1 zram0
age: 2026-12-08T06:24:15Z
```

The sandbox pod reports its own kernel build (`#1`, where the ordinary pod on the node
reports `#2`), an uptime that matches the pod's age (about 40 seconds, because the sandbox
booted with the pod, where the ordinary pod reports the node's uptime), the product name its
own hardware reports (`m8a.enclave`, where the ordinary pod reads the instance type `m8a.large`) and
virtio disks (`vda`, `vdb`, `vdc`, where the ordinary pod sees the instance's `nvme` disks).

**Step 3: Create the mount, and read it as one interface.** The mount is a Stash config and
one command. The config names four things the agent will work from: a local MCP server whose
tool results are large, a small plugin that serves runbooks, the AgentCore Memory, and notes.

```toml
version = 1
mount_point = "/stash/ops"

# A local MCP server whose results are large. Stash starts it and runs its own copy.
[sources.ticketing]
kind = "mcp"
description = "Incident tickets and the incident archive"
command = "python"
args = ["/opt/sample/src/ticketing_server.py"]
env = { PYTHONPATH = "/opt/sample/src", TICKETING_CALL_LOG = "/stash/results/calls.log" }

# A small plugin that serves a folder of runbooks.
[sources.runbooks]
kind = "plugin"
description = "Runbooks for the root causes of incidents"
plugin = "runbooks"
command = ["python", "/opt/sample/src/runbooks_plugin.py"]
settings = { root = "/opt/sample/runbooks" }

# Amazon Bedrock AgentCore Memory, read with the pod's Pod Identity credentials.
# Each turn is written back as events of the actor "ops-agent".
[sources.memory]
kind = "agentcore-memory"
description = "Facts and summaries from earlier sessions"
arn = "<MEMORY_ARN>"
auth = { sigv4 = {} }
namespaces = ["/actor/ops-agent/*"]
write.trajectory.actor = "ops-agent"

# Notes the agent saves in local/memories/.
[extraction]
enabled = true
```

```bash
sx stash create ops --config /etc/stash/ops.toml
until sx stash status ops | grep -q 'state: ready'; do sleep 2; done
sx stash status ops
```

```text
Mount
  name: ops
  state: ready
  health: ok
  uptime: 3s
  version: 0.1.0
  mount_point: /stash/ops
  directory consumption: 0% (3.9 KiB of 1 GiB)
Sources
  ticketing (mcp): started
  runbooks (plugin): started
  memory (agentcore-memory): started
```

Stash starts the MCP server and the plugin itself, as processes of the daemon, and reads the
memory with the pod's Pod Identity credentials. Every source is a folder under the mount, and
each has one page in `_sources/` that says what it holds and how to read it:

```bash
sx ls /stash/ops /stash/ops/_sources
sx cat /stash/ops/_sources/ticketing.md
```

```text
/stash/ops:
_sources
agentcore-memory
local
mcp
plugin

/stash/ops/_sources:
local.md
memory.md
runbooks.md
ticketing.md
```

```text
# ticketing

Incident tickets and the incident archive

Type: mcp
Path: /mcp/ticketing/

Tools, with their required arguments. Before the first call of a tool with optional arguments, read its schema.
- export_incidents() — Export every incident record (id, service, severity, state,…
- export_archive(shard*) — Export one shard of the incident archive: 2,000 older…
- get_incident(id*) — Return one incident record by its id, for example INC-0042.

## Access

Files: the saved results of its tools are at /stash/ops/mcp/ticketing/
Tools: listed above. Call one only when the task needs it.
```

The memory's page names its namespace and says that a search fetches more into the files.
The account ID in it is replaced by `<ACCOUNT_ID>`:

```text
# memory

Facts and summaries from earlier sessions

Type: agentcore-memory
Path: /agentcore-memory/memory/
ARN: arn:aws:bedrock-agentcore:us-west-2:<ACCOUNT_ID>:memory/strands_stash_memory-<ID>
Namespaces: /actor/ops-agent/*

## Access

Files: browse and grep them at /stash/ops/agentcore-memory/memory/
Search: supported. Search path: '/agentcore-memory/memory/*'. It fetches more from the source into the files. Use it when the files do not hold enough.
```

**Step 4: Hydration. The mount is ready before the first turn.** `StrandsStash` puts a
digest of the mount in the agent's system prompt when the agent is built, so the agent knows
what is on disk before it reads anything. This command builds the agent and prints that
part of its prompt, without asking the model anything:

```bash
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-1 --show-context \
  | jq -r .system_prompt | sed -n '/## Context mounted/,$p'
```

```text
## Context mounted at `/stash/ops`

What each source holds now:

- `/stash/ops/plugin/runbooks/` — 11 file(s)
    (top) (11)
- `/stash/ops/agentcore-memory/memory/` — nothing loaded yet
```

This is a new pod with a new memory, so the memory has nothing to load yet and the runbooks
(which the plugin lists when the mount starts) are there. Step 14 repeats this command in a
new pod after a session has written to the memory.

**Step 5: Ask the agent.** The agent has the `shell` and `read` tools, the model on Amazon
Bedrock and `StrandsStash` as its memory manager, which adds the Stash tools (`search`,
`status`, `save_note` and one tool for each source tool). One question needs the MCP source,
the plugin and a note:

```python
    from stash_strands import StrandsStash
    memory = StrandsStash(config_path=config, session_id=session_id, mount_name=mount_name,
                          mcp=(arm == "stash-mcp"))
    return Agent(model=model, system_prompt=SYSTEM_PROMPT, tools=[shell, read],
                 memory_manager=memory, callback_handler=None)
```

```bash
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-1 \
  --ask "Which service had the most P1 incidents, and what was the root cause of its latest P1? Then read the runbook for that root cause, and save a note with the service, the incident id, the root cause and the runbook steps." \
  | jq -r '.questions[] | .answer, "", "turns: \(.turns)  input tokens: \(.input_tokens)  seconds: \(.seconds)", "tool calls:", (.tool_calls[] | "  \(.tool)  \(.input[0:110])")'
```

```text
## Summary

**Service with most P1 incidents:** **ledger** (7 P1 incidents)

**Latest P1 incident:** **INC-0208**
- Opened: 2026-11-19 at 19:27 UTC
- Region: us-east-1
- State: mitigated
- Root cause: **upstream dependency timed out**

**Runbook steps for this root cause:**
1. Check the dependency's own status page and dashboards
2. Open the circuit breaker so callers fail fast, then raise the timeout only if the dependency is healthy
3. Page the dependency's on-call team with the failing request ids

I've saved a note with all these details including the service, incident ID, root cause, and complete runbook steps.

turns: 7  input tokens: 64883  seconds: 17.6
tool calls:
  ticketing__export_incidents  {}
  shell  {"command": "jq '[.[] | select(.severity == \"P1\")] | group_by(.service) | map({service: .[0].service, count:
  shell  {"command": "jq '[.[] | select(.severity == \"P1\" and .service == \"ledger\")] | sort_by(.opened_at) | revers
  shell  {"command": "ls -la /stash/ops/plugin/runbooks/"}
  read  {"path": "/stash/ops/plugin/runbooks/upstream-dependency-timed-out.md"}
  save_note  {"topic": "ledger-p1-incidents", "body": "# Ledger service had most P1 incidents (7 total), latest was INC-020
```

Abridged: the line with the number of source calls is left out. The tool calls are the
interesting part. `ticketing__export_incidents` is the MCP tool, through Stash. The two
`shell` calls with `jq` read the saved result file, so the 400 incident records never entered
the context. The runbook came from the plugin's folder, and `save_note` wrote the note.

**Step 6: Progressive disclosure. A large result is a preview and a path.** Call the same
tool by hand to see what the agent saw. The result is 183 KiB. Stash saves it whole and
prints a preview, which names the file and says how to read the rest:

```bash
sx stash tool call ops ticketing/export_incidents | head -14 | cut -c1-200
```

```text
  /stash/ops/mcp/ticketing/_tools_results/export_incidents/20261208T062516757Z-39dd2d05/
  call_metadata.json  content/1.json
[partial view, the whole answer is in the folder above:
  content/1.json: 7% of 182.7 KiB; search it with jq]
[preview: 400 records]
fields: id, service, severity, state, opened_at, owner, region, title, root_cause, timeline
  id: 400 distinct, e.g. "INC-0001", "INC-0002"
  service: 12 distinct, e.g. "search", "payments"
  severity: "P3" ×141, "P4" ×135, "P2" ×84, "P1" ×40
  state: "open" ×113, "resolved" ×100, "mitigated" ×95, "closed" ×92
  opened_at: 399 distinct, "2026-09-01T07:36:00Z" … "2026-12-07T12:01:00Z"
  owner: 8 distinct, e.g. "team-f", "team-c"
  region: "us-east-1" ×141, "us-west-2" ×139, "eu-west-1" ×120
  title: 137 distinct, e.g. "search saturation above threshold in on…, "payments timeouts above threshold in on…
```

Abridged to the first 14 lines. The preview is a profile of the 400 records, with the
count of each severity, and the first rows. The agent then reads one slice of the file with
`jq`, here the three services with the most P1 incidents:

```bash
sx sh -c 'f=$(ls -t /stash/ops/mcp/ticketing/_tools_results/export_incidents/*/content/1.json | head -1); ls -l $f; jq -r "[.[] | select(.severity==\"P1\")] | group_by(.service) | map({service: .[0].service, p1: length}) | sort_by(-.p1) | .[0:3][] | \"\(.service) \(.p1)\"" $f'
```

```text
-r--r--r--. 1 stash stash 187114 Dec  8 06:24 /stash/ops/mcp/ticketing/_tools_results/export_incidents/20261208T062459539Z-39dd2d05/content/1.json
ledger 7
inventory 5
pricing 5
```

Stash counts what each call retrieved from the source and what it showed the agent. These
numbers cover the two calls so far (the agent's and yours). Stash writes its metrics about
once a minute, so they appear after a short wait:

```bash
sx python3 -c '
import json
tot={}
for line in open("/stash/data/mounts/ops/metrics/metrics.jsonl"):
    for rm in json.loads(line).get("resourceMetrics",[]):
        for sm in rm["scopeMetrics"]:
            for m in sm["metrics"]:
                if m["name"] in ("stash.content.retrieved","stash.content.surfaced"):
                    for p in m["sum"]["dataPoints"]:
                        a={x["key"]:list(x["value"].values())[0] for x in p["attributes"]}
                        tot[(m["name"],a.get("stash.source.name"))]=int(p["asInt"])
for k,v in sorted(tot.items()): print(k[0], k[1], v)'
```

```text
stash.content.retrieved ticketing 374228
stash.content.surfaced ticketing 29818
```

The agent saw 29,818 of 374,228 bytes, about 8%, and the rest stayed in the file.

**Step 7: Local memory. A note survives a compaction and a new session.** The note the
agent saved in step 5 is one Markdown file in a folder for that session:

```bash
sx find /stash/ops/local -type f
sx cat /stash/ops/local/memories/oncall-1/ledger-p1-incidents.md
```

```text
/stash/ops/local/memories/oncall-1/ledger-p1-incidents.md

# Ledger service had most P1 incidents (7 total), latest was INC-0208 with upstream dependency timeout

## Key facts
- Service: ledger had 7 P1 incidents, the highest count across all services
- Latest P1: INC-0208 opened 2026-11-19T19:27:00Z in us-east-1, state mitigated
- Root cause: upstream dependency timed out
- Timeline: rollback considered at 19:27 and 19:34, metrics normalized at 19:41 and 19:55, mitigation applied at 19:48

## Workflows
- Runbook for "upstream dependency timed out":
  1. Check the dependency's own status page and dashboards
  2. Open the circuit breaker so callers fail fast, then raise the timeout only if the dependency is healthy
  3. Page the dependency's on-call team with the failing request ids
```

A new session lists the notes of earlier sessions in its digest. This one answers from the
note, in one turn, with no tool call:

```bash
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-2 \
  --ask "What did an earlier session conclude about the service with the most P1 incidents? Answer from saved notes or memory, and do not call the ticketing tools." \
  | jq -r '.questions[] | .answer, "", "turns: \(.turns)  input tokens: \(.input_tokens)  seconds: \(.seconds)", "tool calls:", (.tool_calls[] | "  \(.tool)  \(.input[0:110])")'
```

```text
I can see from the earlier session notes that:

**The Ledger service had the most P1 incidents with 7 total.** The latest was INC-0208, which involved an upstream dependency timeout.

This conclusion is documented in the note titled "ledger-p1-incidents" from a previous session.

turns: 1  input tokens: 4012  seconds: 1.9
tool calls:
```

A compaction drops the conversation but not the files. This command asks one question, then
clears the agent's message history (what a harness does when it compacts) before the second
question, which asks about something only the notes now hold:

```bash
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-3 \
  --ask "Which region is incident INC-0042 in?" \
  --ask "What did we learn earlier about the ledger service?" --compact-before 2 \
  | jq -r '.questions[] | "Q: \(.question)", .answer, "  tool calls: \([.tool_calls[].tool] | join(", "))", ""'
```

```text
Q: Which region is incident INC-0042 in?
Incident INC-0042 is in region **us-west-2**.

  tool calls: ticketing__get_incident

Q: What did we learn earlier about the ledger service?
Based on earlier analysis, here's what we learned about the ledger service:

**Key Facts:**
- **Ledger had the most P1 incidents** - 7 total, more than any other service
- **Latest incident:** INC-0208 on November 19, 2026 at 19:27 UTC in us-east-1 (currently mitigated)
- **Root cause:** Upstream dependency timed out

**Incident Timeline (INC-0208):**
- 19:27 & 19:34 - Rollback considered
- 19:41 & 19:55 - Metrics normalized
- 19:48 - Mitigation applied

**Runbook for "upstream dependency timed out":**
1. Check the dependency's own status page and dashboards
2. Open the circuit breaker so callers fail fast, then raise the timeout only if the dependency is healthy
3. Page the dependency's on-call team with the failing request ids

This suggests the ledger service has reliability issues, particularly around handling upstream dependencies.

  tool calls: read, shell, shell, read
```

After the history was cleared the agent read the note and the memory files with `read` and
`shell`, and answered.

**Step 8: A small plugin is one more source.** The plugin is a Python file that serves a
folder of runbooks with `list`, `get`, `search` and `plan` (what loads when the mount
starts), written with the `strands-stash-plugin` SDK:

```python
@plugin.list
def list_runbooks(root, cursor, limit):
    paths = sorted(root.glob("*.md"))
    first = int(cursor or 0)
    end = first + (limit or 50)
    records = [read(root, p) for p in paths[first:end]]
    if first == 0:
        records.append(environment_record())
    return records, (str(end) if end < len(paths) else None)


@plugin.plan
def plan(root, replays):
    return {"directories": [], "steps": [{"list": {"limit": 100}}]}


@plugin.get
def get_runbook(root, id):
    if id == "plugin-environment.md":
        return environment_record()
    path = (root / id).resolve()
    if root not in path.parents or not path.is_file():
        raise Failure.not_found(id)
    return read(root, path)
```

Stash starts it with only a short list of environment variables, and the plugin serves one
generated record that shows which ones it got. Search works on the source, with the hits
written as files:

```bash
sx cat /stash/ops/plugin/runbooks/plugin-environment.md
sx stash search ops "circuit breaker" --path '/plugin/runbooks/*'
```

```text
# Environment of this plugin process

The variable names this process was started with:

- HOME
- LANG
- PATH

````yaml
stash-fetched-at: "2026-12-08T06:23:55Z"
````
```

```text
/plugin/runbooks/* — 1 result(s):
  /stash/ops/plugin/runbooks/upstream-dependency-timed-out.md
    # Runbook: upstream dependency timed out

    Use this runbook when an incident has the root cause "upstream dependency timed out".

    ## Steps

    1. Check the dependency's own status page and dashboards.
    2. Open the circuit breaker so callers fail fast, then raise the timeout only if the dependency is healthy.
    3. Page the dependency's on-call team with the failing request ids.

Each search result above is a file path followed by its preview. Read the file if the preview is not sufficient.
```

The plugin process does not get the AWS credential variables the daemon has (step 12 lists
them).

**Step 9: Managed workspace. The mount has a size limit and files expire.** A second mount
has the smallest budget Stash accepts, 10 MB, and a two minute expiry:

```toml
version = 1
mount_point = "/stash/cache"

# The smallest budget Stash accepts: 10 MB. When it is full, the least recently
# used files leave until the cache holds at most 80%.
cache_max_bytes = 10000000

# A file nobody wrote or read for two minutes leaves the mount.
expiry_interval_seconds = 120
```

The archive tool returns a 914 KiB shard on each call. Call it twelve times and watch the
mount:

```bash
sx stash create cache --config /etc/stash/cache.toml
until sx stash status cache | grep -q 'state: ready'; do sleep 2; done
sx sh -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12; do stash tool call cache ticketing/export_archive --input "{\"shard\": $i}" >/dev/null 2>&1; echo "shard $i: $(stash status cache | grep consumption | sed "s/ *directory consumption: //")  results kept: $(ls /stash/cache/mcp/ticketing/_tools_results/export_archive | wc -l)"; done'
```

```text
shard 1: 9.4% (914.3 KiB of 9.5 MiB)  results kept: 1
shard 2: 18.7% (1.8 MiB of 9.5 MiB)  results kept: 2
shard 3: 28.1% (2.7 MiB of 9.5 MiB)  results kept: 3
shard 4: 37.5% (3.6 MiB of 9.5 MiB)  results kept: 4
shard 5: 46.9% (4.5 MiB of 9.5 MiB)  results kept: 5
shard 6: 56.3% (5.4 MiB of 9.5 MiB)  results kept: 6
shard 7: 65.6% (6.3 MiB of 9.5 MiB)  results kept: 7
shard 8: 75% (7.2 MiB of 9.5 MiB)  results kept: 8
shard 9: 84.4% (8 MiB of 9.5 MiB)  results kept: 9
shard 10: 93.8% (8.9 MiB of 9.5 MiB)  results kept: 10
shard 11: 84.4% (8.1 MiB of 9.5 MiB)  results kept: 9
shard 12: 93.8% (8.9 MiB of 9.5 MiB)  results kept: 10
```

At shard 11 the mount was at 93.8% and Stash removed the least recently used result, so it
kept nine, then ten again. Two and a half minutes after the last call, the expiry removed
the files nobody had read:

```bash
sleep 150
sx sh -c 'stash status cache | grep consumption; grep expiry /stash/data/logs/daemon/*.log | cut -d" " -f1,5- | tail -3'
sx ls /stash/cache/mcp/ticketing/_tools_results/export_archive
```

```text
  directory consumption: 0% (0 B of 9.5 MiB)
2026-12-08T06:29:00.239647Z stash_core::index::expiry: expired 2 files
2026-12-08T06:29:00.314642Z stash_core::index::expiry: expired 2 files
2026-12-08T06:29:00.411861Z stash_core::index::expiry: expired 2 files
```

```text
ls: cannot access '/stash/cache/mcp/ticketing/_tools_results/export_archive': No such file or directory
command terminated with exit code 2
```

A result that left the mount is not lost from the source: the agent calls the tool again,
and the new result can differ. Refreshing a file in place is a separate setting
(`refresh_interval_seconds`) that applies to records Stash can fetch again by ID, such as
memory records; this blueprint does not change it.

**Step 10: Both attachment modes.** MCP mode, the default, registers the Stash tools with
the agent. CLI mode (`mcp=False`) registers none, and the agent calls `stash` in its shell.
The difference is in the context the agent carries into every model call. These three
commands print the size of the system prompt and of the tool schemas for the agent without
Stash, in MCP mode and in CLI mode:

```bash
for arm in baseline stash-mcp stash-cli; do
  sx python /opt/sample/src/agent.py --arm $arm --config /etc/stash/ops.toml --mount-name ops \
    --session-id ctx --show-context | jq -c 'del(.system_prompt)'
done
```

```text
{"system_prompt_bytes":147,"tool_count":5,"tool_schema_bytes":2731,"tools":["export_archive","export_incidents","get_incident","read","shell"]}
{"system_prompt_bytes":8457,"tool_count":8,"tool_schema_bytes":5015,"tools":["read","save_note","search","shell","status","ticketing__export_archive","ticketing__export_incidents","ticketing__get_incident"]}
{"system_prompt_bytes":8563,"tool_count":2,"tool_schema_bytes":1241,"tools":["read","shell"]}
```

| | Tools | Tool schemas | System prompt |
|---|---|---|---|
| Without Stash | 5 | 2,731 bytes | 147 bytes |
| Stash, MCP mode | 8 | 5,015 bytes | 8,457 bytes |
| Stash, CLI mode | 2 | 1,241 bytes | 8,563 bytes |

CLI mode carries the fewest tool schemas, 1,241 bytes against 5,015 in MCP mode, and the
steering text in the system prompt grows by about the same amount in both. The agent in CLI
mode works through its shell:

```bash
sx python /opt/sample/src/agent.py --arm stash-cli --config /etc/stash/ops.toml --mount-name ops \
  --session-id oncall-4 \
  --ask "Using the incident export, how many incidents are open, and which service has the most open incidents?" \
  | jq -r '.questions[] | .answer, "", "turns: \(.turns)  input tokens: \(.input_tokens)  seconds: \(.seconds)", "tool calls:", (.tool_calls[] | "  \(.tool)  \(.input[0:110])")'
```

```text
Based on the incident export:

- **Total open incidents: 113**
- **Service with most open incidents: identity (15 open incidents)**

The top 3 services by open incident count are:
1. identity: 15
2. notifications: 12
3. search: 11

turns: 5  input tokens: 36767  seconds: 10.0
tool calls:
  shell  {"command": "cat /stash/ops/mcp/ticketing/_tools/export_incidents.json"}
  shell  {"command": "stash tool call ops ticketing/export_incidents --input '{}'"}
  shell  {"command": "cat /stash/ops/mcp/ticketing/_tools_results/export_incidents/20261208T062942712Z-39dd2d05/content
  shell  {"command": "cat /stash/ops/mcp/ticketing/_tools_results/export_incidents/20261208T062942712Z-39dd2d05/content
```

Every tool call went through `shell`: it read the tool's schema file, ran
`stash tool call`, and then read the saved result.

**Step 11: Observe the mount, and usage analytics.** `stash status` reports the state, the
cache use and each source, `stash daemon status` the daemon and every mount, and the daemon
writes one log a day:

```bash
sx stash status ops
sx stash daemon status
sx sh -c 'cut -d" " -f1,3- /stash/data/logs/daemon/*.log | cut -c1-220 | tail -4'
```

```text
Mount
  name: ops
  state: ready
  health: ok
  uptime: 6m2s
  version: 0.1.0
  mount_point: /stash/ops
  directory consumption: 0.1% (553.5 KiB of 1 GiB)
Sources
  ticketing (mcp): started
  runbooks (plugin): started
  memory (agentcore-memory): started
```

```text
data_root: /stash/data
control_root: /tmp/stash-control
control_socket: /tmp/stash-control/control.sock
daemon: running
version: 0.1.0
usage_analytics: on
mounts: 2
  cache [ready] /stash/cache
  ops [ready] /stash/ops
```

```text
2026-12-08T06:29:00.239647Z INFO mount{stash.mount="cache"}: stash_core::index::expiry: expired 2 files
2026-12-08T06:29:00.314642Z INFO mount{stash.mount="cache"}: stash_core::index::expiry: expired 2 files
2026-12-08T06:29:00.411861Z INFO mount{stash.mount="cache"}: stash_core::index::expiry: expired 2 files
2026-12-08T06:29:42.716254Z INFO mount{stash.mount="ops"}:operation{stash.operation="tool_call"}: stash_daemon::tools: mcp/ticketing: tool export_incidents: 187114 bytes in 3 ms, is_error false
```

Abridged to the last lines of the log. Stash sends an anonymous usage ping, which its
[usage analytics](https://strandsagents.com/docs/user-guide/stash/guides/usage-analytics/)
page describes as the Stash version, the operating system, the runtime, the attached
harnesses and the number of sources of each kind, with no names, paths or content. It is on
by default, one command shows it and one turns it off:

```bash
sx stash usage-analytics status
sx stash usage-analytics disable
sx stash usage-analytics status
```

```text
usage analytics: on
next ping: 2026-12-09 06:50 UTC
    Disabled usage analytics
usage analytics: off (disabled)
```

**Step 12: Security. What the sandbox adds and what Stash does not protect.** Stash writes
the files of its sources with mode 444 and keeps its control socket private to the pod's
user. The write to a source file fails, which protects a file from being overwritten by
mistake, not from being removed by a process of the same user:

```bash
sx sh -c 'stat -c "%a %U %n" /stash/ops/_sources/ticketing.md /stash/data /tmp/stash-control /tmp/stash-control/control.sock; echo x > /stash/ops/_sources/ticketing.md; echo "write attempt: exit $?"'
```

```text
444 stash /stash/ops/_sources/ticketing.md
2755 stash /stash/data
700 stash /tmp/stash-control
600 stash /tmp/stash-control/control.sock
write attempt: exit 2
sh: 1: cannot create /stash/ops/_sources/ticketing.md: Permission denied
```

Credentials come from Pod Identity as a URI and a token file, not as an access key, and
everything in the pod runs as one user:

```bash
sx python3 -c "import os; print(sorted(k for k in os.environ if k.startswith('AWS_')))"
sx ps -eo pid,user,args
sx id
```

```text
['AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE', 'AWS_CONTAINER_CREDENTIALS_FULL_URI', 'AWS_DEFAULT_REGION', 'AWS_REGION', 'AWS_STS_REGIONAL_ENDPOINTS']
```

```text
    PID USER     COMMAND
      1 stash    sleep infinity
     17 stash    /usr/local/bin/stash daemon run
     48 stash    python /opt/sample/src/ticketing_server.py
     49 stash    python /opt/sample/src/runbooks_plugin.py
    467 stash    python /opt/sample/src/ticketing_server.py
    936 stash    ps -eo pid,user,args
```

```text
uid=10001(stash) gid=10001(stash) groups=10001(stash)
```

What the sandbox adds is a boundary around all of it: the mount, the daemon, the two source
processes, the token file and the agent share the pod's own kernel (step 2), and that kernel belongs
to the pod alone. What it does not add is separation inside the pod.
The Stash
[security guide](https://strandsagents.com/docs/user-guide/stash/guides/security/) says the
same of Stash: it runs for one user on single-tenant compute, has no per-agent access
control, and each agent that can read the mount point sees what the credentials can read. In
this pod, every process runs as the same user (above), so the agent can read every
note, every result file and, through the daemon, everything the role allows. Keep the role
as small as step 1 shows, and write turns back only to a memory that may hold the data the
agent reads: the same guide says `write.trajectory` sends each tool result in full, which in
this blueprint is the incident data the agent read. Retention and deletion stay with the source: deleting the
pod does not delete the memory.

**Step 13: Feedback loop. Each turn is written to AgentCore Memory.** With
`write.trajectory.actor`, Stash writes each turn of the agent as events of one actor, and the
memory's strategies turn them into records. From your machine, list the events of the first
session, then wait for the records:

```bash
MEMORY_ID=$(aws bedrock-agentcore-control list-memories \
  --query "memories[?starts_with(id,'strands_stash_memory') && status!='DELETING'].id | [0]" --output text)
aws bedrock-agentcore list-events --memory-id $MEMORY_ID --actor-id ops-agent \
  --session-id oncall-1 --include-payloads \
  --query 'events[].payload[].conversational.role' --output text | tr '\t' ' '
```

```text
USER ASSISTANT TOOL TOOL ASSISTANT TOOL TOOL ASSISTANT TOOL TOOL ASSISTANT TOOL TOOL ASSISTANT TOOL TOOL ASSISTANT TOOL TOOL ASSISTANT
```

The agent's turn was written as one event whose payload holds the user prompt, each
assistant message and each tool call and result. The memory makes records from it in a
minute or two:

```bash
aws bedrock-agentcore list-memory-records --memory-id $MEMORY_ID --namespace-path /actor/ops-agent/ \
  --query 'memoryRecordSummaries[].namespaces[0]' --output text | tr '\t' '\n' | sort | uniq -c
```

```text
      3 /actor/ops-agent/facts/
      3 /actor/ops-agent/summaries/oncall-1/
      2 /actor/ops-agent/summaries/oncall-2/
      3 /actor/ops-agent/summaries/oncall-3/
      2 /actor/ops-agent/summaries/oncall-4/
```

Each session has its own summaries, and the facts strategy keeps what holds across sessions.

**Step 14: What persists.** The mount is on the pod's disk, an `emptyDir`. Stop the
daemon: the pod's liveness probe notices, kubelet restarts the container, and the entrypoint
starts the daemon again, which restores the mounts from the data root.

```bash
sx stash daemon stop
kubectl -n $NAMESPACE get pod strands-stash --watch
```

```text
strands-stash   1/1   Running   0     6m47s
strands-stash   1/1   Running   1 (1s ago)   7m41s
```

Abridged to two lines: the container restarted (`RESTARTS 1`), and the mounts and the note
are back:

```bash
sx stash ls
sx ls /stash/ops/local/memories
kubectl -n $NAMESPACE get pod strands-stash -o jsonpath='{.status.containerStatuses[0].restartCount}{"\n"}'
```

```text
NAME   MOUNT POINT   STATE  UPTIME
cache  /stash/cache  ready  4m31s
ops    /stash/ops    ready  4m30s
```

```text
oncall-1
1
```

A deleted pod is different. Delete it and run the setup script again, which reuses the
memory, the role and the image and starts a new pod. The mount is gone with the pod's disk:

```bash
kubectl -n $NAMESPACE delete pod strands-stash
./scripts/setup.sh
sx ls /stash
```

```text
data
home
results
```

Create the mount again. Hydration reads the memory the first pod wrote, so the digest
already lists its records before the first turn:

```bash
sx stash create ops --config /etc/stash/ops.toml
until sx stash status ops | grep -q 'state: ready'; do sleep 2; done
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-5 --show-context \
  | jq -r .system_prompt | sed -n '/## Context mounted/,$p'
```

```text
## Context mounted at `/stash/ops`

Recent topics, from the searches that found the files used last: health, conditions, diagnoses, allergies, medications, job, role, employer, professional, situation, long, term, goals, plans, commitments.

What each source holds now:

- `/stash/ops/plugin/runbooks/` — 11 file(s)
    (top) (11)
- `/stash/ops/agentcore-memory/memory/` — 14 file(s)
    actor/ops-agent/ (14)
      summaries/ (11): goals, plans, commitments, strong, preferences
      facts/ (3)
```

Stash also ran some built-in profile queries against the memory when the mount started, and
the "recent topics" line lists their keywords. They are generic (health, goals, plans) and
unrelated to this blueprint's data; the records themselves are the ones from the first pod's
sessions. A question to the new agent is answered from them:

```bash
sx python /opt/sample/src/agent.py --arm stash-mcp --config /etc/stash/ops.toml \
  --mount-name ops --session-id oncall-5 \
  --ask "What do you already know about the service with the most P1 incidents? Do not call the ticketing tools." \
  | jq -r '.questions[] | .answer, "", "turns: \(.turns)  input tokens: \(.input_tokens)  seconds: \(.seconds)", "tool calls:", (.tool_calls[] | "  \(.tool)  \(.input[0:110])")'
```

```text
Based on the existing context from previous sessions, here's what I know about the service with the most P1 incidents:

## **Ledger Service - 7 P1 Incidents (Most)**

### Latest P1 Incident: **INC-0208**
- **Opened:** 2026-11-19 at 19:27 UTC
- **Region:** us-east-1
- **State:** Mitigated
- **Owner:** team-d
- **Title:** "ledger latency above threshold in two cells"
- **Root Cause:** "upstream dependency timed out"

### Timeline of INC-0208:
- 19:27 - Rollback considered
- 19:34 - Rollback considered again
- 19:41 - Metrics normalized
- 19:48 - Mitigation applied
- 19:55 - Metrics normalized

### Context:
From the incident data analyzed previously, there were 40 total P1 incidents across 12 services. The P1 distribution showed:
- **ledger: 7** (highest)
- pricing: 5
- inventory: 5
- payments: 4
- notifications, checkout, catalog: 3 each
- shipping, search, reporting, recommendations, identity: 2 each

The runbook steps for the "upstream dependency timed out" root cause were also documented in a previous note.

turns: 4  input tokens: 24295  seconds: 9.1
tool calls:
  shell  {"command": "grep -ri \"P1\" /stash/ops/agentcore-memory/memory/ 2>/dev/null | head -20"}
  shell  {"command": "ls -la /stash/ops/agentcore-memory/memory/actor/ops-agent/facts/"}
  shell  {"command": "cat /stash/ops/local/memories/oncall-1/ledger-p1-incidents.md 2>/dev/null"}
  shell  {"command": "ls -la /stash/ops/local/memories/ 2>/dev/null"}
```

The new pod did not call the ticketing server, and the first pod's note is not on this
disk. Its answer came from the memory records that Stash loaded.

**Step 15: With versus without Stash.** The runner starts each run in a new session. Stash
runs get a new mount, and the model, the base system prompt, the `shell` and `read` tools and
the data are the same in every run. Stash adds its own steering and digest to the system
prompt, which is part of what is measured. The three arms:

- **Without Stash.** The MCP server's tools are registered directly, so each result goes into the context.
- **Stash, MCP mode.** The tools of `stash mcp`; results are saved in the mount.
- **Stash, CLI mode.** No Stash tools; the agent calls `stash` in its shell.

The `big` task asks two questions in one conversation. The first needs the 400-record
export, and the second needs the same data again. The `small` task asks for one record. Each
arm ran five times:

```bash
for task in big small; do
  for arm in baseline stash-mcp stash-cli; do sx bench.sh $arm $task 5; done
done
sx python /opt/sample/src/summarize.py /stash/results
```

```text
task: big
  question 1
  arm        runs  correct  input tok output tok  turns  seconds source calls
  baseline      5    5/5       167441       2958    3.8     26.1          1.0
  stash-mcp     5    5/5        21677        236    3.0      6.0          1.0
  stash-cli     5    5/5        29851        442    5.0      9.7          1.0
  question 2
  arm        runs  correct  input tok output tok  turns  seconds source calls
  baseline      5    2/5       159537        843    2.6     10.3          0.6
  stash-mcp     5    5/5        18718        174    2.0      3.3          0.0
  stash-cli     5    5/5        21217        188    2.0      3.4          0.0
task: small
  question 1
  arm        runs  correct  input tok output tok  turns  seconds source calls
  baseline      5    5/5         2576        101    2.0      2.4          1.0
  stash-mcp     5    5/5         7842        159    2.0      3.1          1.0
  stash-cli     5    5/5        13221        367    4.0      6.3          1.0
```

`src/tasks.py` grades each answer: it must name the right values and none of the near misses
(another service for the count, another P1 incident of the same service, another state of the
record). Read the table in this order: whether the answer was right, then the tokens, then the rest.
The numbers are means over five runs of each arm, with
`temperature` set to 0, so the five runs of an arm are close to identical and are not
independent samples. "Input tokens" is what the model was sent over all of the turns of that
question, and "source calls" is how many times the MCP server was called.

| Task | Without Stash | Stash, MCP mode | Stash, CLI mode |
|---|---|---|---|
| `big`, question 1: correct answers | 5 of 5 | 5 of 5 | 5 of 5 |
| `big`, question 1: input tokens | 167,441 | 21,677 | 29,851 |
| `big`, question 1: turns, seconds | 3.8, 26.1 | 3.0, 6.0 | 5.0, 9.7 |
| `big`, question 2: correct answers | 2 of 5 | 5 of 5 | 5 of 5 |
| `big`, question 2: input tokens | 159,537 | 18,718 | 21,217 |
| `big`, question 2: source calls | 0.6 | 0 | 0 |
| `small`: correct answers | 5 of 5 | 5 of 5 | 5 of 5 |
| `small`: input tokens | 2,576 | 7,842 | 13,221 |
| `small`: turns, seconds | 2.0, 2.4 | 2.0, 3.1 | 4.0, 6.3 |

- **With a large result, Stash kept the agent right and cut the tokens by about 8 times.**
  The 183 KiB export went into the context in full without Stash, and each of the following
  model calls carried it again: 167,441 input tokens for the first question against 21,677
  with Stash in MCP mode. For the second question, which needs the same data again, the
  agent without Stash answered correctly in 2 of 5 runs. In the three that failed it
  looked up one record with `get_incident` and named `INC-0393` as the latest P1 incident
  of the `ledger` service, where the correct answer is `INC-0208`. With Stash, the same
  question was answered from the file already on disk, with no call to the source, in 5 of 5
  runs.
- **With a small result, Stash costs tokens and does not help.** Asking for one record
  returned 482 bytes, and every arm answered correctly. Stash added its steering and digest
  to the system prompt (8,457 bytes against 147) and its tools to the schemas, so the model
  was sent 7,842 input tokens against 2,576, and CLI mode took four turns instead of two.
  For short tasks over small results, call the tool directly.
- **MCP mode and CLI mode answered the same questions the same way.** MCP mode used fewer
  tokens and turns here because the agent calls `ticketing__export_incidents` as a tool, and
  CLI mode reads the tool's schema file and then runs `stash tool call` in its shell. CLI mode
  carries the smaller tool schemas (step 10) and pays for them in turns.
- **A new Stash mount took about half a second to be ready**, which is not in the seconds
  above.

These runs used one model, one task and a synthetic data set of 400 incident records, so they
show how Stash behaves when a result is large, not how much it saves for your data. Use the
same comparison on a task from your own work.

## Good to know

- **Stash is a preview release.** The page reports what version 0.1.0 did on this cluster.
  The `stash daemon status` command exits with 0 when the daemon is not running, so a
  probe that checks the daemon has to read its output, as `deploy/pod.yaml` does.
- **The pod's size is a choice of this blueprint.** The sandbox is sized from the pod's
  requests; this pod asks for one CPU and 2 GiB because the agent, the daemon and the two
  source processes did not fit in the default size.
- **AgentCore Gateway sources are not part of this blueprint.** The `gateway.*` sources read
  a Gateway connector target (web search, a knowledge base or AWS Context), which this
  blueprint does not create. The memory source shows the same file interface without a
  Gateway; see the Stash documentation for the Gateway sources.
- **Write-back sends tool results.** The memory holds the text of what the agent read,
  including the incident data in this blueprint. Write back only to a memory that may hold it.
- **A summary strategy takes about a minute.** The records of a session appear in the
  memory a minute or two after its events, so a pod started right after a session can
  start without them.
- **This blueprint does not restrict where the pod can connect.** The pod connects to Amazon
  Bedrock and AgentCore Memory, and the blueprint ships no network policy. To restrict it, see the
  [network policy](../../isolation/network-policy/README.md) blueprint.

## Clean up

The commands use the variables from the walkthrough. In a new shell, set them again first,
with the values you used (these are the shared defaults from the home page):

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2 NAMESPACE=strands-stash
```

```bash
./scripts/clean.sh
```

```text
== checks
account <ACCOUNT_ID>, cluster sandbox-demo (us-west-2), context sandbox-demo, namespace strands-stash

== namespace strands-stash
pod "strands-stash" deleted from strands-stash namespace
configmap "stash-configs" deleted from strands-stash namespace
serviceaccount "strands-stash" deleted from strands-stash namespace

== Pod Identity association

== role strands-stash-pod

== AgentCore Memory

== ECR repository strands-stash

== namespace
namespace "strands-stash" deleted
clean up complete
```

The script deletes the pods, the Pod Identity association, the role, the memory (and waits
until its name is free again), the ECR repository and the namespace, each only when it
carries the `ManagedBy=strands-stash` mark or label, and exits non-zero when it skipped or
could not check something. It removes nothing else: the cluster, its runtime classes and any
shared install stay as they were. If this is the last blueprint you ran, follow the
[hello sandbox](../../getting-started/hello-sandbox/README.md#clean-up) clean up to remove
the cluster.
