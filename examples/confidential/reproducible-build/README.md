# Reproduce the build and verify the KMS gate

A confidential sandbox boots its Cedar policy inside the guest VM and measures it into
PCR17. A KMS key policy that gates on that measurement decrypts a value encrypted under the key only for a pod
that presents the expected attestation. Because the Cedar policy embeds the image digest,
the measurement is determined entirely by the build.

This blueprint shows the full chain: build an image reproducibly, predict its PCR17 from
the digest, set a KMS key policy that expects that value, run the pod in a confidential
sandbox, and show that any operator can verify every link independently, and that a one-line
source change produces a different measurement the gate refuses.

[Prerequisites](../../README.md#prerequisites) — the same cluster from Getting started, plus
two more tools:

- `eks-nitro-sandbox-genpolicy` — the Cedar policy generator. The Amazon EKS User Guide
  explains what it generates in
  [*Run a pod in confidential mode*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-confidential-setup.html#sandboxing-cedar-profiles)
  and where to get it in
  [*Download and verify the runtime binaries*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-download-binaries.html).
- Docker or Podman, for the Nix build container.

```bash
git clone https://github.com/aws-samples/sample-eks-nitro-sandbox.git
cd sample-eks-nitro-sandbox/examples/confidential/reproducible-build
```

Copy `.env.example` to `.env` and fill in your cluster name and Region. Set `GENPOLICY`
to the path of the policy generator if it is not on `PATH` as `eks-nitro-sandbox-genpolicy`.
Set `KUBE_CONTEXT` if you use a named context.

The generator is a Linux binary. On macOS, or on any machine where it does not run
directly, run it in a container with
[`scripts/genpolicy-container.sh`](scripts/genpolicy-container.sh): set `GENPOLICY_BIN` to
the Linux binary for your machine's architecture (`aarch64` on Apple silicon) and point
`GENPOLICY` at the wrapper, both as absolute paths in `.env`:

```bash
GENPOLICY_BIN=/path/to/eks-nitro-sandbox-genpolicy
GENPOLICY_PLATFORM=linux/arm64   # only with the aarch64 binary; the default is linux/amd64
GENPOLICY=/path/to/sample-eks-nitro-sandbox/examples/confidential/reproducible-build/scripts/genpolicy-container.sh
```

The wrapper runs the binary in a pinned `amazonlinux:2023` container with your container
runtime (`CONTAINER_RUNTIME`). It mounts the repository at its own path, so the scripts'
paths work unchanged, and mounts only the registry credentials the scripts write for the
generator, read-only.

## Overview

The key idea: an OCI image digest is a fixed point in the build. The Cedar policy generator
reads that digest and the pod manifest, then computes the PCR17 the confidential sandbox
will measure at boot. Write that prediction into a KMS key policy, and the key becomes
inaccessible to any pod whose build differs by even one byte.

This blueprint shows:

- **The same source always produces the same OCI digest.** The Nix flake locks nixpkgs and
  nix2container to pinned commits, names exactly the source files the build reads, and
  removes the random build directory from the binary with a Rust `--remap-path-prefix` flag.
  Two operators on different machines get the same digest from the same commit.
- **The key policy is set once, before the pod starts.** The Cedar policy generator reads
  the pod manifest and the pushed image digest, predicts PCR17, and writes it into the KMS
  key policy. The key is never accessible without that exact measurement.
- **Any operator can verify the chain read-only.** `verify.sh` rebuilds the image from an
  empty Nix store, compares its digest with ECR, predicts PCR17 from the rebuilt digest, and
  checks the prediction against the live key policy. No shared state from `setup.sh` is used.
- **A one-line source change breaks the gate.** Changing the application banner rebuilds to
  a different OCI digest. The generator predicts a different PCR17 for that build. The
  unchanged KMS key refuses the changed pod.
- **The decrypt endpoint is a decryption oracle, within three bounds**, named in the Decrypt
  section below.

*Figure 1: The build chain, the attestation gate, and the independent verify path.*

![The build chain. Left of the diagram: a source box and a nixos/nix build container outside the AWS Cloud, connected by a build arrow. The nix build pushes to Amazon ECR inside the cloud. A policy generator outside the cloud reads the image digest from ECR and feeds the predicted PCR17 to AWS KMS. The KMS key policy gates on that PCR17. Inside an EKS cluster frame and a Nitro sandbox pod frame, a Decrypt service receives the decrypted value on match. Below: a Verifier and a fresh Nix rebuild, with compare-digest arrows to ECR and predict-PCR17 arrows to the generator.](images/architecture.png)

### What makes a pod reproducible

The PCR17 that KMS checks depends on two inputs: the image and the pod spec. Both must be
fixed for the measurement to be predictable. The key checks PCR17 rather than PCR0 because
on EKS PCR0 measures the AWS guest system image, which is the same for every confidential
pod, while PCR17 measures this pod's Cedar policy and so changes with your build
([Why the key checks PCR17, not PCR0](#why-the-key-checks-pcr17-not-pcr0)).
The practices below apply to any workload.

1. **Choose a language you can build deterministically.** No language is reproducible by
   default. A compiled language with a lockfile yields one binary from pinned inputs; an
   interpreted one also ships an interpreter and packages, each a separate thing to pin,
   plus installers and bytecode caches that can add versions or timestamps of their own.
2. **Pin every build input**: the package set (here the nixpkgs commit), the builder image
   by digest, and the dependency lockfile (`src/Cargo.lock`).
3. **Build only from named source files**, so an edit to an unrelated file changes neither
   the digest nor PCR17.
4. **Remove nondeterminism from the output**: build paths embedded in the binary, and
   timestamps.
5. **Keep the image minimal and fully specified**: only what the service needs, and an
   explicit `Env`, so the runtime adds nothing the generator did not predict.
6. **Reference the image by digest**, `image@sha256:…`, from a repository with immutable
   tags, never by tag alone.
7. **Fix the pod spec too.** The Cedar policy measures the manifest as well as the image:
   its name, namespace, environment values and runtime profile. Changing any of them
   changes PCR17, even with the same image. Generate the policy from the pod's final spec,
   after any mutating admission webhook has changed it: a spec mutated afterwards no longer
   matches, and the pod is denied (Amazon EKS User Guide,
   [*Run a pod in confidential mode*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-confidential-setup.html)).
   Here the only mutation is the EKS Pod Identity webhook's, which `--with-pod-identity`
   covers.
8. **Predict, gate, then run.** Generate the policy from the digest, the manifest and the
   profile, write the predicted PCR17 into the key policy, and only then start the pod.
9. **Let anyone check it.** A third party rebuilds from an empty store, compares the digest
   with the registry, predicts PCR17 again and compares it with the live key policy.

### The decrypt service

The image runs one small Rust HTTP server, from `src/`. It has two endpoints:

- **`PUT /decrypt`** takes a KMS ciphertext as the request body. For each request the
  service generates a fresh 2048-bit RSA key pair. It asks the Nitro Security Module
  (`/dev/nsm`) for an attestation document that carries the public key, and calls KMS
  `Decrypt` with that document as the `Recipient`. KMS checks the document's PCRs against
  the key policy and returns the plaintext as `CiphertextForRecipient`: a CMS envelope
  encrypted to that public key (RSAES-OAEP SHA-256 key transport, AES-256-CBC content).
  The service unwraps the envelope with the private key and returns only the plaintext's
  SHA-256.
- **`GET /readings`** returns the kernel release, uptime, block devices and DMI product
  name the pod sees. Step 4 uses them to show where the pod ran.

Any other request gets 404. The service listens on `LISTEN_ADDR`, which defaults to
`127.0.0.1:8080`; `deploy/pod.yaml` sets it to `0.0.0.0:8080` so the Service and the
kubelet's HTTP probes can reach it.
It takes credentials from EKS Pod Identity and its Region from `AWS_REGION`. The source
files map one to one onto these steps: `http.rs` (requests), `attest.rs` (NSM), `kms.rs`
(`Decrypt`), `cms.rs` (the envelope), `readings.rs` and `main.rs` (the routes and
`BANNER`).

## Versions

| Component | Pin |
|-----------|-----|
| nixpkgs | nixos-26.05 commit `ab5c18fdedfc8f9bbc9d773f10a540790e2787a7` |
| nix2container | commit `42d1df94f001a9416ef08be7b305144074aca9d2` |
| nixos/nix (builder) | `sha256:9b6a776642088021e9251e7cdb47988747008178ca2f7398cb3e1b365bde3372` |
| Rust dependencies | pinned in `src/Cargo.lock` |

Both nixpkgs and nix2container commits are in `flake.lock`. The builder image digest is in
`scripts/build.sh`.

## Files

| File | Purpose |
|------|---------|
| `flake.nix` | Nix flake: the reproducible build definition |
| `flake.lock` | Pinned nixpkgs and nix2container commits |
| `scripts/setup.sh` | Builds the image, creates the KMS key with the full gate, starts the pods |
| `scripts/verify.sh` | Independent read-only verification of the full chain |
| `scripts/decrypt.sh` | Exercises the decrypt endpoint |
| `scripts/changed-source.sh` | Shows the gate refuses a changed build |
| `scripts/debug.sh` | Builds the debug image, runs the debug pod, and shows the production secret stays out of reach |
| `scripts/clean.sh` | Removes everything this blueprint created |
| `scripts/build.sh` | Runs the Nix build inside the pinned container |
| `deploy/pod.yaml` | The confidential-sandbox pod manifest |
| `deploy/plain-pod.yaml` | Ordinary pod for the sandbox-vs-node comparison |
| `deploy/service.yaml` | ClusterIP Service fronting the decrypt endpoint |
| `deploy/production-profile.yaml` | Cedar runtime profile for the production pod: logs and exec denied |
| `deploy/debug-profile.yaml` | Cedar runtime profile for the debug pod: exec, logs and termination logs allowed |
| `src/` | Rust source for the decrypt service |
| `../_shared/kms-key-policy.json` | Five-statement KMS key policy template |
| `../_shared/pod-identity/role-trust-policy.json` | Pod Identity IAM trust policy |

## Step 1: Run the setup.

`setup.sh` runs eight steps from first principles to both pods Ready:

```bash
./scripts/setup.sh
```

Output from a fresh run, abridged where marked `[...]`. The account ID, kube context, key and
association IDs, instance ID and local repository path are replaced with placeholders.

```text
== 1/8 check the tools, the cluster and the Region ==
  context:  <KUBE_CONTEXT>
== 2/8 create the ECR repository ==
  created ECR repository reproducible-build (<ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build)
== 3/8 build the application image and push it to ECR ==
[... Nix build and image copy output omitted ...]
digest=sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
pushed <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build:v1-0120ed8e17c1
  published <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build@sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0 (tag v1-0120ed8e17c1)
== 4/8 generate the Cedar policy ==
[... generated Cedar policy omitted ...]
  predicted PCR17: b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
  image digest pinned under CreateContainer permit: <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build@sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
== 5/8 create the pod's IAM role ==
  created IAM role arn:aws:iam::<ACCOUNT_ID>:role/reproducible-build-pod
  the role has no identity policies (0 inline, 0 attached)
== 6/8 create the KMS key ==
  created KMS key arn:aws:kms:us-west-2:<ACCOUNT_ID>:key/<KEY_ID>
  the gate releases the key only to this measurement
== 7/8 create the namespace, the service account and the association ==
namespace/reproducible-build created
serviceaccount/reproducible-build-pod created
  created Pod Identity association <ASSOCIATION_ID>
== 8/8 run the pods and the Service ==
pod/reproducible-build-demo created
service/reproducible-build created
  the approved pod is on <INSTANCE_ID>
pod/reproducible-build-plain created
  waiting for the approved pod to become Ready...
pod/reproducible-build-demo condition met
  the approved pod is Ready
  waiting for the plain pod to be Running...
pod/reproducible-build-plain condition met
  the plain pod is Running
reading kernel=6.18.62	reading kernel=6.18.62
reading uptime_s=29.26	reading uptime_s=25.18
reading disks=dm-0,dm-1,dm-2,loop0,loop1,loop2,loop3,loop4,loop5,loop6,loop7,vda,vdb,vdc	reading disks=dm-0,loop0,loop1,loop2,loop3,loop4,loop5,loop6,loop7,nvme0n1,nvme1n1,zram0
reading dmi_product=c8a.enclave	reading dmi_product=c8a.large
== the operator cannot read logs or run commands in the approved pod ==
  kubectl logs refused: Container logs are disabled by policy.
  kubectl exec refused: error: Internal error occurred: Internal error occurred: error executing command in container: failed to exec in container: failed to create exec "da11424d7bb30621dbf28261de24964206167a8558a56e5d3a1bc6586b425adb": policy denied Agent::Action::"Exec" on container "main" reasons=[] errors=[]

Both pods are running. Next:
  ./scripts/decrypt.sh   # PUT /decrypt through a port-forward to the Service
[... the remaining hints omitted ...]
```

The eight steps:

1. Check the tools, the cluster, and the Region.
2. Create the ECR repository (`reproducible-build`, or the name in `REPO_NAME`) with
   immutable tags, so a pushed tag always names the same digest.
3. Build the image inside the pinned nixos/nix container and push it to ECR.
4. Run the Cedar policy generator to predict PCR17.
5. Create the IAM role with the Pod Identity trust policy.
6. Create the KMS key with the full attestation gate from the start.
7. Create the namespace, the service account, and the Pod Identity association.
8. Apply the confidential-sandbox pod, the Service, and the plain comparison pod; wait for both pods.

Pass `--no-pods` to stop after step 7 and return before the pods start.

## Step 2: How the build stays deterministic.

**Why Rust.** The decrypt service is written in Rust for four reasons:

- **Reproducibility.** Cargo builds one binary from the sources and `Cargo.lock`, and
  nothing is installed or resolved when the image is built or started.
- **Memory safety.** The service parses untrusted HTTP and CMS input in the process that
  holds the plaintext. Its own code has no `unsafe` blocks, so the compiler rules out
  buffer overflows and use-after-free there.
- **Efficiency.** There is no interpreter or garbage collector, so the service uses little
  CPU and memory and fits easily in the guest VM, which is sized from the pod's requests
  (1 CPU, 1 GiB).
- **Pod size.** The image holds the binary, what it links and the CA bundle, and nothing
  else: no shell, no package manager, no runtime.

Rust is not deterministic out of the box either; the build directory fix below is the one
change it needed.

The Nix flake in `flake.nix` builds the Rust binary and assembles the OCI image. These
properties keep the output identical on every machine.

**A locked dependency graph.** `flake.lock` pins nixpkgs to a single commit, so the Rust
toolchain, the C runtime, the CA certificates, and every system library come from a fixed
set of store paths. nix2container is pinned in the same lock file and builds against that
same nixpkgs. Any
toolchain upgrade requires an explicit `flake.lock` update that changes the commit and with
it the image digest.

**An explicit source set.** The flake uses `lib.fileset.toSource` to include exactly
`Cargo.toml`, `Cargo.lock`, and the `.rs` source files:

```nix
src = lib.fileset.toSource {
  root = ./src;
  fileset = lib.fileset.unions [
    ./src/Cargo.toml
    ./src/Cargo.lock
    (lib.fileset.fileFilter (file: file.hasExt "rs") ./src/src)
  ];
};
```

A plain `./src` would include every file in the folder. A `.DS_Store` or a stale `target/`
would change the source hash and therefore the image digest.

**A fixed build directory in the binary.** Rust embeds source paths in the binary for panic
messages. Nix builds in a path whose name contains a process ID, so without correction that
path would vary between runs and machines. The flake removes it:

```nix
preBuild = ''
  export RUSTFLAGS="--remap-path-prefix=$NIX_BUILD_TOP=/build"
'';
```

This maps the random path to `/build` before compilation. The resulting binary is the same
regardless of which directory the build ran in. The vendored crate sources also sit under
`NIX_BUILD_TOP`, so their paths in the binary are remapped too.

**A fixed builder container.** `scripts/build.sh` runs the Nix build inside a pinned
`nixos/nix` container, always with `--platform linux/amd64`:

```bash
NIX_IMAGE="nixos/nix@sha256:9b6a776642088021e9251e7cdb47988747008178ca2f7398cb3e1b365bde3372"
```

An Apple Silicon machine runs the same `linux/amd64` image under QEMU emulation as an
x86_64 machine runs natively. Each build starts with an empty `/nix` store, so the sample's
derivations are built from source every time. The nixpkgs toolchain comes from
`cache.nixos.org`.

On non-x86_64 hosts the script adds `filter-syscalls = false` to the Nix configuration.
QEMU cannot load the seccomp BPF filter that Nix installs, and without that setting every
derivation fails to start. Turning it off does not affect content addressing.

**No timestamp in the image.** nix2container writes epoch 1 for all layer timestamps when
no creation time is supplied. The image has no random or time-based metadata.

**A minimal, fully specified image.** `copyToRoot` holds only `pkgs.cacert`, and an `assert`
in the flake fails the evaluation if the production image gets anything else. The image
config sets `PATH` itself: without it containerd adds its default `PATH`, which the policy
generator does not predict, and the Cedar policy then refuses to create the container.

The result: two operators who run `./scripts/build.sh` on the same commit, one on Apple
Silicon and one on x86_64 Linux, get the same `sha256:...` digest.

## Step 3: The key policy and the Pod Identity role.

**The KMS key policy** has five statements. Its template is in
`examples/confidential/_shared/kms-key-policy.json`.

| Statement | Effect | Principal | Actions |
|-----------|--------|-----------|---------|
| `KeyAdministration` | Allow | Account root | Key management actions. `kms:Decrypt` and `kms:ReEncryptFrom` are intentionally absent: a key administrator who could use `ReEncryptFrom` could re-encrypt the ciphertext under a second, ungated key and decrypt it there. |
| `BuildTimeEncrypt` | Allow | Account root | `kms:Encrypt` only. The root principal delegates to IAM: any principal in the account whose IAM policy allows `kms:Encrypt` on this key can encrypt a value; the ciphertext cannot be decrypted outside an approved sandbox. |
| `AttestedDecryptOnly` | Allow | Pod Identity role | `kms:Decrypt`, conditional on `kms:RecipientAttestation:PCR17` equalling the predicted measurement, and `kms:RecipientAttestation:PCR8:ServiceName` equalling `eks.amazonaws.com`. Both conditions must hold. |
| `DenyUnlessThePolicyMeasurementMatches` | Deny | `*` | `kms:Decrypt` and `kms:ReEncryptFrom` when `PCR17` does not match. A negated condition operator is also true when the key is absent, so a request with no attestation document is caught here too. |
| `DenyUnlessTheAttestationComesFromAnEKSSandbox` | Deny | `*` | `kms:Decrypt` and `kms:ReEncryptFrom` when `PCR8:ServiceName` is not `eks.amazonaws.com`. |

Sources: AWS KMS Developer Guide,
[*AWS KMS condition keys for AWS Nitro Enclaves*](https://docs.aws.amazon.com/kms/latest/developerguide/conditions-nitro-enclaves.html);
Amazon EKS User Guide,
[*Run a pod in confidential mode*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-confidential-setup.html);
AWS Nitro Enclaves User Guide,
[*Cryptographic attestation support in AWS KMS*](https://docs.aws.amazon.com/enclaves/latest/user/kms.html).

The `Decrypt` call in this blueprint uses the `Recipient` and `CiphertextForRecipient`
parameters, which return the plaintext encrypted to an ephemeral RSA public key the guest
generated and placed inside its attestation document. Only the guest that holds the matching
private key can recover the value. See the AWS KMS API Reference,
[*Decrypt*](https://docs.aws.amazon.com/kms/latest/APIReference/API_Decrypt.html).

**Key policy timing.** The KMS alias ARN is predictable from account ID, Region, and alias
name before the key exists: `arn:aws:kms:<REGION>:<ACCOUNT_ID>:alias/reproducible-build-sample`.
`setup.sh` runs the Cedar policy generator in step 4 and creates the key with the full
attestation gate already written in step 6. The key never lives without the gate.

**The IAM role trust policy** trusts `pods.eks.amazonaws.com` and requires three
`aws:RequestTag` conditions that tie the credential to this cluster, namespace, and service
account. The role carries no identity policies: all the pod's permissions on the KMS key are
in the key policy. `setup.sh` reads `iam:ListRolePolicies` and
`iam:ListAttachedRolePolicies` and refuses to continue if the role carries any identity
policy, because an identity policy could allow `kms:Decrypt` without an attestation
condition.

## Step 4: Prove the pod ran in a confidential sandbox.

`setup.sh` starts two pods on the same node: the confidential-sandbox pod
(`reproducible-build-demo`) with `runtimeClassName: confidential-sandbox`, and a plain pod
(`reproducible-build-plain`) with no runtime class. Both run the same image. The plain pod
is pinned to the same node as the sandbox pod so both readings come from one machine, and
the comparison is about where the container ran, not what it ran.

`setup.sh` reads the sandbox pod's readings from `GET /readings` over HTTP, because the
production Cedar policy refuses `kubectl logs`. The plain pod's readings come from
`kubectl logs` as usual. The last part of `setup.sh`'s output shows them alongside each
other, the sandbox pod on the left and the plain pod on the right:

```text
reading kernel=6.18.62	reading kernel=6.18.62
reading uptime_s=29.26	reading uptime_s=25.18
reading disks=dm-0,dm-1,dm-2,loop0,loop1,loop2,loop3,loop4,loop5,loop6,loop7,vda,vdb,vdc	reading disks=dm-0,loop0,loop1,loop2,loop3,loop4,loop5,loop6,loop7,nvme0n1,nvme1n1,zram0
reading dmi_product=c8a.enclave	reading dmi_product=c8a.large
```

A confidential-sandbox pod runs inside a lightweight VM with its own Linux kernel, booted
when the pod starts. The guest boots when the pod does, on its own virtual devices:

- `reading kernel=` shows the kernel release the pod sees. In this run the guest and the
  node report the same release, `6.18.62`, so this reading alone does not tell them apart;
  the disks and the product name do.
- `reading uptime_s=` is the uptime of the kernel each pod runs on, read when the reading
  was requested. In this run the two values are close, so uptime does not separate the
  pods either.
- `reading disks=` shows `vda,vdb,...` in the sandbox (virtio block devices in the guest
  VM) and `nvme0n1,...` in the plain pod (the EC2 instance's NVMe devices).
- `reading dmi_product=` shows an `.enclave` product name in the sandbox (`c8a.enclave` in
  this run) and the EC2 instance type in the plain pod (`c8a.large`).

## Step 5: Verify independently.

`verify.sh` checks the full chain without any shared state from `setup.sh`. It finds the
ECR repository by `REPO_NAME` and the KMS key by `KMS_ALIAS`, the same names as setup,
and refuses a key that is not enabled. To verify a different image or key, set
`IMAGE_REPO` or `KEY_ARN` in `.env`. It makes only read-only AWS calls:

```bash
./scripts/verify.sh
```

Abridged where marked `[...]`, with the same placeholders as in Step 1.

```text
== step 1/4 rebuild the image ==
[... Nix build output omitted ...]
  rebuilt: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
== step 2/4 compare with ECR ==
  ECR tag v1-0120ed8e17c1 digest matches rebuilt: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
== step 3/4 predict PCR17 ==
[... generated Cedar policy omitted ...]
  predicted PCR17: b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
== step 4/4 compare PCR17 with the live KMS key policy ==

rebuilt digest:    sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
found in ECR:      sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
predicted PCR17:   b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
key-policy PCR17:  b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
verified
```

The four steps the script runs:

1. **Rebuild the image.** Same flake, same pinned builder container, fresh empty `/nix`
   store. The rebuilt digest must equal the pushed digest.
2. **Compare with ECR.** The script confirms the rebuilt digest is present in ECR and that
   the `v1-<digest12>` tag resolves to the same digest. If the digests differ, it fetches
   both image manifests and prints the first layer that differs.
3. **Predict PCR17.** The Cedar policy generator reads the pod manifest with the rebuilt
   image URI and prints the predicted PCR17.
4. **Compare with the live key policy.** `kms:GetKeyPolicy` reads the
   `AttestedDecryptOnly` statement. The predicted PCR17 must match the value in the policy.

The script exits 0 when all four checks pass, 1 when a comparison fails, and 2 when a
lookup fails and nothing was determined.

## Step 6: Decrypt.

`decrypt.sh` exercises the full decrypt path:

```bash
./scripts/decrypt.sh
```

Abridged where marked `[...]`, with the same placeholders as in Step 1.

```text
ciphertext: <REPO>/tmp/reproducible-build/run/ciphertext.bin
{"ok":true,"sha256":"1180fb3e34bf18364900a0bce24a3e205a2eb6a539ac7a05d876c9a17696fe5d"}
sha256 check passed: 1180fb3e34bf18364900a0bce24a3e205a2eb6a539ac7a05d876c9a17696fe5d
  kubectl logs refused: Container logs are disabled by policy.
  kubectl exec refused: error: Internal error occurred: Internal error occurred: error executing command in container: failed to exec in container: failed to create exec "3038fb8fb1d5af15084112a5794ddc7d8cdbfb32568ccd9df9da4950f0e20da1": policy denied Agent::Action::"Exec" on container "main" reasons=[] errors=[]
decrypt verified
```

The script generates a random demo string (`demo-<hex>`), encrypts it with the KMS key
under the `BuildTimeEncrypt` statement, opens a `kubectl port-forward` to the ClusterIP
Service, and sends the ciphertext as a `PUT /decrypt` request to the sandbox pod.

**The endpoint is a decryption oracle.** Any caller with network access to the endpoint can
ask the service to decrypt any ciphertext encrypted under this KMS key. Three
bounds define the scope in this blueprint:

1. The sample puts no public endpoint on it: the Service is ClusterIP, with no Ingress,
   LoadBalancer or NodePort, and this walkthrough reaches it with `kubectl port-forward`.
   The pod also answers on its pod IP, so other pods in the cluster, and hosts in the VPC
   that the security groups allow, can call it directly; the sample ships no network policy.
2. The HTTP response carries `{"ok":true,"sha256":"..."}` and never carries the plaintext.
   The service logs only `decrypted sha256=…` on success; the plaintext is not retained.
3. KMS decrypts only for this exact measurement. A pod running any other build,
   or one with no Cedar policy at all, is refused before it can reach the endpoint.

The decrypt service runs until the pod is deleted. It does not restart.

### The operator cannot log in or read logs

The production Cedar profile (`deploy/production-profile.yaml`) changes three settings of
the shared confidential profile to `deny`: `logs`, `termination_logs` and `imds`
([Network](#network)). `exec`, `stdin`, and `stream_agent_logs` are already denied in the
shared profile. Because the profile is measured into PCR17, these denials are part of
what KMS checks, not rules an operator could remove. The production image has no shell
either (Step 2, *A minimal, fully specified image*).

`setup.sh` and `decrypt.sh` both end by trying `kubectl logs` and `kubectl exec` on the
sandbox pod; the two `refused` lines in the output above are the policy's answers.

Here the operator is anyone with administrative access to the cluster or its worker nodes.
Confidential mode limits what they can do to the pod. It "doesn't change the AWS operator
access properties of the Nitro System, which apply to all Amazon EKS worker nodes" (Amazon
EKS User Guide,
[*Sandboxing on Amazon EKS with isolated and confidential pods*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)).

## Step 7: Show the gate refuses a changed build.

`changed-source.sh` makes a one-line change, rebuilds and pushes the changed image,
generates the Cedar policy for it, confirms PCR17 differs, and runs the changed pod to show
KMS refuses it:

```bash
./scripts/changed-source.sh
```

Abridged where marked `[...]`, with the same placeholders as in Step 1.

```text
== 1/5 copy the source and change BANNER v1 to v2 ==
  changed BANNER v1 -> v2 in <REPO>/tmp/reproducible-build/changed/src/src/main.rs (diff lines: 2)
== 2/5 build and push the changed image ==
[... Nix build and image copy output omitted ...]
digest=sha256:a7cdc41608cbc9df20ffaf9b0c7b0d2b014c4a661157b9eea06301b8ad8e9bb7
pushed <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build:v2-a7cdc41608cb
  approved digest: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
  changed  digest: sha256:a7cdc41608cbc9df20ffaf9b0c7b0d2b014c4a661157b9eea06301b8ad8e9bb7
== 3/5 generate policy for the changed image and confirm PCR17 differs ==
[... generated Cedar policy omitted ...]
  approved PCR17:                         b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
  changed image, approved pod name PCR17: 1e2642b7f6016902d9e02de57d36c4b8fece5857d0bbb83c32940430699b9bc756d74c1c1f07d4ede30cf277f24d3990
  changed pod (reproducible-build-changed) PCR17: e18335cad15fc91b92a761c11b5b815c407110e082457c31eff421ce91da68ff714c0d2b5b168f22d38e2980eccaca6f
== 3b verify the gate still expects the approved measurement ==
  the gate is bound to the approved measurement, unchanged
== 4/5 run the changed pod and wait for the kms:Decrypt denial ==
pod/reproducible-build-changed created
  waiting for reproducible-build-changed to become Ready...
pod/reproducible-build-changed condition met
  reproducible-build-changed is Ready
  ciphertext: <REPO>/tmp/reproducible-build/changed/ciphertext.bin
  the changed pod was refused by KMS (kms:Decrypt denied)

== 5/5 summary ==
  approved digest: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
  changed  digest: sha256:a7cdc41608cbc9df20ffaf9b0c7b0d2b014c4a661157b9eea06301b8ad8e9bb7
  approved PCR17:  b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
  changed  PCR17:  e18335cad15fc91b92a761c11b5b815c407110e082457c31eff421ce91da68ff714c0d2b5b168f22d38e2980eccaca6f

The changed pod was refused the key by KMS: its measurement differs from the gate.
Delete it before you finish:  ./scripts/changed-source.sh --delete
```

The script changes `const BANNER: &str = "reproducible-build decrypt v1"` to `v2` in a
copy of the source under `tmp/reproducible-build/changed/`. It verifies that exactly two
diff lines result from the change.

The changed image has a different OCI digest. The Cedar policy the generator produces for it
has a different PCR17. The pod name is measured too (`pin_hostname`), so the script also
generates a policy for the changed image under the approved pod's name: that PCR17 differs
as well, so the source change alone moves the measurement. The KMS key policy expects the original PCR17 and refuses a pod whose
attestation document carries the changed measurement.

If the response from the changed pod is 403, the script confirms the response body carries
`kms-denied` with `code=AccessDeniedException`.

If the response is 200, the script exits with an error: `KMS released the key to the
changed measurement <PCR17>: the gate is not enforcing the expected measurement`.

Delete the changed pod when you are done:

```bash
./scripts/changed-source.sh --delete
```

## Step 8: Debug mode.

The production pod has no shell and its logs and exec are denied. The debug mode adds one
busybox layer to the image and allows exec, logs and termination logs in the Cedar policy so an operator
can read the pod's logs and run commands in it.

**What debug adds to the image.** `flake.nix` builds both images from a single `mkImage`
function. The difference is `pkgs.busybox` in `copyToRoot` and `:/bin` appended to `PATH`:

```nix
roots = [ pkgs.cacert ] ++ pkgs.lib.optional debug pkgs.busybox;
"PATH=${server}/bin${pkgs.lib.optionalString debug ":/bin"}"
```

**What debug adds to the Cedar policy.** `deploy/debug-profile.yaml` differs from
`deploy/production-profile.yaml` in three fields:

```diff
--- deploy/production-profile.yaml
+++ deploy/debug-profile.yaml
@@ -46,11 +45,11 @@
   pin_sysctls: true
   pin_oci_hardening: false
 runtime:
-  exec: deny
-  logs: deny
+  exec: allow
+  logs: allow
   stdin: deny
   stats: allow
-  termination_logs: deny
+  termination_logs: allow
   imds: deny
   oom: allow
   sa_token: infer
```

**Why the production key stays out of reach.** The debug image and debug policy together
measure to a different PCR17 than the production build. The production KMS key's policy
names only the production PCR17. The decrypt service passes no `KeyId` parameter: KMS reads
the key from the ciphertext header, evaluates the production key's attestation condition
against the debug pod's PCR17, and refuses. The debug pod can decrypt only a ciphertext
encrypted with its own debug key.

```bash
./scripts/debug.sh
```

Abridged where marked `[...]`, with the same placeholders as in Step 1. One line is also
left out: a `kubectl logs` attempt made before the kubelet could serve the new pod's logs
failed with `remote error: tls: internal error`, and the script's retry produced the `log:`
lines shown.

```text
== 1/6 build and push the debug image (the production image plus busybox) ==
[... Nix build and image copy output omitted ...]
digest=sha256:253f550cc25d83c92b7cf554669484b0e24bfc58ecdcedec1970ffb0a8fbb4ef
pushed <ACCOUNT_ID>.dkr.ecr.us-west-2.amazonaws.com/reproducible-build:v1-debug-253f550cc25d
  production digest: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0
  debug      digest: sha256:253f550cc25d83c92b7cf554669484b0e24bfc58ecdcedec1970ffb0a8fbb4ef
== 2/6 generate the debug policy and confirm its PCR17 differs ==
[... generated Cedar policy omitted ...]
  production PCR17: b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
  debug      PCR17: 036e33c35218cb439ea6ad2049e959547edaa31d1099322264df4720779bae0976346dc5c432d01ced3790cc20b811ea
== 3/6 gate a separate debug key on the debug PCR17 ==
  created KMS key arn:aws:kms:us-west-2:<ACCOUNT_ID>:key/<DEBUG_KEY_ID>
  the production key is still gated on the production PCR17:
  ok: alias/reproducible-build-sample still gated on b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f
== 4/6 run the debug pod ==
pod/reproducible-build-debug created
pod/reproducible-build-debug condition met
== 5/6 debug works: logs, a shell, and a decrypt with the debug key ==
  log: reading kernel=6.18.62
  log: reading uptime_s=3.17
  log: reading disks=dm-0,dm-1,dm-2,loop0,loop1,loop2,loop3,loop4,loop5,loop6,loop7,vda,vdb,vdc
  log: reading dmi_product=c8a.enclave
  sh: uid=65534 gid=65534 groups=65534
  sh: bin
  sh: default.script
  sh: dev
  sh: etc
  sh: linuxrc
  sh: nix
  sh: nix-support
  sh: proc
  sh: sbin
  sh: sys
  sh: var
  169.254.169.254/latest/meta-data/ -> wget: download timed out
  169.254.170.23/ -> HTTP/1.1 404 Not Found
  debug ciphertext -> HTTP 200, sha256=58efbacd4f213d2fb5a891b9a89a25eb6d99a705a9641df57389632d1e7578d2
== 6/6 the production ciphertext is refused to the debug pod ==
  production ciphertext -> HTTP 403, kms-denied

== summary ==
  production: sha256:0120ed8e17c119d27f29a52622ebc7442310151fb944fdcc00b92f3d9987f5a0  PCR17 b7511b891876092d98243a478448d7b3cf6adc465b8dc8d40e4f16455b75aefa97fe49022dd4cb77a127ead01c32a85f  key alias/reproducible-build-sample
  debug:      sha256:253f550cc25d83c92b7cf554669484b0e24bfc58ecdcedec1970ffb0a8fbb4ef  PCR17 036e33c35218cb439ea6ad2049e959547edaa31d1099322264df4720779bae0976346dc5c432d01ced3790cc20b811ea  key alias/reproducible-build-debug
Delete the debug pod before you finish:  ./scripts/debug.sh --delete
```

`debug.sh` runs six steps:

1. Builds the debug image (`image-debug` output from `flake.nix`, the production image plus
   busybox) and pushes it to ECR with a `v1-debug-<digest12>` tag.
2. Generates the Cedar policy using `deploy/debug-profile.yaml`, reads the debug PCR17, and
   stops if it equals the production PCR17 or is all zeros.
3. Creates a separate KMS key behind `alias/reproducible-build-debug` (or `DEBUG_KMS_ALIAS`
   in `.env`) and gates it on the debug PCR17.
4. Runs the debug pod (`reproducible-build-debug`) and waits for it to be Ready.
5. Confirms debug works: `kubectl logs` shows the readings and startup; `kubectl exec` opens
   a shell; from that shell the instance metadata service does not answer while the Pod
   Identity endpoint does ([Network](#network)); a throwaway demo secret encrypted with the debug key decrypts to the expected
   sha256.
6. Confirms the production secret is out of reach: sends the production ciphertext to the
   debug pod. KMS evaluates the production key's policy against the debug PCR17 and refuses
   with `AccessDeniedException`; the service returns HTTP 403 with `kms-denied`.

The script ends with a summary showing both digests, both PCR17s, and which key each is
gated to.

Delete the debug pod when you are done with this step:

```bash
./scripts/debug.sh --delete
```

The debug key is left for `clean.sh` to remove.

## Good to know

- **`verify.sh` is read-only.** It calls `ecr:GetAuthorizationToken`, `ecr:DescribeImages`,
  `ecr:BatchGetImage`, `kms:ListAliases`, and `kms:GetKeyPolicy`. It does not write to any
  AWS resource. An outside auditor needs only ECR and KMS read access.

- **The build takes 15 to 30 minutes** on the first run, depending on download speed. On
  x86_64 the nixpkgs toolchain comes from `cache.nixos.org`; on Apple Silicon it loads
  through QEMU emulation and takes longer. Subsequent builds reuse the container image layer
  cache for the nixos/nix base image.

- **`restartPolicy: Never`.** A pod that reaches KMS and is refused does not restart
  automatically. The refused pod stays in place until it is deleted.

### Why the key checks PCR17, not PCR0

A Nitro sandbox on Amazon EC2 and a confidential pod on Amazon EKS share one attestation
mechanism: the Nitro Secure Module signs a document with the sandbox's platform
configuration registers (PCRs), and a KMS key policy checks them with
`kms:RecipientAttestation:PCR<N>` conditions. What differs is *whose* code each register
measures. On EC2 you build the boot image, so the image registers measure your code, and the
Amazon EC2 User Guide says to "always include PCR0, PCR1, or
`kms:RecipientAttestation:ImageSha384`"
([*Attest a Nitro Sandbox*](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/nitro-sandboxes-attestation.html)).
On EKS, AWS provides the guest system image, and your code is the container inside it, which
the pod's Cedar policy pins by digest
([*Sandboxing on Amazon EKS with isolated and confidential pods*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html),
*Shared responsibility* and *Attestation*). So the registers that identify your workload are
different:

| PCR | On an EC2 Nitro sandbox | On an EKS confidential pod | Use it in this key policy? |
|---|---|---|---|
| PCR0, PCR1, PCR2 | Your kernel, command line and initial RAM disks | The AWS guest system image. The same for every confidential pod on that image, and changed when AWS updates it | No. It says nothing about which container runs |
| PCR3 | IAM role of the parent instance | The node's instance role | No. It names the node, which confidential mode treats as untrusted, and keeps its value in debug mode |
| PCR4 | Instance ID of the parent instance | The node's instance ID | No. It changes whenever a node is replaced |
| PCR5 | PCI functions at boot | Devices of the node's sandbox launch | No. It describes the launch configuration, not the workload |
| PCR6 | The whole boot image file, including its build time | The AWS guest image file | No. The EC2 guide itself says to use PCR0 instead |
| PCR8 | Not listed for EC2 | The certificate that signed the guest system image | Yes, as `PCR8:ServiceName` = `eks.amazonaws.com`: the pod booted the EKS-signed image. This is the EKS counterpart of pinning PCR0 |
| PCR17 | Free for your workload (PCRs 16 to 31) | The pod's Cedar policy, which pins the image digest, environment, mounts and the profile's settings | Yes. It is the only register that changes with your build, and the policy generator predicts it before any pod runs |

The EKS User Guide gives the same pair: "Always configure
`kms:RecipientAttestation:PCR17` (policy hash) and
`kms:RecipientAttestation:PCR8:ServiceName` (system image signer) conditions on any KMS key
that protects confidential data"
([*Sandboxing on Amazon EKS with isolated and confidential pods*](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html),
*Attestation*). That is why a reproducible build matters here: anyone who rebuilds the image
from this source gets the same digest, so the generator gives the same PCR17 that the key
expects.

The debug pod in [Step 8](#step-8-debug-mode) is not the EC2 *debug mode* that reads PCR0 to
PCR2 as zero. It uses a different Cedar profile, so it gets a different PCR17 and is refused
the production key.

## Network

This blueprint applies no network policy. The sandbox pod can reach the cluster network
and the internet. Both Cedar profiles set `imds: deny`, so the guest blocks the instance
metadata service: the service takes its credentials from EKS Pod Identity and its Region
from `AWS_REGION`, so it has no use for it. The setting is measured into PCR17 with the rest of the profile, so a pod
without it does not get the production key. The debug run shows the metadata service timing
out while the Pod Identity endpoint, which the service takes its credentials from, still
answers. The KMS attestation gate is the boundary this blueprint creates.

To restrict where the pod can connect, see the
[network policy](../../isolation/network-policy/README.md) blueprint.

## Clean up

Set the values again if you are in a new shell, and use the same AWS credentials as for
`setup.sh`: `clean.sh` reads the account setup ran in from its state file and stops,
changing nothing, if your credentials are for another account, or if it finds no account
(set `AWS_ACCOUNT_ID` in `.env` when the state file is gone). Then run:

```bash
./scripts/clean.sh
```

```text
Cleaning up in context <KUBE_CONTEXT>, Region us-west-2, namespace reproducible-build.
Deleting pod reproducible-build/reproducible-build-debug...
pod "reproducible-build-debug" deleted from reproducible-build namespace
Deleting pod reproducible-build/reproducible-build-changed...
pod "reproducible-build-changed" deleted from reproducible-build namespace
Deleting pod reproducible-build/reproducible-build-plain...
pod "reproducible-build-plain" deleted from reproducible-build namespace
Deleting pod reproducible-build/reproducible-build-demo...
pod "reproducible-build-demo" deleted from reproducible-build namespace
Deleting service reproducible-build/reproducible-build...
service "reproducible-build" deleted from reproducible-build namespace
Deleting Pod Identity association <ASSOCIATION_ID>...
Deleting namespace reproducible-build (carries app.kubernetes.io/managed-by=reproducible-build)...
namespace "reproducible-build" deleted
Deleting IAM role reproducible-build-pod...
Scheduling the KMS key <DEBUG_KEY_ID> for deletion in 7 days (the shortest AWS allows)...
arn:aws:kms:us-west-2:<ACCOUNT_ID>:key/<DEBUG_KEY_ID>	<DELETION_DATE>
Deleting the alias alias/reproducible-build-debug...
Scheduling the KMS key <KEY_ID> for deletion in 7 days (the shortest AWS allows)...
arn:aws:kms:us-west-2:<ACCOUNT_ID>:key/<KEY_ID>	<DELETION_DATE>
Deleting the alias alias/reproducible-build-sample...
Deleting ECR repository reproducible-build and the application image in it...
Deleting the run files under <REPO>/tmp/reproducible-build/run...

Clean up complete. The KMS key is scheduled, not yet destroyed; AWS removes it after its waiting period.
```

Pass `--keep-aws-resources` to delete only the cluster objects and leave the KMS key, ECR
repository, IAM role, and Pod Identity association in place:

```bash
./scripts/clean.sh --keep-aws-resources
```

**What stays after a full clean up:**

- **The KMS keys.** `clean.sh` removes both the production key (`alias/reproducible-build-sample`)
  and the debug key (`alias/reproducible-build-debug`), if the debug stage was run. Each alias
  is deleted immediately so the name is reusable on the next run. The keys themselves are
  scheduled for deletion with a 7-day waiting period, the minimum AWS allows.
- **The IAM role.** The script deletes the role only when it carries no identity policies.
  It refuses and prints the reason when any policy is attached. Detach them first, or set a
  new `ROLE_NAME` in `.env`.

See the [Getting started clean up](../../getting-started/hello-sandbox/README.md#clean-up)
for removing the namespace, the node group, and the cluster.

## Cost and time

The production KMS key costs $1.00 per month while it exists (the 7-day deletion period
counts). The debug key, when it exists, costs the same. Each `kms:Decrypt` request costs
$0.03 per 10,000. The ECR repository costs $0.10 per GB per month. Each sandbox pod holds
one vCPU and 1 GiB of memory on the cluster until it is deleted.
