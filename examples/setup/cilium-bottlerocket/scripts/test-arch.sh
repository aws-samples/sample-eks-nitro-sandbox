#!/usr/bin/env bash
# test-arch.sh: proves the NODE_ARCH guards (#310) both ways, in the REAL files:
#   scripts/common.sh        NODE_ARCH is validated once; the instance type defaults follow it; a
#                            type of the other architecture is refused (E_NODE_ARCH, E_ARCH_TYPE)
#   packages/lib/runtime_verify.py   the lock's arch= blocks (E_LOCK_FORMAT, E_LOCK_ARCH,
#                            E_LOCK_DUPLICATE_ID, E_NODE_ARCH), on the real packages/sources.lock
#   scripts/lib/cb_checks.py the node and the guest report the architecture of the run
#   scripts/builder/lib.sh   the builder's own architecture must be NODE_ARCH
# No AWS account, no cluster and no network.
#
#   examples/setup/cilium-bottlerocket/scripts/test-arch.sh
source "$(dirname "$0")/testlib/harness.sh"
COMMON="$SAMPLE_DIR_REAL/scripts/common.sh"
RV="$SAMPLE_DIR_REAL/packages/lib/runtime_verify.py"
LOCK="$SAMPLE_DIR_REAL/packages/sources.lock"
need_file "$COMMON" "every NODE_ARCH case" || finish
world_reset

# t2 <log> <bash code> [VAR=value ...]: source the REAL common.sh with the variables in its local config file, then run the code.
t2() {
  local log="$1" code="$2" cfg="$WORK/t2.config.env" kv; shift 2
  : > "$cfg"; for kv in "$@"; do printf '%s="%s"\n' "${kv%%=*}" "${kv#*=}" >> "$cfg"; done
  run_real "$log" env "CB_LOCAL_CONFIG=$cfg" bash -c 'SAMPLE_DIR="$1"; source "$SAMPLE_DIR/scripts/common.sh" || exit 1; eval "$2"' t2 "$SAMPLE_DIR_REAL" "$code"
}

echo "== 1/4 scripts/common.sh: NODE_ARCH and the instance types ===================================="
entry scripts/common.sh
t2 "$WORK/amd64.log" 'echo "arch=$NODE_ARCH types=$SYSTEM_INSTANCE_TYPE,$SANDBOX_INSTANCE_TYPE,$BUILD_INSTANCE_TYPE ami=$SYSTEM_AMI_NAME ssm=$SYSTEM_AMI_SSM_PARAMETER ec2=$EC2_ARCH"'
check "ACCEPT the default: amd64, m8i types, the x86_64 Bottlerocket AMI and SSM parameter" 0 "$RC" "$WORK/amd64.log" \
  '^arch=amd64 types=m8i.xlarge,m8i.xlarge,m8i.4xlarge ami=bottlerocket-aws-k8s-1.36-x86_64-v1.70.0-59b0684a ssm=/aws/service/bottlerocket/aws-k8s-1.36/x86_64/1.70.0/image_id ec2=x86_64$'
t2 "$WORK/arm64.log" 'echo "arch=$NODE_ARCH types=$SYSTEM_INSTANCE_TYPE,$SANDBOX_INSTANCE_TYPE,$BUILD_INSTANCE_TYPE ami=$SYSTEM_AMI_NAME ssm=$SYSTEM_AMI_SSM_PARAMETER ec2=$EC2_ARCH al2023=$AL2023_SSM_ARCH"' NODE_ARCH=arm64
check "ACCEPT NODE_ARCH=arm64: m8g types, the aarch64 Bottlerocket AMI name, the arm64 SSM parameters" 0 "$RC" "$WORK/arm64.log" \
  '^arch=arm64 types=m8g.xlarge,m8g.xlarge,m8g.4xlarge ami=bottlerocket-aws-k8s-1.36-aarch64-v1.70.0-59b0684a ssm=/aws/service/bottlerocket/aws-k8s-1.36/arm64/1.70.0/image_id ec2=arm64 al2023=arm64$'
t2 "$WORK/arm64-typed.log" 'echo ok' NODE_ARCH=arm64 SANDBOX_INSTANCE_TYPE=c7gn.xlarge
check "ACCEPT NODE_ARCH=arm64 with a Graviton type of another family (c7gn.xlarge)" 0 "$RC" "$WORK/arm64-typed.log" '^ok$'
cover accept E_NODE_ARCH E_ARCH_TYPE
t2 "$WORK/badarch.log" 'echo unreachable' NODE_ARCH=x86_64
check "REJECT NODE_ARCH=x86_64 (the values are amd64 and arm64), before anything is created" 1 "$RC" "$WORK/badarch.log" "^ERROR: E_NODE_ARCH: NODE_ARCH must be amd64 or arm64, got 'x86_64'"
t2 "$WORK/emptyarch.log" 'echo "arch=$NODE_ARCH"' NODE_ARCH=
check "REJECT an empty NODE_ARCH (only an unset one is the default amd64)" 1 "$RC" "$WORK/emptyarch.log" "^ERROR: E_NODE_ARCH: NODE_ARCH must be amd64 or arm64, got ''"
t2 "$WORK/arm-on-x86.log" 'echo unreachable' NODE_ARCH=arm64 SANDBOX_INSTANCE_TYPE=m8i.xlarge
check "REJECT a x86_64 sandbox type with NODE_ARCH=arm64" 1 "$RC" "$WORK/arm-on-x86.log" '^ERROR: E_ARCH_TYPE: SANDBOX_INSTANCE_TYPE=m8i.xlarge is a amd64 instance type, but NODE_ARCH=arm64'
t2 "$WORK/x86-on-arm.log" 'echo unreachable' SYSTEM_INSTANCE_TYPE=m8g.xlarge
check "REJECT a Graviton system type with the default NODE_ARCH=amd64" 1 "$RC" "$WORK/x86-on-arm.log" '^ERROR: E_ARCH_TYPE: SYSTEM_INSTANCE_TYPE=m8g.xlarge is a arm64 instance type, but NODE_ARCH=amd64'
t2 "$WORK/build-on-x86.log" 'echo unreachable' NODE_ARCH=arm64 BUILD_INSTANCE_TYPE=m8i.4xlarge
check "REJECT a x86_64 builder type with NODE_ARCH=arm64" 1 "$RC" "$WORK/build-on-x86.log" '^ERROR: E_ARCH_TYPE: BUILD_INSTANCE_TYPE=m8i.4xlarge '
: > "$WORK/empty.config.env"
run_real "$WORK/env-arm.log" env NODE_ARCH=arm64 "CB_LOCAL_CONFIG=$WORK/empty.config.env" bash -c 'SAMPLE_DIR="$1"; source "$SAMPLE_DIR/scripts/common.sh" || exit 1; echo "arch=$NODE_ARCH sandbox=$SANDBOX_INSTANCE_TYPE"' t2 "$SAMPLE_DIR_REAL"
check "ACCEPT NODE_ARCH=arm64 set in the environment (the example config keeps an exported value)" 0 "$RC" "$WORK/env-arm.log" '^arch=arm64 sandbox=m8g.xlarge$'
run_real "$WORK/env-bad.log" env NODE_ARCH=riscv64 "CB_LOCAL_CONFIG=$WORK/empty.config.env" bash -c 'SAMPLE_DIR="$1"; source "$SAMPLE_DIR/scripts/common.sh" || exit 1; echo unreachable' t2 "$SAMPLE_DIR_REAL"
check "REJECT NODE_ARCH=riscv64 set in the environment, not read as amd64" 1 "$RC" "$WORK/env-bad.log" "^ERROR: E_NODE_ARCH: NODE_ARCH must be amd64 or arm64, got 'riscv64'"

echo "== 2/4 packages/lib/runtime_verify.py: the arch= blocks of the real sources.lock ==========="
entry packages/lib/runtime_verify.py:field
rvf() { local log="$1" arch="$2" lock="$3"; shift 3; run_real "$log" env NODE_ARCH="$arch" python3 "$RV" field "$lock" "$@"; }
rvf "$WORK/f-amd64.log" amd64 "$LOCK" runtime-release source
check "ACCEPT amd64 reads the x86_64 runtime archive" 0 "$RC" "$WORK/f-amd64.log" '/0\.1\.4274\.0/x86_64/nitro-sandboxes-runtime\.tar\.gz$'
rvf "$WORK/f-arm64.log" arm64 "$LOCK" runtime-release source
check "ACCEPT arm64 reads the aarch64 runtime archive of the same id" 0 "$RC" "$WORK/f-arm64.log" '/0\.1\.4274\.0/aarch64/nitro-sandboxes-runtime\.tar\.gz$'
rvf "$WORK/f-arm64-eif.log" arm64 "$LOCK" guest-image-eif source
check "ACCEPT arm64 reads the linux/arm64 guest image" 0 "$RC" "$WORK/f-arm64-eif.log" '/nitro-sandbox-guest/linux/arm64/nitro-sandbox-guest\.eif$'
rvf "$WORK/f-all.log" arm64 "$LOCK" bottlerocket-source ref
check "ACCEPT an arch=all block (the Bottlerocket tag) for arm64" 0 "$RC" "$WORK/f-all.log" '^v1\.70\.0$'
cover accept E_LOCK_ARCH E_NODE_ARCH
rvf "$WORK/f-badarch.log" riscv64 "$LOCK" runtime-release source
check "REJECT NODE_ARCH=riscv64 in the lock reader" 1 "$RC" "$WORK/f-badarch.log" "^ERROR: E_NODE_ARCH: NODE_ARCH must be amd64 or arm64, got 'riscv64'"
sed '0,/^arch=all$/s/^arch=all$/arch=sparc/' "$LOCK" > "$WORK/lock-sparc.lock"
rvf "$WORK/f-sparc.log" amd64 "$WORK/lock-sparc.lock" runtime-release source
check "REJECT a block with an unknown arch= (sparc)" 1 "$RC" "$WORK/f-sparc.log" '^ERROR: E_LOCK_ARCH: bottlerocket-source: arch=sparc must be amd64, arm64 or all'
python3 - "$LOCK" "$WORK/lock-noarch.lock" <<'PY'
import sys
t = open(sys.argv[1]).read().replace("arch=all\n", "", 1)
open(sys.argv[2], "w").write(t)
PY
rvf "$WORK/f-noarch.log" amd64 "$WORK/lock-noarch.lock" runtime-release source
check "REJECT a block with no arch=" 1 "$RC" "$WORK/f-noarch.log" '^ERROR: E_LOCK_FORMAT: bottlerocket-source: a block has no arch= \(amd64, arm64 or all\)'
python3 - "$LOCK" "$WORK/lock-dup.lock" <<'PY'
import sys
t = open(sys.argv[1]).read()
b = [x for x in t.split("\n\n") if x.startswith("id=firecracker\n")][0]
open(sys.argv[2], "w").write(t.rstrip("\n") + "\n\n" + b.rstrip("\n") + "\n")
PY
rvf "$WORK/f-dup.log" amd64 "$WORK/lock-dup.lock" runtime-release source
check "REJECT a repeated id for one architecture" 1 "$RC" "$WORK/f-dup.log" '^ERROR: E_LOCK_DUPLICATE_ID: firecracker twice for amd64'
rvf "$WORK/f-dup-other.log" arm64 "$WORK/lock-dup.lock" runtime-release source
check "ACCEPT the same lock for arm64: the repeated block is an amd64 one, so arm64 reads one block per id" 0 "$RC" "$WORK/f-dup-other.log" 'aarch64'
python3 - "$LOCK" "$WORK/lock-dupkey.lock" <<'PY'
import sys
t = open(sys.argv[1]).read().replace("arch=arm64\n", "arch=arm64\narch=amd64\n", 1)
open(sys.argv[2], "w").write(t)
PY
rvf "$WORK/f-dupkey.log" arm64 "$WORK/lock-dupkey.lock" runtime-release source
check "REJECT a block that names arch= twice" 1 "$RC" "$WORK/f-dupkey.log" '^ERROR: E_LOCK_DUPLICATE_KEY: '

echo "== 3/4 the node and the guest report the architecture of the run ============================"
entry scripts/cilium_bottlerocket.py:check-node-arch
python3 - "$WORK" <<'PY'
import json, sys
w = sys.argv[1]
for arch in ("amd64", "arm64"):
    json.dump({"metadata": {"labels": {"kubernetes.io/arch": arch}},
               "status": {"nodeInfo": {"architecture": arch, "kernelVersion": "6.18.62"}}}, open(f"{w}/node-{arch}.json", "w"))
json.dump({"metadata": {"labels": {"kubernetes.io/arch": "arm64"}},
           "status": {"nodeInfo": {"architecture": "amd64", "kernelVersion": "6.18.62"}}}, open(f"{w}/node-mixed.json", "w"))
PY
nc() { local log="$1" arch="$2"; shift 2; printf 'NODE_ARCH="%s"\n' "$arch" > "$WORK/nc.config.env"; run_real "$log" env "CB_LOCAL_CONFIG=$WORK/nc.config.env" bash -c 'SAMPLE_DIR="$1"; shift; source "$SAMPLE_DIR/scripts/common.sh" || exit 1; python3 "$PY" "$@"' nc "$SAMPLE_DIR_REAL" "$@"; }
nc "$WORK/na-x86.log" amd64 check-node-arch sandbox "$WORK/node-amd64.json"
check "ACCEPT an amd64 node with NODE_ARCH=amd64" 0 "$RC" "$WORK/na-x86.log" '^sandbox node: kubernetes.io/arch=amd64, kernel 6.18.62$'
nc "$WORK/na-arm.log" arm64 check-node-arch system "$WORK/node-arm64.json"
check "ACCEPT an arm64 node with NODE_ARCH=arm64" 0 "$RC" "$WORK/na-arm.log" '^system node: kubernetes.io/arch=arm64, kernel '
nc "$WORK/na-wrong.log" arm64 check-node-arch sandbox "$WORK/node-amd64.json"
check "REJECT an amd64 node with NODE_ARCH=arm64" 1 "$RC" "$WORK/na-wrong.log" '^ERROR: E_NODE_ARCH: sandbox node: label kubernetes.io/arch='
nc "$WORK/na-mixed.log" arm64 check-node-arch sandbox "$WORK/node-mixed.json"
check "REJECT a node whose label says arm64 but whose nodeInfo says amd64" 1 "$RC" "$WORK/na-mixed.log" '^ERROR: E_NODE_ARCH: sandbox node: label kubernetes.io/arch='
entry scripts/cilium_bottlerocket.py:check-machine
printf 'x86_64\n' > "$WORK/m-x86"; printf 'aarch64\n' > "$WORK/m-arm"
nc "$WORK/cm-x86.log" amd64 check-machine --guest "$WORK/m-x86" --host "$WORK/m-x86"
check "ACCEPT uname -m x86_64 in the guest and on the node with NODE_ARCH=amd64" 0 "$RC" "$WORK/cm-x86.log" '^uname -m: guest x86_64, node x86_64$'
nc "$WORK/cm-arm.log" arm64 check-machine --guest "$WORK/m-arm" --host "$WORK/m-arm"
check "ACCEPT uname -m aarch64 in the guest and on the node with NODE_ARCH=arm64" 0 "$RC" "$WORK/cm-arm.log" '^uname -m: guest aarch64, node aarch64$'
cover accept E_MACHINE
nc "$WORK/cm-bad.log" arm64 check-machine --guest "$WORK/m-x86" --host "$WORK/m-arm"
check "REJECT a x86_64 guest on an arm64 run" 1 "$RC" "$WORK/cm-bad.log" "^ERROR: E_MACHINE: uname -m: guest 'x86_64', node 'aarch64', want 'aarch64'"
nc "$WORK/cm-bad2.log" amd64 check-machine --guest "$WORK/m-x86" --host "$WORK/m-arm"
check "REJECT an aarch64 node on an amd64 run" 1 "$RC" "$WORK/cm-bad2.log" "^ERROR: E_MACHINE: uname -m: guest 'x86_64', node 'aarch64', want 'x86_64'"

nc "$WORK/na-missing.log" amd64 check-node-arch sandbox "$WORK/does-not-exist.json"
check "REJECT a node capture that is missing as could not check (exit 2), never as a pass" 2 "$RC" "$WORK/na-missing.log" '^ERROR: E_NODE_ARCH_UNKNOWN: '
nc "$WORK/cm-missing.log" amd64 check-machine --guest "$WORK/does-not-exist" --host "$WORK/m-x86"
check "REJECT a uname -m capture that is missing as could not check (exit 2)" 2 "$RC" "$WORK/cm-missing.log" '^ERROR: E_MACHINE_UNKNOWN: '

echo "== 4/4 scripts/builder/lib.sh: the builder's architecture is NODE_ARCH ========================"
entry scripts/builder/lib.sh
bl() { local log="$1" u="$2"; shift 2; mkdir -p "$WORK/ubin"; printf '#!/bin/sh\n[ "$1" = -m ] && { echo %s; exit 0; }\nexec command -p uname "$@"\n' "$u" > "$WORK/ubin/uname"; chmod 0755 "$WORK/ubin/uname"
  run_real "$log" env "PATH=$WORK/ubin:$PATH" "$@" bash -c '. "$1/scripts/builder/lib.sh"; echo "arch=$NODE_ARCH br=$BR_ARCH tl=$TWOLITER_KEY bx=$BUILDX_KEY ru=$RUSTUP_KEY"' bl "$SAMPLE_DIR_REAL"; }
bl "$WORK/bl-x86.log" x86_64
check "ACCEPT an x86_64 builder: amd64, x86_64 images, the x86_64 tool digest keys" 0 "$RC" "$WORK/bl-x86.log" '^arch=amd64 br=x86_64 tl=TWOLITER_SHA256_X86_64 bx=BUILDX_SHA256_LINUX_AMD64 ru=RUSTUP_INIT_SHA256_X86_64$'
bl "$WORK/bl-arm.log" aarch64 CB_NODE_ARCH=arm64
check "ACCEPT an aarch64 builder with NODE_ARCH=arm64: the aarch64 tool digest keys" 0 "$RC" "$WORK/bl-arm.log" '^arch=arm64 br=aarch64 tl=TWOLITER_SHA256_AARCH64 bx=BUILDX_SHA256_LINUX_ARM64 ru=RUSTUP_INIT_SHA256_AARCH64$'
bl "$WORK/bl-mismatch.log" x86_64 CB_NODE_ARCH=arm64
check "REJECT NODE_ARCH=arm64 on an x86_64 builder" 1 "$RC" "$WORK/bl-mismatch.log" '^ERROR: E_NODE_ARCH: NODE_ARCH=arm64, but the builder is amd64$'

finish
