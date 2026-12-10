# Compute PCR17 from the policy annotation

A sandbox measures the pod's policy into the register `PCR17`, and AWS KMS can release a key only
when the attested `PCR17` equals a value you set in the key policy. The Amazon EKS User Guide
(*Isolated and confidential pods*, *Cedar policies*) shows how to get that value from the
policy generator, before any pod runs. This blueprint answers the question a reader asks next:
does the `sandbox.amazonaws.com/policy` annotation fully determine `PCR17`, and can you compute
it from the annotation alone? It does, and you can. A small script does it with no cluster and no
AWS account, and eight live sandbox pods show the value it prints is the value the sandbox attests.

The workload is a few lines of Python that ask the pod's own Nitro Secure Module for an
attestation document and print the `PCR17` in it. Eight pods run it in an `isolated-sandbox` or a
`confidential-sandbox`, each with a policy annotation chosen to show one thing, and an ordinary pod
runs it for comparison. Every sandbox pod boots network-isolated
(`sandbox.amazonaws.com/network-isolated: "true"`), because the workload needs no network.

Before you start, review the [prerequisites and shared setup](../../README.md#prerequisites) on the
home page, and run the [hello sandbox](../../getting-started/hello-sandbox/README.md) blueprint first so
you have a cluster with the runtime classes. The [Confidential sandboxes](../../confidential/README.md#the-policy-and-its-measurement)
page says what `PCR17` is for and shows the KMS key policy that uses it. The
[cedar policy](../cedar-policy/README.md) blueprint shows what a generated policy contains. The
commands below use files from this repository, so clone it and run them from this blueprint's folder:

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/policy/pcr17-from-annotation
```

You need Python 3 (standard library only) and `openssl` on your machine, and the policy generator
the Amazon EKS User Guide names, `eks-nitro-sandbox-genpolicy`, on your `PATH`. See the guide's
*Cedar policies* page for the generator and how to obtain it; set `GENPOLICY` if your copy is named
differently. The generator reports no version string of its own. The only pinned artifact is the
workload image, `public.ecr.aws/docker/library/python:3.12-slim`, which the generator resolves to a
digest. A run creates no AWS resources and no Pod Identity association: nine small pods run until you clean
up (each sleeps for an hour after it prints).

## Overview

![A pod manifest with the sandbox.amazonaws.com/policy annotation sits on the left, outside the AWS Cloud frame. An arrow labelled apply carries it into an EKS node, the parent instance, inside the AWS Cloud, where the shim does step 1, base64 decode and gunzip if the bytes start with 1f 8b. An arrow leads from the shim into a Nitro sandbox pod frame, labelled isolated-sandbox or confidential-sandbox, to the guest agent, which does step 2, SHA-384 of the bytes, and step 3, extend the register once. An arrow leads to the Nitro Secure Module, which holds PCR17. An arrow labelled attestation document leads from the Nitro Secure Module to the workload, which reads PCR17. A second arrow labelled same annotation value leaves the pod manifest and goes down to a box at the bottom left, pcr17.py on your machine, which needs no cluster. In that box, pcr17.py decodes, computes SHA-384 and extends once, and produces PCR17. A two-way arrow labelled same value joins that PCR17 to the PCR17 in the Nitro Secure Module.](images/figure-1-pcr17-from-annotation.png)

*Figure 1: The annotation reaches the sandbox, which hashes it into `PCR17`. The script on your machine hashes the same annotation the same way.*

- **The annotation is the only input you need.** In every case the run varied (the policy,
  gzip or none, whitespace, no annotation, the runtime class, the pod's name, hostname and one
  environment variable), the attested `PCR17` equalled the value computed from the annotation.
- **The computation is three steps.** Decode the annotation, hash the bytes, extend the register
  once. [`scripts/pcr17.py`](scripts/pcr17.py) does it offline.
- **It matches the generator.** Where the generator made the annotation, its predicted value is
  the attested value too. The script is the way to get the value when you did not use the
  generator to make the annotation you apply.

## Files

| File | What it is |
|---|---|
| [`scripts/pcr17.py`](scripts/pcr17.py) | Prints `PCR17` for an annotation value. Python 3, standard library only, no cluster needed. |
| [`scripts/test_pcr17.py`](scripts/test_pcr17.py) | Offline checks of the script against `openssl`. |
| [`scripts/setup.sh`](scripts/setup.sh) | Generates the policies, renders the nine pods and starts them. |
| [`scripts/verify.sh`](scripts/verify.sh) | Reads each pod's attested `PCR17` and compares it with the annotation's value and the generator's. |
| [`scripts/clean.sh`](scripts/clean.sh) | Removes the namespace. |
| [`deploy/pod.yaml`](deploy/pod.yaml), [`deploy/namespace.yaml`](deploy/namespace.yaml) | The pod and the namespace `setup.sh` renders. |
| [`src/read_pcr17.py`](src/read_pcr17.py) | The workload: asks the pod's Nitro Secure Module for an attestation document and prints `PCR17`. |
| [`policy/confidential-profile.yaml`](policy/confidential-profile.yaml) | The generator profile for the confidential pod, the same one as in the [cedar policy](../cedar-policy/README.md) blueprint. |

## How it works

**Step 1: Compute `PCR17` from an annotation.** Three things happen to the annotation value on its
way to the register. The sandbox's shim decodes it from base64, and unzips it when the bytes start
with the gzip signature `1f 8b`. The bytes that result are the envelope JSON. The guest agent hashes the envelope JSON, exactly as
it is, with SHA-384, and extends the register once with that hash:
`PCR17 = SHA-384(48 bytes of 0x00 || SHA-384(envelope JSON))`. The Amazon EKS User Guide, *Cedar
policies*, documents the SHA-384 of the envelope JSON; the rest of the transcript is what the live run
below confirms. Here are the same steps by hand, on the annotation of a running pod
(`iso-generated`, set up in Step 3):

```bash
kubectl --context "$KUBE_CONTEXT" -n pcr17-sample get pod iso-generated \
  -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/policy}' > annotation.b64
base64 -d annotation.b64 | head -c 2 | xxd -p
base64 -d annotation.b64 | gunzip | head -c 150
base64 -d annotation.b64 | gunzip | wc -c
(head -c 48 /dev/zero; base64 -d annotation.b64 | gunzip | openssl dgst -sha384 -binary) | openssl dgst -sha384 -hex
```

```text
1f8b
{"version":1,"admission_policy":"// Admission: blanket permit (no admission checks enabled)\npermit(\n    principal,\n    action == Agent::Action::\"C
3235
SHA2-384(stdin)= 8055931db78dcd50a9540085c35c393c0e501fd89f725ea591cc8b7a114cbd5a2818c1509b8cd2eb3f225bc8be8ca2c6
```

Abridged: the first line, `1f8b`, is the gzip signature. The
last line is `PCR17` for this annotation, computed with `openssl` alone. The script does the same
and can show each step:

```bash
./scripts/pcr17.py --file annotation.b64 --explain
```

```text
envelope JSON bytes:   3235
envelope JSON sha384:  902ba977a3dad8b9706305115f4d69921d877aa5dc48360a0a5757b811fee81c7cba497196b96280003d2d280e3223eb
register before:       000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000
PCR17:                 8055931db78dcd50a9540085c35c393c0e501fd89f725ea591cc8b7a114cbd5a2818c1509b8cd2eb3f225bc8be8ca2c6
```

**Step 2: Check the script on your machine.** No cluster is involved. The checks compare the
script with `openssl`, hand it a matching value and a mismatched one, and hand it annotations that the shim's decoder or the agent's parser refuses:

```bash
python3 -m unittest -v scripts/test_pcr17.py
```

```text
test_changed_policy_changes_pcr17 (scripts.test_pcr17.Pcr17Test.test_changed_policy_changes_pcr17) ... ok
test_compression_is_transport_only (scripts.test_pcr17.Pcr17Test.test_compression_is_transport_only) ... ok
test_empty_annotation_is_the_permit_all_envelope (scripts.test_pcr17.Pcr17Test.test_empty_annotation_is_the_permit_all_envelope) ... ok
test_expect_accepts_a_match_and_refuses_a_mismatch (scripts.test_pcr17.Pcr17Test.test_expect_accepts_a_match_and_refuses_a_mismatch) ... ok
test_file_input_ignores_the_trailing_newline (scripts.test_pcr17.Pcr17Test.test_file_input_ignores_the_trailing_newline) ... ok
test_matches_openssl (scripts.test_pcr17.Pcr17Test.test_matches_openssl) ... ok
test_no_annotation_is_the_permit_all_envelope (scripts.test_pcr17.Pcr17Test.test_no_annotation_is_the_permit_all_envelope) ... ok
test_refuses_what_the_runtime_parser_refuses (scripts.test_pcr17.Pcr17Test.test_refuses_what_the_runtime_parser_refuses) ... ok
test_refuses_what_the_sandbox_refuses (scripts.test_pcr17.Pcr17Test.test_refuses_what_the_sandbox_refuses) ... ok
test_same_policy_with_other_bytes_changes_pcr17 (scripts.test_pcr17.Pcr17Test.test_same_policy_with_other_bytes_changes_pcr17) ... ok
test_unreadable_file_exits_2_not_1 (scripts.test_pcr17.Pcr17Test.test_unreadable_file_exits_2_not_1) ... ok

----------------------------------------------------------------------
Ran 11 tests in 0.060s

OK
```

**Step 3: Start the pods and read their attested `PCR17`.** `scripts/setup.sh` generates the
policies with the generator, renders `deploy/pod.yaml` nine times, and applies the pods. Set the
context of your cluster first. The script never uses the current context, and it creates the
namespace only when it is absent.

```bash
export KUBE_CONTEXT=<your kube context>
export GENPOLICY=eks-nitro-sandbox-genpolicy   # the generator's command
./scripts/setup.sh
```

```text
...
pod/iso-generated condition met
pod/iso-uncompressed condition met
pod/iso-spaced condition met
pod/iso-changed condition met
pod/iso-none condition met
pod/iso-permit-all condition met
pod/conf-generated condition met
pod/conf-permit-all condition met
pod/ordinary condition met

All pods are Ready. Next: KUBE_CONTEXT=sandbox-demo ./scripts/verify.sh
```

Abridged. Here is the pod, the part of [`deploy/pod.yaml`](deploy/pod.yaml) that matters. `setup.sh`
fills in the runtime class, the namespace, the name and the annotation, and puts the text of
[`src/read_pcr17.py`](src/read_pcr17.py) in the container's `python3 -c` argument, so there is no image
to build:

```yaml
spec:
  runtimeClassName: <RUNTIME_CLASS>
  automountServiceAccountToken: false
  enableServiceLinks: false
  terminationGracePeriodSeconds: 0
  securityContext:
    runAsUser: 65534
    runAsGroup: 65534
    runAsNonRoot: true
    supplementalGroupsPolicy: Strict
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: main
      image: public.ecr.aws/docker/library/python:3.12-slim
      imagePullPolicy: IfNotPresent
      command: ["python3", "-c", "<READER>"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop:
            - ALL
```

The reader sends one request to `/dev/nsm` and reads the register out of the document that comes
back:

```python
# {"Attestation": {"user_data": null, "nonce": null, "public_key": null}} in CBOR.
REQUEST = (
    b"\xa1\x6bAttestation\xa3"
    b"\x69user_data\xf6\x65nonce\xf6\x6apublic_key\xf6"
)

...

def attestation_document():
    request = ctypes.create_string_buffer(REQUEST, len(REQUEST))
    response = (ctypes.c_uint8 * RESPONSE_MAX)()
    # struct nsm_message { struct iovec request; struct iovec response; }
    message = bytearray(
        struct.pack(
            "PNPN",
            ctypes.addressof(request),
            len(REQUEST),
            ctypes.addressof(response),
            RESPONSE_MAX,
        )
    )
    with open("/dev/nsm", "r+b", buffering=0) as device:
        fcntl.ioctl(device, NSM_IOCTL, message)
    length = struct.unpack("PNPN", bytes(message))[3]
    answer, _ = decode(bytes(response[:length]))
    return answer["Attestation"]["document"]


def pcr(document, index):
    cose, _ = decode(document)
    payload, _ = decode(cose[2])
    return payload["pcrs"][index].hex()
```

It does not verify the document's signature, because it only reads its own pod's value. The relying
party does that: AWS KMS verifies the document before it compares `PCR17` with the key policy.

The nine pods, and what each is for:

| Pod | Runtime class | Annotation |
|---|---|---|
| `iso-generated` | `isolated-sandbox` | From the generator, isolated profile. |
| `iso-uncompressed` | `isolated-sandbox` | The same envelope, base64 only, no gzip. |
| `iso-spaced` | `isolated-sandbox` | The same envelope pretty-printed with `jq`, then gzip and base64. Same meaning, different bytes. |
| `iso-changed` | `isolated-sandbox` | From the generator with `--deny-exec`: a different policy. |
| `iso-none` | `isolated-sandbox` | None. |
| `iso-permit-all` | `isolated-sandbox` | The permit-all envelope. The pod also has an environment variable and a hostname that `iso-none` does not. |
| `conf-generated` | `confidential-sandbox` | From the generator, with the profile in this folder. |
| `conf-permit-all` | `confidential-sandbox` | The same permit-all annotation as `iso-permit-all`. |
| `ordinary` | none | None. An ordinary pod, for comparison. |

**Step 4: Compare the attested value with the one computed from the annotation.**
`scripts/verify.sh` reads each pod's annotation from the API, runs `pcr17.py` on it, reads the
`PCR17` the pod printed from its own attestation document, and compares both with the generator's
prediction where there is one:

```bash
./scripts/verify.sh
```

```text
POD               SOURCE      PCR17 (first 24 hex characters)
iso-generated     attested    8055931db78dcd50a9540085
                  annotation  8055931db78dcd50a9540085
                  generator   8055931db78dcd50a9540085
iso-uncompressed  attested    8055931db78dcd50a9540085
                  annotation  8055931db78dcd50a9540085
iso-spaced        attested    38d4e4e8c0e6086b362b8f3b
                  annotation  38d4e4e8c0e6086b362b8f3b
iso-changed       attested    027c5459da8332823fd4344c
                  annotation  027c5459da8332823fd4344c
                  generator   027c5459da8332823fd4344c
iso-none          attested    8d833c2f8409829adfffa89e
                  annotation  8d833c2f8409829adfffa89e
iso-permit-all    attested    8d833c2f8409829adfffa89e
                  annotation  8d833c2f8409829adfffa89e
conf-generated    attested    f48905fbbb329b98f7eb9b7a
                  annotation  f48905fbbb329b98f7eb9b7a
                  generator   f48905fbbb329b98f7eb9b7a
conf-permit-all   attested    8d833c2f8409829adfffa89e
                  annotation  8d833c2f8409829adfffa89e

== a mismatch is refused ==
  refused: iso-changed's attested PCR17 is not the value iso-generated's annotation gives

== which pods share a PCR17 ==
f48905fbbb329b98f7eb9b7a  conf-generated
8d833c2f8409829adfffa89e  conf-permit-all, iso-none, iso-permit-all
027c5459da8332823fd4344c  iso-changed
8055931db78dcd50a9540085  iso-generated, iso-uncompressed
38d4e4e8c0e6086b362b8f3b  iso-spaced
```

Each pod's attested value equals the value computed from its annotation, and, for the three pods
whose annotation came from the generator, equals the generator's prediction. The block shows the
first 24 hexadecimal characters of each value; the script compares all 96. The last check in
`verify.sh` holds the comparison to account: it hands the script `iso-generated`'s annotation and
the attested value of `iso-changed`, and the script must refuse. The same refusal from the
command line, and the match for comparison (`--expect` exits 0 for a match and 1 for a mismatch):

```bash
ATTESTED=$(kubectl --context "$KUBE_CONTEXT" -n pcr17-sample logs iso-generated | sed -n 's/^PCR17: *//p')
ANNOT_CHANGED=$(kubectl --context "$KUBE_CONTEXT" -n pcr17-sample get pod iso-changed \
  -o jsonpath='{.metadata.annotations.sandbox\.amazonaws\.com/policy}')
./scripts/pcr17.py "$ANNOT_CHANGED" --expect "$ATTESTED"; echo "exit $?"
./scripts/pcr17.py --file annotation.b64 --expect "$ATTESTED"; echo "exit $?"
```

```text
027c5459da8332823fd4344c36907fd2d338bfd24513146b79d8277fa8a7a353ec9bdfc2ea9c7c6f58d1c09b0140de1b
MISMATCH: the value above is not 8055931db78dcd50a9540085c35c393c0e501fd89f725ea591cc8b7a114cbd5a2818c1509b8cd2eb3f225bc8be8ca2c6
exit 1
8055931db78dcd50a9540085c35c393c0e501fd89f725ea591cc8b7a114cbd5a2818c1509b8cd2eb3f225bc8be8ca2c6
match
exit 0
```

**Step 5: Read what the run shows.** Each line below is what the table above shows, no more.

- **The same envelope gives the same `PCR17`, with or without gzip.** `iso-generated` and
  `iso-uncompressed` carry the same envelope, with and without gzip, and attest the same value.
  Compression is transport only.
- **The sandbox measures the bytes it receives, not their meaning.** `iso-spaced` carries the same
  policy, parsed, as `iso-generated`, with different whitespace (3249 bytes against 3235). Its
  attested `PCR17` is different. The generator's `--encode-envelope` option re-serializes an
  envelope before it predicts, so it prints `iso-generated`'s value for this envelope, which is not
  what `iso-spaced` attests. If you edit an envelope by hand, take `PCR17` from the annotation you
  apply, with `pcr17.py`, or apply the annotation the generator printed. The output is on
  [the contrast below](#the-generators-re-encoding-contrast).
- **A different policy gives a different `PCR17`.** `iso-changed` has a policy that denies exec,
  and attests a different value from `iso-generated`.
- **An isolated pod with no annotation is measured too.** `iso-none` attests the value
  `pcr17.py --no-annotation` prints, which is the value for the permit-all envelope. Setting that
  envelope as the annotation, as `iso-permit-all` does, gives the same value.
- **The runtime class, the pod's name, hostname and an environment variable did not change the value.** `iso-none`,
  `iso-permit-all` and `conf-permit-all` attest the same `PCR17`. They differ in runtime class,
  name, hostname and environment variable.
- **A confidential pod needs the annotation.** With the annotation removed from `conf-generated`
  (the same pod, rendered by `setup.sh`, applied without it), the pod does not start, and its events say,
  abridged to the end of the message:

  ```bash
  jq 'del(.metadata.annotations["sandbox.amazonaws.com/policy"]) | .metadata.name = "conf-none"' \
    "$(git rev-parse --show-toplevel)/tmp/pcr17-from-annotation/conf-generated.json" \
    | kubectl --context "$KUBE_CONTEXT" apply -f -
  kubectl --context "$KUBE_CONTEXT" -n pcr17-sample get events --field-selector involvedObject.name=conf-none \
    -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' | grep -m1 -o 'CreateSandbox: [^"]*'
  ```

  ```text
  CreateSandbox: resolve sandbox policy: Other: confidential-sandbox requires the sandbox.amazonaws.com/policy annotation; a policy is required in confidential mode (default-deny is enforced)
  ```

  This block is from an earlier run of the same, unchanged setup.

**Step 6: Prove the pods ran in a sandbox.** The workload also prints what it sees of its machine.
The sandbox pods show the guest's own kernel build, virtio disks and, because they are
network-isolated, no IPv4 address other than loopback. The ordinary pod runs on the node and shows the node's:

```text
-- iso-generated
kernel:  6.18.62 #1 SMP PREEMPT_DYNAMIC Fri Nov 13 22:09:34 UTC 2026
disks:   dm-0 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc
ifaces:  dummy0 lo
addrs:
routes:  0
dns:     no answer
-- conf-generated
kernel:  6.18.62 #1 SMP PREEMPT_DYNAMIC Fri Nov 13 22:09:34 UTC 2026
disks:   dm-0 dm-1 dm-2 loop0 loop1 loop2 loop3 loop4 loop5 loop6 loop7 vda vdb vdc
ifaces:  dummy0 lo
addrs:
routes:  0
dns:     no answer
-- ordinary
kernel:  6.18.62 #2 SMP PREEMPT_DYNAMIC Fri Nov 13 22:13:38 UTC 2026
disks:   dm-0 nvme0n1 nvme1n1 zram0
ifaces:  eth0 lo
addrs:   169.254.1.1 192.168.182.100
routes:  2
dns:     answer
```

The guest kernel build (`#1`, built at 22:09) differs from the node's (`#2`, built at 22:13), the
sandbox's disks are `vda`, `vdb` and `vdc` where the ordinary pod's are NVMe, and the sandbox pods
have no IPv4 address other than loopback, no route and no answer to a name lookup. `dummy0` has no
address and nothing routes through it. For why the network-isolated guest shows `dummy0`, see the
[cedar policy](../cedar-policy/README.md#good-to-know) blueprint. To restrict where a pod that does
have a network can connect, see the [network policy](../../isolation/network-policy/README.md)
blueprint.

## The generator's re-encoding contrast

The output behind the second bullet in Step 5: the generator's prediction for the pretty-printed
envelope, and what `iso-spaced` attested. The envelope is the one inside `iso-generated`'s
annotation, rewritten by `jq .`:

```bash
base64 -d annotation.b64 | gunzip > envelope.json
jq . envelope.json > envelope-pretty.json
wc -c envelope.json envelope-pretty.json | head -2
eks-nitro-sandbox-genpolicy --encode-envelope envelope-pretty.json 2>&1 | grep -A1 'Predicted PCR17'
kubectl --context "$KUBE_CONTEXT" -n pcr17-sample logs iso-spaced | sed -n 's/^PCR17: *//p'
```

The first two lines are the sizes, the next two the generator's prediction, and the last line what
`iso-spaced` attested:

```text
3235 envelope.json
3249 envelope-pretty.json
--- Predicted PCR17 ---
8055931db78dcd50a9540085c35c393c0e501fd89f725ea591cc8b7a114cbd5a2818c1509b8cd2eb3f225bc8be8ca2c6
38d4e4e8c0e6086b362b8f3bf8eb42f1a49853b52fb43d01512d1138629f25df3afb3fa260da1fc3178dce67d3369ac5
```

## Good to know

- **The value is for the annotation as applied.** `PCR17` is a function of the annotation's decoded
  bytes. Apply the annotation you computed from, and the pod attests that value. The guide's
  generator prints the same value for the annotation it prints.
- **What the run covered.** One runtime build and the pods above. The run varied the policy, its
  encoding, the absence of an annotation, the runtime class, and the pod's name, hostname,
  environment variable. It did not vary the cluster, the Region, the image or the pods' resources, and every sandbox pod is network-isolated.
- **Use `PCR8:ServiceName` beside `PCR17`.** The key policy conditions in the Amazon EKS User Guide
  pair `kms:RecipientAttestation:PCR17` with `kms:RecipientAttestation:PCR8:ServiceName` set to
  `eks.amazonaws.com`. The Confidential sandboxes page shows the full key policy.
- **Another namespace.** The commands on this page use `pcr17-sample`. Set `NAMESPACE` before the
  scripts to use another one, and replace it in the commands.
- **The reader does not check a signature.** The script reads its own pod's document. A party that
  receives a document from someone else, such as KMS, verifies the signature first.
- **The pods keep running.** Each pod sleeps an hour after it prints, then restarts and prints again, so `verify.sh` can read its logs until you clean up.

## Clean up

Set `KUBE_CONTEXT` again in a new shell, then remove the blueprint:

```bash
./scripts/clean.sh
```

`clean.sh` deletes the namespace only after confirming it carries this blueprint's managed-by label,
checks that it is gone, and exits non-zero otherwise. The blueprint creates no AWS resources, so there
is nothing to delete in the account, and no cluster-wide setting to undo. To remove the cluster,
follow the [hello sandbox clean up](../../getting-started/hello-sandbox/README.md#clean-up).
