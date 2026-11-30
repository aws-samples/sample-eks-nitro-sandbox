# Logs a sandbox does not send to the node

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites)
on the home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md)
blueprint first so you have a cluster with the runtime classes. This blueprint gives one pod
AWS permissions through EKS Pod Identity, as
[Getting started > Coding agent](../../getting-started/coding-agent/README.md) does, and uses
the side-by-side control of [Isolation > Sandbox limits](../../isolation/sandbox-limits/README.md).
The commands below use files from this repository, so clone it if you have not already, and
run them from this blueprint's folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/observability/logging
```

You need `kubectl` and the AWS CLI, as for every blueprint. Beyond the cluster, a run costs a
small amount of CloudWatch Logs ingestion and storage.

A sandboxed pod's stdout and stderr leave the sandbox on their own. The Amazon EKS User
Guide (*Observability*) says container logs stream over the vsock channel to the parent
instance, so `kubectl logs` and the Amazon CloudWatch Observability agent work unchanged.
Three other places an app commonly logs to do not take that path:

- **Files the app writes.** An `emptyDir` and the container's writable layer live on the
  sandbox's own scratch disk (*Storage with Nitro Sandboxes*), so a node agent that tails pod
  volumes finds nothing there.
- **syslog.** An app that writes to `/dev/log`, often a `hostPath` mount of the node's
  socket, writes to a socket inside the sandbox instead.
- **The kernel log.** A segfault or a kernel warning is printed by the sandbox's own kernel,
  not by the node's, so it never reaches the node's journal.

This blueprint runs the same app twice, side by side, differing only in
`runtimeClassName: isolated-sandbox`, and shows each of the three reaching the node from the
ordinary pod and missing from the sandboxed one. It then adds a Fluent Bit sidecar to the
sandboxed pod. The sidecar shares the sandbox with the app, so it can read all three, and it
ships them one of two ways: to its own stdout, which the node agent already collects, or
straight to CloudWatch Logs.

- **stdout and stderr work unchanged.** Both pods' lines are in `kubectl logs` and in
  CloudWatch Logs through the node agent.
- **Files, syslog and the kernel log stay in the sandbox.** The ordinary pod's lines reach
  the node's pod folder and journal; the sandboxed pod's do not.
- **A sidecar in the same pod ships them.** It reads the files and the syslog socket from
  shared `emptyDir` volumes, and the kernel log with `CAP_SYSLOG`.
- **Output 1, stdout, needs nothing new.** No role and no network: it works in a sandbox
  booted with `sandbox.amazonaws.com/network-isolated: "true"` too.
- **Output 2, CloudWatch Logs directly, needs a role and a network.** The pod's Pod Identity
  role may write to one log group, which the page creates first, and nothing else.

*Figure 1: Where each log goes. The ordinary pod's files, syslog and kernel log land on the
node; the sandboxed pod's stay in its VM, and the log sidecar there ships them.*

![An EKS Auto Mode node holds two pods. At the top, app-standard, an ordinary pod and the control, sends file, syslog and kernel log lines along a green arrow to the node journal and pod folders, and stdout and stderr along a grey arrow to the container logs that kubectl logs reads. Below, a Nitro sandbox pod frame labelled runtimeClassName isolated-sandbox holds a lightweight VM with its own kernel. In the VM the app passes its logs over shared volumes to a Fluent Bit log sidecar. A red arrow from the sandbox pod to the node journal says file, syslog and kernel log never arrive. A grey arrow carries stdout, from the app and from output 1 of the sidecar, out of the VM to the container logs, and a node agent ships the container logs to CloudWatch Logs outside the node. A second arrow, output 2, goes from the sidecar straight to CloudWatch Logs with the Pod Identity role.](images/logging-paths.png)

## Versions

| Component | Pin | Latest (checked 2026-11-30) |
|---|---|---|
| Fluent Bit image ([`aws-for-fluent-bit`](https://gallery.ecr.aws/aws-observability/aws-for-fluent-bit)) | `public.ecr.aws/aws-observability/aws-for-fluent-bit:3.5.8` (Fluent Bit v5.1.5, from the [3.5.8 release notes](https://github.com/aws/aws-for-fluent-bit/releases/tag/v3.5.8)) | 3.5.10 |
| App image ([`python`](https://gallery.ecr.aws/docker/library/python)) | `public.ecr.aws/docker/library/python:3.12-slim` | 3.12-slim, a moving tag |
| Node agent ([Amazon CloudWatch Observability EKS add-on](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/install-CloudWatch-Observability-EKS-addon.html)) | `v7.0.1-eksbuild.1` | v8.0.1-eksbuild.1 |
| Node debug image ([`amazonlinux`](https://gallery.ecr.aws/amazonlinux/amazonlinux)) | `public.ecr.aws/amazonlinux/amazonlinux:2023` | 2023, a moving tag |

The page was run with the pins. It was not run with 3.5.10 or v8.0.1-eksbuild.1.

## Files

| File | What it is |
|---|---|
| [`deploy/namespace.yaml`](deploy/namespace.yaml) | The `sandbox-logging` namespace this blueprint owns |
| [`deploy/app.yaml`](deploy/app.yaml) | The app every pod runs, and the kernel-log helper, as a ConfigMap |
| [`deploy/app-standard.yaml`](deploy/app-standard.yaml) | The ordinary pod: the control |
| [`deploy/app-sandboxed.yaml`](deploy/app-sandboxed.yaml) | The same pod with `runtimeClassName: isolated-sandbox` |
| [`deploy/fluent-bit.yaml`](deploy/fluent-bit.yaml) | The log sidecar's configuration: three inputs, and the two outputs |
| [`deploy/app-sidecar-stdout.yaml`](deploy/app-sidecar-stdout.yaml) | The sandboxed pod with the sidecar, output 1: stdout |
| [`deploy/service-account.yaml`](deploy/service-account.yaml) | The ServiceAccount the Pod Identity association maps to the role |
| [`deploy/app-sidecar-cloudwatch.yaml`](deploy/app-sidecar-cloudwatch.yaml) | The sandboxed pod with the sidecar, output 2: CloudWatch Logs directly |
| [`deploy/app-sidecar-isolated.yaml`](deploy/app-sidecar-isolated.yaml) | The sidecar pod in a sandbox with no network, both outputs on |
| [`deploy/app-sandboxed-log-raised.yaml`](deploy/app-sandboxed-log-raised.yaml) | The sandboxed pod with its container-log rate raised by annotation |
| [`iam/pod-identity-trust.json`](iam/pod-identity-trust.json) | The trust policy both roles use: EKS Pod Identity |
| [`iam/cloudwatch-logs-policy.json`](iam/cloudwatch-logs-policy.json) | The sidecar role's permissions: one log group |
| [`scripts/compare.sh`](scripts/compare.sh) | Checks where each of the five sources ended up, for both pods, and prints a table |
| [`scripts/show-network.py`](scripts/show-network.py) | Prints a pod's interfaces, routes and whether the CloudWatch Logs endpoint resolves |
| [`scripts/log-burst.py`](scripts/log-burst.py) | Writes a burst of numbered lines to the container's stdout |
| [`scripts/run-log-burst.sh`](scripts/run-log-burst.sh) | Sends the same burst from two pods and times when `kubectl logs` has every line |

Set the names the commands use. They are the shared defaults on the home page plus this
blueprint's own:

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export LOG_GROUP=/eks-nitro-sandbox/logging
export SIDECAR_ROLE=logging-sidecar CWAGENT_ROLE=logging-cwagent
```

In a shared account, change `LOG_GROUP`, `SIDECAR_ROLE` and `CWAGENT_ROLE`. Two readers who
keep the defaults share one log group and the same roles, and the first one to clean up
removes them for both. The namespace `sandbox-logging` is set in the files in `deploy/`.

The `kubectl` commands use your current context, and the `aws eks` commands use
`CLUSTER_NAME`. Print the context, and confirm it is the cluster in `CLUSTER_NAME`:

```bash
kubectl config current-context
```

If it is not, point `kubectl` at that cluster with
`aws eks update-kubeconfig --name $CLUSTER_NAME`.

The runs shown on this page used a shared cluster, so they named what they created with a
suffix, and a note under each block that prints a name gives the run. Steps 2 to 6 and the
rate limit section are from the November 16 run, with the suffix `-i244`. Step 7 is from a
November 30 run, with the suffix `-i251r`. The section on a sandbox with no network is from
a later November 30 run, with the suffix `-i251s`. The file listing in step 5 is from a
third November 30 run, with the suffix `-i251t`. Your output prints the names above
instead. Node names, pod UIDs and addresses differ too.

**Step 1: Install the node agent, once per cluster.** The Amazon CloudWatch Observability
EKS add-on runs Fluent Bit on every node and ships each container's stdout and stderr to the
log group `/aws/containerinsights/$CLUSTER_NAME/application`. It is a per-cluster
prerequisite that other workloads may use too, so check for it first:

```bash
aws eks describe-addon --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability \
  --query 'addon.[addonVersion,status]' --output text
```

What to do depends on the status it prints:

| Status | Next |
|---|---|
| `ACTIVE` | Use the add-on as it is, and go to step 2 |
| `CREATING` or `UPDATING` | Wait with `aws eks wait addon-active`, then check again |
| `DEGRADED` or another status | Fix the add-on first; its health issues are in `describe-addon` |
| Not found | Install it with the next two blocks |

To install it, give its `cloudwatch-agent` ServiceAccount a Pod Identity role, with the
managed policy the add-on recommends. First create the role `$CWAGENT_ROLE` only when it is
absent, then print its `ManagedBy` tag:

```bash
aws iam get-role --role-name $CWAGENT_ROLE >/dev/null 2>&1 ||
  aws iam create-role --role-name $CWAGENT_ROLE --tags Key=ManagedBy,Value=logging \
    --assume-role-policy-document file://iam/pod-identity-trust.json >/dev/null
aws iam list-role-tags --role-name $CWAGENT_ROLE --query "Tags[?Key=='ManagedBy'].Value" --output text
```

It must print `logging`. If it prints anything else, the role is not this blueprint's: change
`CWAGENT_ROLE`. The first line runs `create-role` whenever `get-role` fails, for any reason,
such as throttling or `AccessDenied`. If the role exists, `create-role` then fails and changes
nothing.

The next block gives the role its policy and installs the add-on. It runs only if the role's
tag reads `logging`:

```bash
[ "$(aws iam list-role-tags --role-name $CWAGENT_ROLE \
     --query "Tags[?Key=='ManagedBy'].Value" --output text)" = logging ] &&
  aws iam attach-role-policy --role-name $CWAGENT_ROLE \
    --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy &&
  aws eks create-addon --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability \
    --addon-version v7.0.1-eksbuild.1 --tags ManagedBy=logging \
    --pod-identity-associations serviceAccount=cloudwatch-agent,roleArn=arn:aws:iam::${ACCOUNT_ID}:role/${CWAGENT_ROLE} &&
  aws eks wait addon-active --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability &&
  kubectl get daemonset -n amazon-cloudwatch fluent-bit cloudwatch-agent
```

These two blocks are from a separate run, after the same install on the same cluster: the
check above, and the add-on's two DaemonSets.

```text
v7.0.1-eksbuild.1	ACTIVE
NAME               DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
fluent-bit         3         3         3       3            3           kubernetes.io/os=linux   22m
cloudwatch-agent   3         3         3       3            3           kubernetes.io/os=linux   22m
```

The `fluent-bit` DaemonSet is the node agent the rest of this page relies on: one pod on
every node, sandbox-capable nodes included, reading the container logs the kubelet writes.

**Step 2: Deploy the two app pods.** The app in [`deploy/app.yaml`](deploy/app.yaml) writes
one line each tick to stdout, to stderr, to `/var/log/app/app.log` on an `emptyDir`, and to
the syslog socket `/dev/log`, and starts a child process that reads address 0, so the kernel
prints a segfault line too. Each line carries the pod name and a sequence number. Both pods
mount the node's `/dev/log` with a `hostPath`, as apps that log with syslog are often given
it.

`kubectl create` refuses a `sandbox-logging` namespace that already exists, so a namespace
this blueprint did not make is never relabeled as its own:

```bash
kubectl create -f deploy/namespace.yaml &&
kubectl apply -f deploy/app.yaml -f deploy/app-standard.yaml -f deploy/app-sandboxed.yaml &&
kubectl -n sandbox-logging wait pod/app-standard pod/app-sandboxed --for=condition=Ready --timeout=300s
```

```text
namespace/sandbox-logging-i244 created
configmap/logging-app created
pod/app-standard created
pod/app-sandboxed created
pod/app-standard condition met
pod/app-sandboxed condition met
```

(Run name `-i244`: the namespace `sandbox-logging-i244`.) The run also labeled its namespace
for the shared cluster it ran on; that line is left out.

The two pods are the same but for one line:

```yaml
# app-standard.yaml                         # app-sandboxed.yaml
metadata:                                   metadata:
  name: app-standard                          name: app-sandboxed
spec:                                       spec:
                                              runtimeClassName: isolated-sandbox   # <-- only this
  containers:                                 containers:
    - name: app                                 - name: app
      command: ["python3", "-u",                  command: ["python3", "-u",
                "/app/app.py"]                              "/app/app.py"]
  volumes:                                    volumes:
    - name: app-logs                            - name: app-logs
      emptyDir: {}                                emptyDir: {}
    - name: dev-log                             - name: dev-log
      hostPath:                                   hostPath:
        path: /dev/log                              path: /dev/log
        type: Socket                                type: Socket
```

The block is trimmed to the fields that matter; the security context, the mounts and the
`POD_NAME` variable are the same in both files. The pods set no CPU or memory requests.

**Step 3: Confirm the sandboxed pod is in a sandbox.** Its own kernel build, a boot as old as
the pod, and virtio disks, next to what the ordinary pod shows:

```bash
for p in app-standard app-sandboxed; do
  echo "# $p"
  kubectl -n sandbox-logging exec $p -- sh -c 'uname -rv; cut -d" " -f1 /proc/uptime; ls /sys/block | tr "\n" " "; echo'
done
```

```text
# app-standard
6.18.62 #2 SMP PREEMPT_DYNAMIC Thu Nov 12 22:49:16 UTC 2026
2754.51
dm-0 nvme0n1 nvme1n1 zram0
# app-sandboxed
6.18.62 #1 SMP PREEMPT_DYNAMIC Thu Nov 12 22:44:15 UTC 2026
13.45
dm-0 vda vdb vdc
```

The run printed a space at the end of each disk list; the block trims it.

The kernel version string is the same, `6.18.62`, but the build is not (`#1` and its date
against the node's `#2`). The sandboxed pod's uptime, 13 seconds, is its own boot; the
ordinary pod reports the node's 46 minutes. The sandboxed pod sees virtio disks (`vda`,
`vdb`, `vdc`) where the ordinary pod sees the instance's `nvme` devices.

**Step 4: stdout and stderr reach the node from both pods.** `kubectl logs` reads the
kubelet's copy of each container's output:

```bash
kubectl -n sandbox-logging logs app-standard --tail=2
kubectl -n sandbox-logging logs app-sandboxed --tail=2
```

```text
stderr app-standard seq=15
stdout app-standard seq=15
stdout app-sandboxed seq=11
stderr app-sandboxed seq=11
```

The node agent ships the same lines to CloudWatch Logs. Ask for the latest stderr line of
each pod, with the stream the line was recorded on:

```bash
for p in app-standard app-sandboxed; do
  aws logs filter-log-events --log-group-name /aws/containerinsights/$CLUSTER_NAME/application \
    --filter-pattern "\"stderr $p seq=\"" --start-time $(( ($(date +%s) - 120) * 1000 )) \
    --query 'events[-1].message' --output json | python3 -c \
    'import json,sys; d=json.loads(json.load(sys.stdin)); print(d["kubernetes"]["pod_name"], d["stream"], d["log"])'
done
```

```text
app-standard stderr stderr app-standard seq=20
app-sandboxed stdout stderr app-sandboxed seq=17
```

Both pods' stderr lines are in CloudWatch Logs. Look at the second column: the ordinary pod's
stderr line is recorded on the `stderr` stream, and the sandboxed pod's on `stdout`. On this
run the sandbox delivered its two streams as one, which matters if you filter or alert on
the stream; [Good to know](#good-to-know) has more.

**Step 5: Files, syslog and the kernel log reach the node only from the ordinary pod.**
[`scripts/compare.sh`](scripts/compare.sh) counts each pod's lines where a node agent would
find them: the pod's `emptyDir` folder under `/var/lib/kubelet/pods/<pod uid>/volumes/`, and
the node's journal since the pod started, for the syslog line and the segfault. It runs those
checks in a node debug pod (`kubectl debug node/... --profile=sysadmin`) on each pod's node,
and deletes each debug pod by name when it is done:

```bash
scripts/compare.sh
```

```text
Reached the node since each pod started (lines counted):
pod            runtimeClass      stdout   stderr   file     syslog   kernel
app-standard   (none)            yes (22) yes (22) yes (22) yes (22) yes (22)
app-sandboxed  isolated-sandbox  yes (19) yes (16) no       no       no
```

The run printed spaces at the end of the header line; the block trims them.

The sandboxed pod's stderr count, 16, is 3 lower than its stdout count, 19. In 3 ticks its
stderr line ran into the stdout line before it, so the line does not start with `stderr` and
the script does not count it. [Good to know](#good-to-know) shows those lines.

stdout and stderr reach the node from both pods. The other three reach it from the ordinary
pod only, one line per tick each:

- **Files.** The node has a folder for the sandboxed pod's `emptyDir`, and it stays empty: the
  volume the app writes to is mounted from the sandbox's own scratch disk. List it, and the
  last line of the log file, from a node debug pod on each pod's node:

  ```bash
  for p in app-standard app-sandboxed; do
    echo "# $p"
    node=$(kubectl -n sandbox-logging get pod $p -o jsonpath='{.spec.nodeName}')
    dir=/host/var/lib/kubelet/pods/$(kubectl -n sandbox-logging get pod $p -o jsonpath='{.metadata.uid}')/volumes/kubernetes.io~empty-dir/app-logs
    dbg=$(kubectl -n sandbox-logging debug node/$node --profile=sysadmin \
            --image=public.ecr.aws/amazonlinux/amazonlinux:2023 -- sleep 120 2>&1 |
          sed -n 's/^Creating debugging pod \([^ ]*\) .*/\1/p')
    kubectl -n sandbox-logging wait pod/$dbg --for=condition=Ready --timeout=120s >/dev/null
    kubectl -n sandbox-logging exec $dbg -- sh -c "ls -l $dir; tail -1 $dir/app.log"
    kubectl -n sandbox-logging delete pod $dbg --wait=false >/dev/null
  done
  ```

  ```text
  # app-standard
  total 4
  -rw-r--r--. 1 10001 10001 192 Nov 30 22:31 app.log
  file app-standard seq=8
  # app-sandboxed
  total 0
  tail: cannot open '.../volumes/kubernetes.io~empty-dir/app-logs/app.log' for reading: No such file or directory
  command terminated with exit code 1
  ```

  (Run name `-i251t`, in the namespace `sandbox-logging-i251t`.) The block shortens the path
  in the `tail` line.

  This may change in future releases.

- **syslog.** The sandbox admits the pod with the `hostPath` of `/dev/log`, and the app's
  writes succeed, but they never reach the node's journal. Inside the sandbox `/dev/log` is a
  socket on a `tmpfs` of the guest's own, and the app logged no send failure:

  ```bash
  kubectl -n sandbox-logging exec app-sandboxed -- sh -c 'grep " /dev/log " /proc/mounts; ls -l /dev/log'
  kubectl -n sandbox-logging logs app-sandboxed | grep -c 'syslog to /dev/log failed'
  ```

  ```text
  tmpfs /dev/log tmpfs rw,seclabel,size=29660k,nr_inodes=819200,mode=755 0 0
  srw-rw-rw-. 1 root root 0 Nov 16 19:08 /dev/log
  0
  ```

  The `0` is the number of failed sends. The writes are accepted, and none reach the node.
  The app sees no error. This may change in future releases.
- **The kernel log.** The ordinary pod's segfault is printed by the node's kernel into the
  node's journal. The sandboxed pod's is printed by the guest's kernel, which the node never
  sees. The Cedar policy schema has one exception, `WatchOomEvents`, which streams container
  OOM kill events from the guest to the node (Amazon EKS User Guide, *Cedar policy schema
  reference*); the rest of the kernel log stays in the guest. This may change in future
  releases.

**Step 6: Add the log sidecar, output 1: stdout.** The sidecar has to run in the same pod as
the app, because each pod gets a sandbox of its own: a container in another pod reads another
kernel and another disk. [`deploy/app-sidecar-stdout.yaml`](deploy/app-sidecar-stdout.yaml) is
`app-sandboxed` with three changes: the app sends syslog to a socket on a shared `emptyDir`
instead of the node's `/dev/log`, and two containers join it.

- **`kernel-log`** copies the guest kernel log to a file on a shared `emptyDir`. It reads it
  with `syslog(2)`, which needs `CAP_SYSLOG`, so it runs as UID 0 with every other capability
  dropped. `/dev/kmsg`, which Fluent Bit's own `kmsg` input reads, is not usable from a
  container in the sandbox: [Good to know](#good-to-know) has what was tried.
- **`fluent-bit`** tails the app's files and the kernel log file, owns the syslog socket, and
  writes every record to its own stdout as one JSON line.

Here is the part of `app-sidecar-stdout.yaml` that matters:

```yaml
spec:
  runtimeClassName: isolated-sandbox
  containers:
    - name: app
      env:
        - name: SYSLOG_SOCKET
          value: /run/syslog/log
    - name: kernel-log
      image: public.ecr.aws/docker/library/python:3.12-slim
      command: ["python3", "-u", "/app/kernel-log.py"]
      securityContext:
        runAsUser: 0
        runAsNonRoot: false
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
          add: ["SYSLOG"]
        readOnlyRootFilesystem: true
    - name: fluent-bit
      image: public.ecr.aws/aws-observability/aws-for-fluent-bit:3.5.8
      command: ["/fluent-bit/bin/fluent-bit", "-c", "/fluent-bit/config/stdout.conf"]
  volumes:
    - name: app-logs
      emptyDir: {}
    - name: kernel-logs
      emptyDir: {}
    - name: syslog
      emptyDir: {}
```

And the sidecar's inputs and output 1, from [`deploy/fluent-bit.yaml`](deploy/fluent-bit.yaml)
(the `[SERVICE]` block and the filters that add `pod` and `source` to each record are left
out):

```ini
[INPUT]
    Name           tail
    Tag            file
    Path           /var/log/app/*.log
    Read_from_Head true

[INPUT]
    Name      syslog
    Tag       syslog
    Mode      unix_udp
    Path      /run/syslog/log
    Unix_Perm 0666
    Parser    syslog-rfc3164-local

[INPUT]
    Name           tail
    Tag            kernel
    Path           /var/log/kernel/kernel.log
    Read_from_Head true

[OUTPUT]
    Name   stdout
    Match  *
    Format json_lines
```

Deploy it, then read one record of each source from the sidecar's stdout:

```bash
kubectl apply -f deploy/fluent-bit.yaml -f deploy/app-sidecar-stdout.yaml &&
kubectl -n sandbox-logging wait pod/app-sidecar-stdout --for=condition=Ready --timeout=300s
sleep 60
for s in file syslog kernel; do
  kubectl -n sandbox-logging logs app-sidecar-stdout -c fluent-bit | grep "\"source\":\"$s\"" | grep -E 'seq=|segfault' | tail -1
done
```

```text
configmap/logging-fluent-bit created
pod/app-sidecar-stdout created
pod/app-sidecar-stdout condition met
{"date":1794856394.276984,"log":"file app-sidecar-stdout seq=8","pod":"app-sidecar-stdout","source":"file"}
{"date":1794856394.0,"pri":"14","time":"Nov 16 19:13:14","ident":"logging-app","pid":"1","message":"syslog app-sidecar-stdout seq=8","pod":"app-sidecar-stdout","source":"syslog"}
{"date":1794856394.298677,"log":"<6>[   73.026629] app-sidecar-std[1758]: segfault at 0 ip 00007fe8fb17a858 sp 00007ffc68a8b2d8 error 4 in libc.so.6[175858,7fe8fb02d000+163000] likely on CPU 0 (core 0, socket 0)","pod":"app-sidecar-stdout","source":"kernel"}
```

All three sources are now on the sidecar's stdout. The kernel line's `[   73.026629]` is
seconds since the guest booted, and `app-sidecar-std` is the crashing child, which names
itself after the pod (the kernel keeps 15 characters).

The node agent ships the sidecar's stdout like any container's, so the kernel line is in
CloudWatch Logs too, with no role and no new connection from the pod:

```bash
aws logs filter-log-events --log-group-name /aws/containerinsights/$CLUSTER_NAME/application \
  --log-stream-name-prefix "$(kubectl -n sandbox-logging get pod app-sidecar-stdout -o jsonpath='{.spec.nodeName}')-application.var.log.containers.app-sidecar-stdout_sandbox-logging_fluent-bit" \
  --filter-pattern '"segfault at 0"' --start-time $(( ($(date +%s) - 120) * 1000 )) \
  --query 'events[-1].message' --output json | python3 -c \
  'import json,sys; d=json.loads(json.load(sys.stdin)); print(d["kubernetes"]["container_name"], d["log"])'
```

```text
fluent-bit {"date":1794856384.252135,"log":"<6>[   62.976364] app-sidecar-std[1756]: segfault at 0 ip 00007fe8fb17a858 sp 00007ffc68a8b2d8 error 4 in libc.so.6[175858,7fe8fb02d000+163000] likely on CPU 0 (core 0, socket 0)","pod":"app-sidecar-stdout","source":"kernel"}
```

**Step 7: Output 2: CloudWatch Logs directly, with Pod Identity.**
[`deploy/app-sidecar-cloudwatch.yaml`](deploy/app-sidecar-cloudwatch.yaml) is
`app-sidecar-stdout` with Fluent Bit's `cloudwatch.conf` instead of `stdout.conf`, and the
`logging-sidecar` ServiceAccount. Its output sends each source to its own log stream in one log
group:

```ini
[OUTPUT]
    Name              cloudwatch_logs
    Match             *
    region            ${AWS_REGION}
    log_group_name    ${LOG_GROUP}
    log_stream_prefix ${POD_NAME}.
    auto_create_group false
```

The ServiceAccount's EKS Pod Identity role trusts EKS Pod Identity
([`iam/pod-identity-trust.json`](iam/pod-identity-trust.json), the same trust policy as the
coding agent's) and may do two things in one log group: create log streams and write to
them. Here is
[`iam/cloudwatch-logs-policy.json`](iam/cloudwatch-logs-policy.json) in full:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "OneLogGroupOnly",
      "Effect": "Allow",
      "Action": [
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ],
      "Resource": [
        "arn:aws:logs:<AWS_REGION>:<ACCOUNT_ID>:log-group:<LOG_GROUP>",
        "arn:aws:logs:<AWS_REGION>:<ACCOUNT_ID>:log-group:<LOG_GROUP>:log-stream:*"
      ]
    }
  ]
}
```

It cannot read logs, create or delete a log group, or touch any other log group. That role
is the limit this blueprint enforces on the pod. Nothing in the blueprint limits where the
pod can connect: to restrict that, see the [network policy](../../isolation/network-policy/README.md) blueprint.

Create the log group first, tagged `ManagedBy=logging`, so the clean up can tell it is this
blueprint's. Fluent Bit does not create it (`auto_create_group false`), and the role has no
`logs:CreateLogGroup`. The commands create the group only when it is absent, then print its
`ManagedBy` tag. The last line must print `logging`. If it prints anything else, the group is
not this blueprint's: stop, and set `LOG_GROUP` to another name.

```bash
if [ -z "$(aws logs describe-log-groups --log-group-name-prefix $LOG_GROUP \
            --query "logGroups[?logGroupName=='$LOG_GROUP'].logGroupName" --output text)" ]; then
  aws logs create-log-group --log-group-name $LOG_GROUP --tags ManagedBy=logging
fi
aws logs list-tags-for-resource \
  --resource-arn arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP} \
  --query 'tags.ManagedBy' --output text
```

```text
logging
```

On the run shown the group did not exist yet, so `create-log-group` ran. It prints nothing.

Then create the role `$SIDECAR_ROLE` the same way. The commands create it only when it is
absent, then print its `ManagedBy` tag:

```bash
aws iam get-role --role-name $SIDECAR_ROLE >/dev/null 2>&1 ||
  aws iam create-role --role-name $SIDECAR_ROLE --tags Key=ManagedBy,Value=logging \
    --assume-role-policy-document file://iam/pod-identity-trust.json >/dev/null
aws iam list-role-tags --role-name $SIDECAR_ROLE --query "Tags[?Key=='ManagedBy'].Value" --output text
```

It must print `logging`. If it prints anything else, the role is not this blueprint's: change
`SIDECAR_ROLE`. As in step 1, `create-role` runs whenever `get-role` fails, and fails with no
change if the role exists.

Then give the role its policy, and create the association and the pod. The commands write
the filled-in policy to a temporary file, and the file in `iam/` stays a template. The clean
up removes the copy. The rest runs only if the log group's tag and the role's tag both read
`logging`. The pod starts after a short wait, because a pod created in the seconds after its
association can start without credentials:

```bash
export POLICY=$(mktemp)
sed -e "s/<AWS_REGION>/$AWS_REGION/g; s/<ACCOUNT_ID>/$ACCOUNT_ID/g; s#<LOG_GROUP>#$LOG_GROUP#g" \
  iam/cloudwatch-logs-policy.json > "$POLICY"
[ "$(aws logs list-tags-for-resource \
     --resource-arn arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP} \
     --query 'tags.ManagedBy' --output text)" = logging ] &&
[ "$(aws iam list-role-tags --role-name $SIDECAR_ROLE \
     --query "Tags[?Key=='ManagedBy'].Value" --output text)" = logging ] &&
  aws iam put-role-policy --role-name $SIDECAR_ROLE --policy-name cloudwatch-logs-one-group \
    --policy-document "file://$POLICY" &&
  kubectl apply -f deploy/service-account.yaml &&
  aws eks create-pod-identity-association --cluster-name $CLUSTER_NAME \
    --namespace sandbox-logging --service-account logging-sidecar --tags ManagedBy=logging \
    --role-arn arn:aws:iam::${ACCOUNT_ID}:role/${SIDECAR_ROLE} \
    --query 'association.[namespace,serviceAccount]' --output text &&
  sleep 20 &&
  sed -e "s/<AWS_REGION>/$AWS_REGION/; s#<LOG_GROUP>#$LOG_GROUP#" deploy/app-sidecar-cloudwatch.yaml |
    kubectl apply -f - &&
  kubectl -n sandbox-logging wait pod/app-sidecar-cloudwatch --for=condition=Ready --timeout=300s
```

```text
serviceaccount/logging-sidecar created
sandbox-logging-i251r	logging-sidecar
pod/app-sidecar-cloudwatch created
pod/app-sidecar-cloudwatch condition met
```

(Run name `-i251r`: the namespace `sandbox-logging-i251r`.) That run ran the same commands
one by one, without the two tag tests in front; this block's chained form was not run
end to end. On the run shown the role was new. That run's commands printed the role's
JSON, which the block leaves out; the commands above send it to `/dev/null`.

Wait a minute, then the log group has one stream per source. Read the latest record of each:

```bash
sleep 60
aws logs describe-log-streams --log-group-name $LOG_GROUP --log-stream-name-prefix app-sidecar-cloudwatch \
  --query 'logStreams[].logStreamName' --output text
for s in file syslog kernel; do
  aws logs filter-log-events --log-group-name $LOG_GROUP --log-stream-names app-sidecar-cloudwatch.$s \
    --filter-pattern '?seq ?segfault' --start-time $(( ($(date +%s) - 90) * 1000 )) \
    --query 'events[-1].message' --output json | python3 -c 'import json,sys; print(json.load(sys.stdin))'
done
kubectl -n sandbox-logging logs app-sidecar-cloudwatch -c fluent-bit | grep -cE '\[error\]'
```

```text
app-sidecar-cloudwatch.file	app-sidecar-cloudwatch.kernel	app-sidecar-cloudwatch.syslog
{"log":"file app-sidecar-cloudwatch seq=9","pod":"app-sidecar-cloudwatch","source":"file"}
{"pri":"14","time":"Nov 30 19:28:59","ident":"logging-app","pid":"1","message":"syslog app-sidecar-cloudwatch seq=9","pod":"app-sidecar-cloudwatch","source":"syslog"}
{"log":"<6>[   83.195799] app-sidecar-clo[1800]: segfault at 0 ip 00007fdbdd4c6a98 sp 00007ffdf0278ee8 error 4 in libc.so.6[175a98,7fdbdd379000+163000] likely on CPU 0 (core 0, socket 0)","pod":"app-sidecar-cloudwatch","source":"kernel"}
0
```

The file, syslog and kernel records of the sandboxed pod are in the blueprint's own log
group, sent from inside the sandbox. The last line is the number of `[error]` lines in the
sidecar's log: `0` on the run shown. With the log group created first and
`auto_create_group false`, Fluent Bit makes no `CreateLogGroup` call.

This output costs a role and a connection from the pod; output 1 costs neither.

## Optional: a sandbox with no network

After step 7: this section needs the `logging-sidecar` ServiceAccount, the role, the
association and the log group from it.
[`deploy/app-sidecar-isolated.yaml`](deploy/app-sidecar-isolated.yaml) is
`app-sidecar-cloudwatch` booted with no network, and with both outputs on (`both.conf`). It
runs as the same `logging-sidecar` ServiceAccount, so it has the same Pod Identity role, and
the network is the only difference:

```yaml
metadata:
  name: app-sidecar-isolated
  annotations:
    sandbox.amazonaws.com/network-isolated: "true"
spec:
  serviceAccountName: logging-sidecar
```

```bash
sed -e "s/<AWS_REGION>/$AWS_REGION/; s#<LOG_GROUP>#$LOG_GROUP#" deploy/app-sidecar-isolated.yaml \
  | kubectl apply -f -
kubectl -n sandbox-logging wait pod/app-sidecar-isolated --for=condition=Ready --timeout=300s
sleep 60
for p in app-sidecar-isolated app-sidecar-stdout; do
  echo "# $p"
  kubectl -n sandbox-logging exec -i $p -c app -- env ENDPOINT=logs.$AWS_REGION.amazonaws.com \
    python3 - < scripts/show-network.py
done
```

```text
# app-sidecar-isolated
interface dummy0: no IPv4 address
interface lo: 127.0.0.1
routes: 0
resolve logs.us-west-2.amazonaws.com: gaierror [Errno -3] Temporary failure in name resolution
# app-sidecar-stdout
interface dummy0: 169.254.169.254
interface eth0: 192.168.102.32
interface lo: 127.0.0.1
routes: 3
resolve logs.us-west-2.amazonaws.com: 44.234.123.115
```

The block leaves out the `pod/... created` and `condition met` lines.

The isolated pod has only loopback with an address, no route, and no DNS. The pod with a
network has `eth0` and three routes, and resolves the endpoint. So output 2 cannot connect,
and output 1 still delivers, because container stdout leaves the sandbox over its internal
channel to the node. That channel does not use the network. The commands below save the sidecar's log once.
They print its first four error or warning lines, the number of `[error]` and `[warn]`
lines, and each kind of error with its count (numbers shown as `N`). Then they print the
latest record of each source, and the number of streams from this pod in the log group:

```bash
LOGS=$(kubectl -n sandbox-logging logs app-sidecar-isolated -c fluent-bit)
printf '%s\n' "$LOGS" | grep -E '\[(error|warn)\]' | head -4
printf '%s\n' "$LOGS" | grep -c '\[error\]'
printf '%s\n' "$LOGS" | grep -c '\[warn\]'
printf '%s\n' "$LOGS" | grep -E '\[(error|warn)\]' | sed -E 's/^\[[^]]*\] //; s/[0-9]+/N/g' | sort | uniq -c | sort -rn
for s in file syslog kernel; do
  printf '%s\n' "$LOGS" | grep "\"source\":\"$s\"" | grep -E 'seq=|segfault' | tail -1
done
aws logs describe-log-streams --log-group-name $LOG_GROUP --log-stream-name-prefix app-sidecar-isolated \
  --query 'length(logStreams)' --output text
```

```text
[2026/11/30 20:03:42.360] [error] [aws_client] connection initialization error
[2026/11/30 20:03:42.446] [error] [aws_client] connection initialization error
[2026/11/30 20:03:42.447] [error] [output:cloudwatch_logs:cloudwatch_logs.1] Failed to create log stream
[2026/11/30 20:03:42.452] [error] [output:cloudwatch_logs:cloudwatch_logs.1] Failed to send events
192
0
     86 [error] [aws_client] connection initialization error
     43 [error] [output:cloudwatch_logs:cloudwatch_logs.N] Failed to send events
     43 [error] [output:cloudwatch_logs:cloudwatch_logs.N] Failed to create log stream
     14 [error] [engine] chunk 'N-N.N.flb' cannot be retried: task_id=N, input=tail.N > output=cloudwatch_logs.N
      6 [error] [engine] chunk 'N-N.N.flb' cannot be retried: task_id=N, input=syslog.N > output=cloudwatch_logs.N
{"date":1796069091.791631,"log":"file app-sidecar-isolated seq=9","pod":"app-sidecar-isolated","source":"file"}
{"date":1796069091.0,"pri":"14","time":"Nov 30 20:04:51","ident":"logging-app","pid":"1","message":"syslog app-sidecar-isolated seq=9","pod":"app-sidecar-isolated","source":"syslog"}
{"date":1796069091.85832,"log":"<6>[   90.602731] app-sidecar-iso[1804]: segfault at 0 ip 00007f87951e6a98 sp 00007fff08825988 error 4 in libc.so.6[175a98,7f8795099000+163000] likely on CPU 0 (core 0, socket 0)","pod":"app-sidecar-isolated","source":"kernel"}
0
```

The CloudWatch Logs output does not connect, and the log group has no stream from this pod
(`0`). All 192 `[error]` lines are for that output, and there is no `[warn]` line. The stdout
output has all three sources, and the node agent ships them as in step 6. This line is from
the November 16 run. The November 30 runs had no node agent on the cluster, so they did not
repeat this check:

```text
fluent-bit {"date":1794856738.0,"pri":"14","time":"Nov 16 19:18:58","ident":"logging-app","pid":"1","message":"syslog app-sidecar-isolated seq=19","pod":"app-sidecar-isolated","source":"syslog"}
```

That line comes from the step 6 CloudWatch command with `app-sidecar-isolated` in place of
`app-sidecar-stdout` and the filter `'"syslog app-sidecar-isolated"'` over the last five
minutes.

## The container-log rate limit

The sandbox caps how fast container logs stream out of it. The Amazon EKS User Guide
(*Resource isolation and throttling*) documents the annotation
`sandbox.amazonaws.com/log-bandwidth`, "Container log streaming throughput", with a default
of `2M`: 2 Mbit/s, equivalent to 250 KBps. The annotation is read once, when the pod is
created. Output 1 shares this limit with the app's own stdout, because both are container
logs of the same pod. This may change in future releases.

[`scripts/run-log-burst.sh`](scripts/run-log-burst.sh) writes the same 4 MB burst to a pod's
stdout and times how long `kubectl logs` takes to show every line. It runs on the ordinary
pod, the sandboxed pod, and
[`deploy/app-sandboxed-log-raised.yaml`](deploy/app-sandboxed-log-raised.yaml), which is
`app-sandboxed` with the limit raised to 20M:

```yaml
metadata:
  name: app-sandboxed-log-raised
  annotations:
    sandbox.amazonaws.com/log-bandwidth: "20M"   # <-- the only change from app-sandboxed
```

```bash
kubectl apply -f deploy/app-sandboxed-log-raised.yaml &&
kubectl -n sandbox-logging wait pod/app-sandboxed-log-raised --for=condition=Ready --timeout=300s
scripts/run-log-burst.sh app-standard app-sandboxed app-sandboxed-log-raised
```

```text
== app-standard: 4 MB to stdout
wrote 4000 lines (4.0 MB) in 0.1s = 493.2 Mbit/s
kubectl logs shows 4000 of 4000 lines 2s after the burst started
== app-sandboxed: 4 MB to stdout
wrote 4000 lines (4.0 MB) in 0.6s = 55.9 Mbit/s
kubectl logs shows 4000 of 4000 lines 17s after the burst started
== app-sandboxed-log-raised: 4 MB to stdout
wrote 4000 lines (4.0 MB) in 0.0s = 1446.2 Mbit/s
kubectl logs shows 4000 of 4000 lines 3s after the burst started
```

The block leaves out the `pod/... created` and `condition met` lines.

The symptom is late logs, not lost ones: every line arrived from all three pods. The
sandboxed pod's burst took 17 seconds to show in full, about 1.9 Mbit/s over the 4 MB and the
time the script measures from (which includes starting `kubectl exec`), near the documented
2 Mbit/s. The ordinary pod's took 2 seconds, and with the annotation at 20M the sandboxed pod's
took 3. The time a write takes is not the symptom to watch for this size: the app's writes
returned in under a second, and the lines queued inside the sandbox.

If a sandboxed pod's logs arrive minutes behind, raise `sandbox.amazonaws.com/log-bandwidth`
on the pod, or log less to stdout. This may change in future releases.

## Confidential mode

This blueprint uses `isolated-sandbox`, and was not run in `confidential-sandbox`. In
confidential mode the parent instance, the node, is untrusted, and two things follow for a
log sidecar:

- **The sidecar is part of the pod's policy.** Every container is admitted against the
  pod's Cedar policy, whose `CreateContainer` context carries the image, the command, the
  mounts and the capabilities (Amazon EKS User Guide, *Cedar policy schema reference*). So the
  `kernel-log` and `fluent-bit` containers, and `kernel-log`'s `CAP_SYSLOG`, must be in the
  policy you generate, as the app is.
- **Every log line that leaves the guest is data you hand out.** Output 1 goes through the
  node, which confidential mode does not trust, so the node can read every line. Output 2 goes
  to CloudWatch Logs, so whoever can read that log group can read every line. Log only what you
  would let the node or those readers see.

## Good to know

- **A sandboxed pod's stdout and stderr arrive as one stream.** On the run shown, the node
  recorded the sandboxed pod's stderr lines on the `stdout` stream (step 4), and a stdout line
  and a stderr line written together sometimes ran into one line. This is what the run
  measured, not something the User Guide states:

  ```bash
  kubectl -n sandbox-logging logs app-sandboxed | grep -vE '^(stdout|stderr) app-sandboxed seq=[0-9]+$' | head
  ```

  ```text
  stdout app-sandboxed seq=6stderr app-sandboxed seq=6

  stdout app-sandboxed seq=16stderr app-sandboxed seq=16

  stdout app-sandboxed seq=19stderr app-sandboxed seq=19

  ```

  If you need the two apart, write a level into each line, or send structured logs through
  the sidecar. This may change in future releases.
- **The kernel log is read with `syslog(2)`, which needs `CAP_SYSLOG`.** In a separate probe on
  the same cluster, a container in the sandbox had no `/dev/kmsg`, even with
  `privileged: true`. With a `hostPath` of `/dev/kmsg` the device appeared, and opening it
  failed with `Operation not permitted`, even privileged. Reading the kernel buffer with
  `syslog(2)` (what `dmesg` does) worked from a container running as UID 0 with only
  `CAP_SYSLOG`, and failed for a non-root container with no capabilities. So this blueprint
  copies the log with `syslog(2)` rather than using Fluent Bit's `kmsg` input. The first read
  returns the guest's boot messages too, about a thousand lines. This may change in future
  releases.
- **The Pod Identity credentials reach every container in the pod**, not only the sidecar:
  the association is per ServiceAccount, and the pod has one. Give the role only what the
  sidecar needs, as this one does.
- **The node cannot measure the sandbox's scratch disk.** The Amazon EKS User Guide
  (*Considerations*) says ephemeral storage usage for `emptyDir` volumes and the writable
  layer reports as zero, because the data lives inside the sandbox. A log file that grows
  forever fills the sandbox's disk without the kubelet seeing it, so rotate it, or let the
  sidecar ship it and keep it short. This may change in future releases.
- **One sidecar per sandboxed pod.** A node DaemonSet cannot read a sandbox's files, syslog or
  kernel, so the collector has to be in each pod that needs it. This may change in future
  releases.

## Clean up

Set the variables again, for a new shell, and confirm the `kubectl` context is the cluster
in `CLUSTER_NAME`:

```bash
export CLUSTER_NAME=sandbox-demo AWS_REGION=us-west-2
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export LOG_GROUP=/eks-nitro-sandbox/logging
export SIDECAR_ROLE=logging-sidecar CWAGENT_ROLE=logging-cwagent
kubectl config current-context
```

Then print the marks on what the blueprint made: the namespace, the sidecar role, the log
group, the add-on and the add-on's role. Each line that prints `logging` is this
blueprint's. A line that prints anything else, or an error, is not, and the commands below
leave it:

```bash
kubectl get namespace sandbox-logging -o jsonpath='{.metadata.labels.sample}{"\n"}'
aws iam list-role-tags --role-name $SIDECAR_ROLE --query "Tags[?Key=='ManagedBy'].Value" --output text
aws logs list-tags-for-resource \
  --resource-arn arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP} \
  --query 'tags.ManagedBy' --output text
aws eks describe-addon --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability \
  --query 'addon.tags.ManagedBy' --output text
aws iam list-role-tags --role-name $CWAGENT_ROLE --query "Tags[?Key=='ManagedBy'].Value" --output text
```

Then delete what the blueprint made. Each delete runs only if its mark reads `logging`:

- The Pod Identity association, only if the namespace's mark and the association's own tag
  read `logging`. Then the namespace, which takes every pod, the ConfigMaps and the
  ServiceAccount with it.
- The sidecar role, and the log group.
- The policy copy in `$POLICY`.

```bash
if [ "$(kubectl get namespace sandbox-logging -o jsonpath='{.metadata.labels.sample}')" = logging ]; then
  for id in $(aws eks list-pod-identity-associations --cluster-name $CLUSTER_NAME \
                --namespace sandbox-logging --service-account logging-sidecar \
                --query 'associations[].associationId' --output text); do
    [ "$(aws eks describe-pod-identity-association --cluster-name $CLUSTER_NAME --association-id $id \
         --query 'association.tags.ManagedBy' --output text)" = logging ] &&
      aws eks delete-pod-identity-association --cluster-name $CLUSTER_NAME --association-id $id >/dev/null
  done
  kubectl delete namespace sandbox-logging
fi
[ "$(aws iam list-role-tags --role-name $SIDECAR_ROLE \
     --query "Tags[?Key=='ManagedBy'].Value" --output text)" = logging ] &&
  aws iam delete-role-policy --role-name $SIDECAR_ROLE --policy-name cloudwatch-logs-one-group &&
  aws iam delete-role --role-name $SIDECAR_ROLE
[ "$(aws logs list-tags-for-resource \
     --resource-arn arn:aws:logs:${AWS_REGION}:${ACCOUNT_ID}:log-group:${LOG_GROUP} \
     --query 'tags.ManagedBy' --output text)" = logging ] &&
  aws logs delete-log-group --log-group-name $LOG_GROUP
[ -n "${POLICY:-}" ] && rm -f "$POLICY"
```

In a new shell `POLICY` is unset, so the last line does nothing. The copy holds only the
role's policy, no secret, in your system's temporary folder.

The CloudWatch Observability add-on is a per-cluster install. Remove it only if you installed
it in step 1 and nothing else on the cluster uses it. The commands delete it only if its tag
reads `logging`, wait until it is gone, and then delete its role only if the role's tag reads
`logging` too. An add-on that was on the cluster before step 1 has no such tag, so it stays:

```bash
[ "$(aws eks describe-addon --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability \
     --query 'addon.tags.ManagedBy' --output text)" = logging ] &&
  aws eks delete-addon --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability >/dev/null &&
  aws eks wait addon-deleted --cluster-name $CLUSTER_NAME --addon-name amazon-cloudwatch-observability &&
  [ "$(aws iam list-role-tags --role-name $CWAGENT_ROLE \
       --query "Tags[?Key=='ManagedBy'].Value" --output text)" = logging ] &&
  aws iam detach-role-policy --role-name $CWAGENT_ROLE \
    --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy &&
  aws iam delete-role --role-name $CWAGENT_ROLE
```

To remove the cluster, see the
[hello sandbox](../../getting-started/hello-sandbox/README.md) clean up.

### Left behind

The commands above do not remove these:

- The cluster stays, with the container images its nodes pulled for these pods.
- The CloudWatch Observability add-on and its `$CWAGENT_ROLE` role stay, unless you ran the
  add-on block above and both tags read `logging`.
- The add-on's log groups stay. Its agents create them, not a command on this page, so
  nothing here tags them, and other workloads on the cluster may write to them too. Leave
  them:

  - `/aws/containerinsights/$CLUSTER_NAME/application`
  - `/aws/containerinsights/$CLUSTER_NAME/dataplane`
  - `/aws/containerinsights/$CLUSTER_NAME/host`
  - `/aws/containerinsights/$CLUSTER_NAME/performance`

- A namespace, association, role, log group or add-on whose mark did not read `logging`
  stays. It belongs to someone else.
