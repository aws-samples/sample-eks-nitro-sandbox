#!/usr/bin/env bash
# test-arch.sh: NODE_ARCH=amd64|arm64, proven both ways in the real scripts, with no AWS call and no
# cluster. Run from this sample's folder:  bash scripts/test-arch.sh
#   1. instance types: the defaults follow NODE_ARCH; a type of the other architecture is refused
#      (scripts/lib/common.sh); NODE_ARCH itself must be amd64 or arm64.
#   2. packages/sources.lock: every per-architecture input has exactly one block per architecture,
#      and each architecture reads its own runtime release, shim, guest image and Firecracker pins.
#   3. packages/lib/runtime_verify.py plans the right inputs per architecture, and refuses a lock that
#      lacks the architecture's runtime release or has two blocks with one id for it.
#   4. scripts/lib/image_checks.py reads the guest kernel release out of an x86_64 bzImage and out of
#      an arm64 Image inside an EIF, and refuses a kernel section that is neither.
#   5. scripts/00-preflight.sh refuses a host whose architecture is not NODE_ARCH's.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SAMPLE="$(cd "$HERE/.." && pwd)"
REPO_ROOT_REAL="$(cd "$SAMPLE/../../.." && pwd)"
mkdir -p "$REPO_ROOT_REAL/tmp"
WORK="$(mktemp -d "$REPO_ROOT_REAL/tmp/test-arch.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export UBUNTU_AMI_TESTS_IGNORE_CONFIG_ENV=1 ISSUE10_RUN_DIR="$WORK/run"
unset NODE_ARCH BUILD_INSTANCE_TYPE VERIFY_INSTANCE_TYPE NODE_INSTANCE_TYPE
pass=0; fail=0
# t <description> <expected-rc> <regex the output must match, or ''> <command...>
t() {
  local desc="$1" want="$2" rx="$3" out rc=0; shift 3
  out="$("$@" 2>&1)" || rc=$?
  if [ "$rc" = "$want" ] && { [ -z "$rx" ] || printf '%s\n' "$out" | grep -qE -- "$rx"; }; then
    printf '  PASS  %s\n' "$desc"; pass=$((pass+1))
  else
    printf '  FAIL  %s (expected rc=%s%s, got rc=%s)\n' "$desc" "$want" "${rx:+ and /$rx/}" "$rc"
    printf '%s\n' "$out" | tail -n 8 | sed 's/^/        | /'; fail=$((fail+1))
  fi
}
common() { # common <env assignments...> -- <bash code>: the real common.sh, sourced, then the code
  local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  env "${envs[@]}" bash -c '. "$1/lib/common.sh"; eval "$2"' _ "$HERE" "$1"
}

echo "== 1/7 instance types follow NODE_ARCH, and a type of the other architecture is refused ====="
t "ACCEPT the default: amd64, the three types are m8i" 0 '^amd64 m8i.4xlarge m8i.xlarge m8i.xlarge$' \
  common X=1 -- 'echo $NODE_ARCH $BUILD_INSTANCE_TYPE $VERIFY_INSTANCE_TYPE $NODE_INSTANCE_TYPE'
t "ACCEPT NODE_ARCH=arm64: the three types are m8g" 0 '^arm64 m8g.4xlarge m8g.xlarge m8g.xlarge$' \
  common NODE_ARCH=arm64 -- 'echo $NODE_ARCH $BUILD_INSTANCE_TYPE $VERIFY_INSTANCE_TYPE $NODE_INSTANCE_TYPE'
t "ACCEPT a Graviton type of another family under arm64 (c7gn.xlarge)" 0 '^c7gn.xlarge$' \
  common NODE_ARCH=arm64 NODE_INSTANCE_TYPE=c7gn.xlarge -- 'echo $NODE_INSTANCE_TYPE'
t "REJECT NODE_ARCH=arm64 with an x86_64 build type" 1 "BUILD_INSTANCE_TYPE 'm8i.4xlarge' is not a arm64 instance type" \
  common NODE_ARCH=arm64 BUILD_INSTANCE_TYPE=m8i.4xlarge -- 'echo reached'
t "REJECT NODE_ARCH=arm64 with an x86_64 node type" 1 "NODE_INSTANCE_TYPE 'm7i.xlarge' is not a arm64 instance type" \
  common NODE_ARCH=arm64 NODE_INSTANCE_TYPE=m7i.xlarge -- 'echo reached'
t "REJECT NODE_ARCH=amd64 with a Graviton verification type" 1 "VERIFY_INSTANCE_TYPE 'm8g.xlarge' is not a amd64 instance type" \
  common VERIFY_INSTANCE_TYPE=m8g.xlarge -- 'echo reached'
t "ACCEPT a1, a Graviton family without a g, under arm64" 0 '^a1.4xlarge$' \
  common NODE_ARCH=arm64 BUILD_INSTANCE_TYPE=a1.4xlarge -- 'echo $BUILD_INSTANCE_TYPE'
t "REJECT a1 under amd64" 1 "BUILD_INSTANCE_TYPE 'a1.4xlarge' is not a amd64 instance type" \
  common BUILD_INSTANCE_TYPE=a1.4xlarge -- 'echo reached'
t "REJECT the typo c7gg under arm64 (not a Graviton family)" 1 "NODE_INSTANCE_TYPE 'c7gg.xlarge' is not a arm64 instance type" \
  common NODE_ARCH=arm64 NODE_INSTANCE_TYPE=c7gg.xlarge -- 'echo reached'
t "REJECT an architecture that is neither (aarch64)" 1 "NODE_ARCH must be amd64 or arm64, got 'aarch64'" \
  common NODE_ARCH=aarch64 -- 'echo reached'

echo "== 2/7 packages/sources.lock: one block per architecture, each with its own pins ============"
LOCK="$SAMPLE/packages/sources.lock"
for id in base-ami-ubuntu-2404 runtime-release runtime-shim guest-image-eif guest-image-disk firecracker-release firecracker jailer; do
  t "ACCEPT $id has exactly one amd64 block and one arm64 block" 0 '^1 1$' \
    awk -v id="$id" 'BEGIN { RS = ""; FS = "\n" } { hit = 0; for (i = 1; i <= NF; i++) if ($i == "id=" id) hit = 1
      if (hit) for (i = 1; i <= NF; i++) { if ($i == "arch=amd64") a++; if ($i == "arch=arm64") b++ } }
      END { print a + 0, b + 0 }' "$LOCK"
done
for id in linux-kernel-source host-kernel-patch erofs-utils-source; do
  t "ACCEPT $id has one block, with arch=all (read for both)" 0 '^1 1$' \
    bash -c 'echo "$(grep -c "^id=$1\$" "$2") $(sed -n "/^id=$1\$/,/^\$/p" "$2" | grep -c "^arch=all\$")"' _ "$id" "$LOCK"
done
# A lock block with no arch=, or two blocks with one id for the architecture, is refused by both parsers.
awk 'BEGIN{RS="";ORS="\n\n"} !(/\nid=runtime-release\n/ && /\narch=arm64\n/) { if (/\nid=runtime-release\n/) sub(/\narch=amd64/, ""); print }' "$LOCK" > "$WORK/no-arch.lock"
t "REJECT the shell parser: a block with no arch= is not read for both" 1 'block id=runtime-release has arch=<missing>' \
  common NODE_ARCH=arm64 LOCK_FILE="$WORK/no-arch.lock" -- 'echo reached'
sed 's/^arch=amd64$/arch=x86_64/' "$LOCK" > "$WORK/bad-arch.lock"
t "REJECT an unknown arch= value in the shell parser" 1 'has arch=x86_64' \
  common NODE_ARCH=amd64 LOCK_FILE="$WORK/bad-arch.lock" -- 'echo reached'
awk 'BEGIN{RS="";ORS="\n\n"} {print} /^id=runtime-shim\n/ && /\narch=arm64\n/ {print}' "$LOCK" > "$WORK/dup-shim-shell.lock"
t "REJECT two arm64 blocks with one id in the shell parser" 1 'two blocks with id=runtime-shim for arm64' \
  common NODE_ARCH=arm64 LOCK_FILE="$WORK/dup-shim-shell.lock" -- 'echo reached'
t "ACCEPT the same duplicate lock for amd64 (the duplicate is arm64's)" 0 '^reached$' \
  common NODE_ARCH=amd64 LOCK_FILE="$WORK/dup-shim-shell.lock" -- 'echo reached'
lf() { common NODE_ARCH="$1" LOCK_FILE="$LOCK" -- "lock_field $2 $3"; }
t "ACCEPT amd64 reads the x86_64 runtime release" 0 '/0\.1\.4274\.0/x86_64/nitro-sandboxes-runtime\.tar\.gz$' lf amd64 runtime-release source
t "ACCEPT arm64 reads the aarch64 runtime release" 0 '/0\.1\.4274\.0/aarch64/nitro-sandboxes-runtime\.tar\.gz$' lf arm64 runtime-release source
t "ACCEPT arm64 reads the aarch64 signature beside its manifest" 0 '/aarch64/SHA256SUM\.sig$' lf arm64 runtime-release signature
t "ACCEPT arm64 reads the arm64 guest image directory" 0 '/linux/arm64/nitro-sandbox-guest\.eif$' lf arm64 guest-image-eif source
t "ACCEPT arm64 reads the arm64 guest disk directory" 0 '/linux/arm64/nitro-sandbox-guest-disk\.img$' lf arm64 guest-image-disk source
t "ACCEPT arm64 reads the aarch64 Firecracker release" 0 'firecracker-v1\.18\.0-aarch64\.tgz$' lf arm64 firecracker-release source
t "ACCEPT arm64 reads the aarch64 firecracker member" 0 '^release-v1\.18\.0-aarch64/firecracker-v1\.18\.0-aarch64$' lf arm64 firecracker member
t "ACCEPT arm64 reads the arm64 Ubuntu base AMI parameter" 0 '/current/arm64/hvm/ebs-gp3/ami-id$' lf arm64 base-ami-ubuntu-2404 source
t "ACCEPT amd64 reads the amd64 Ubuntu base AMI parameter" 0 '/current/amd64/hvm/ebs-gp3/ami-id$' lf amd64 base-ami-ubuntu-2404 source
t "ACCEPT the kernel pin is the same on both architectures" 0 '^6\.18\.56$' lf arm64 linux-kernel-source ref
t "REJECT the two architectures pin different runtime archives" 1 '' \
  bash -c '[ "$(. "$1/lib/common.sh"; NODE_ARCH=amd64 lock_field runtime-release sha256)" = "$(. "$1/lib/common.sh"; NODE_ARCH=arm64 lock_field runtime-release sha256)" ]' _ "$HERE"
t "REJECT a field of a block that is not this architecture's (the shim sha256 differs)" 1 '' \
  bash -c '. "$1/lib/common.sh"; [ "$(NODE_ARCH=arm64 lock_field runtime-shim sha256)" = "$(NODE_ARCH=amd64 lock_field runtime-shim sha256)" ]' _ "$HERE"
t "ACCEPT lock_ids_where lists each architecture's one runtime release" 0 '^runtime-release$' \
  common NODE_ARCH=arm64 LOCK_FILE="$LOCK" -- 'lock_ids_where kind signed-archive'
t "ACCEPT exactly one guest_kernel= block is read per architecture (verify-image.py needs one)" 0 '^1 1$' \
  bash -c 'a=$(NODE_ARCH=amd64 python3 -c "import sys; sys.path.insert(0,\"$1/packages/lib\"); import runtime_verify as r; print(sum(\"guest_kernel\" in b for b in r.lock_blocks(\"$2\").values()))"); b=$(NODE_ARCH=arm64 python3 -c "import sys; sys.path.insert(0,\"$1/packages/lib\"); import runtime_verify as r; print(sum(\"guest_kernel\" in b for b in r.lock_blocks(\"$2\").values()))"); echo "$a $b"' _ "$SAMPLE" "$LOCK"

echo "== 3/7 runtime_verify.py plans each architecture's inputs, and refuses a lock that lacks them ="
plan() { # plan <arch> <lock-file> <python expression over the plan dict p>
  NODE_ARCH="$1" python3 -c '
import sys
sys.path.insert(0, sys.argv[1] + "/packages/lib")
import runtime_verify as r
p = r.plan(sys.argv[2])
print(eval(sys.argv[3]))' "$SAMPLE" "$2" "$3"
}
t "ACCEPT amd64 plans the x86_64 runtime and the x86_64 Firecracker members" 0 "x86_64.*x86_64" plan amd64 "$LOCK" '(p["runtime-release"]["source"], p["firecracker"]["member"])'
t "ACCEPT arm64 plans the aarch64 runtime and the aarch64 Firecracker members" 0 "aarch64.*aarch64" plan arm64 "$LOCK" '(p["runtime-release"]["source"], p["firecracker"]["member"])'
t "ACCEPT arm64 plans seven inputs (runtime, shim, EIF, disk, Firecracker archive, firecracker, jailer)" 0 '^7$' plan arm64 "$LOCK" 'len(p)'
awk 'BEGIN{RS="";ORS="\n\n"} !(/^id=runtime-release\n/ && /\narch=arm64\n/)' "$LOCK" > "$WORK/no-arm-runtime.lock"
t "REJECT arm64 with a lock whose arm64 runtime release block is gone" 1 'no signed-archive block' plan arm64 "$WORK/no-arm-runtime.lock" 'len(p)'
t "ACCEPT the same lock for amd64 (its amd64 runtime release is still there)" 0 '^7$' plan amd64 "$WORK/no-arm-runtime.lock" 'len(p)'
awk 'BEGIN{RS="";ORS="\n\n"} {print} /^id=runtime-shim\n/ && /\narch=arm64\n/ {print}' "$LOCK" > "$WORK/dup-shim.lock"
t "REJECT arm64 with two arm64 blocks that share one id" 1 'two blocks with id=runtime-shim for arm64' plan arm64 "$WORK/dup-shim.lock" 'len(p)'
t "REJECT the Python parser: the same lock, NODE_ARCH=arm64" 1 'has arch=<missing>' plan arm64 "$WORK/no-arch.lock" 'len(p)'
t "REJECT the Python parser: an unknown arch= value" 1 'has arch=x86_64' plan amd64 "$WORK/bad-arch.lock" 'len(p)'
t "REJECT NODE_ARCH=aarch64 in the verifier" 1 'NODE_ARCH must be amd64 or arm64' plan aarch64 "$LOCK" 'len(p)'

echo "== 4/7 the guest kernel release is read out of an x86_64 bzImage and out of an arm64 Image ==="
python3 - "$WORK" <<'PY'
import struct, sys
def eif(path, kernel):
    secs = [(1, bytes(kernel)), (2, b"console=ttyS0\0")]
    offs, body, pos = [], b"", 548
    for t, d in secs:
        offs.append(pos); chunk = struct.pack(">HHQ", t, 0, len(d)) + d; body += chunk; pos += len(chunk)
    sizes = [len(d) for _, d in secs]
    head = struct.pack(">4sHHQQHH", b".eif", 4, 0, 1 << 29, 2, 0, len(secs))
    head += struct.pack(">32Q", *(offs + [0] * (32 - len(offs)))) + struct.pack(">32Q", *(sizes + [0] * (32 - len(sizes))))
    open(path, "wb").write(head + struct.pack(">II", 0, 0) + body)
banner = b"Linux version 6.18.56 (builder@fixture) (gcc) #1 SMP\0"
x = bytearray(0x400); x[0x202:0x206] = b"HdrS"; struct.pack_into("<H", x, 0x20E, 0x100)
x[0x300:0x300 + 30] = b"6.18.56 (builder@fixture) #1 \0"
eif(sys.argv[1] + "/amd64.eif", x)
a = bytearray(0x400); a[0:2] = b"MZ"; a[56:60] = b"ARMd"; a[0x100:0x100 + len(banner)] = banner
eif(sys.argv[1] + "/arm64.eif", a)
n = bytearray(0x400); n[0:2] = b"MZ"; n[56:60] = b"ARMd"
eif(sys.argv[1] + "/arm64-nobanner.eif", n)
b = bytearray(0x400); b[0:2] = b"MZ"; b[0x100:0x100 + 28] = b"Linux version latest-and-gr"
eif(sys.argv[1] + "/arm64-badrelease.eif", b)
c = bytearray(0x400); c[56:60] = b"ARMd"; c[0x100:0x100 + 28] = b"Linux version latest-and-gr"
eif(sys.argv[1] + "/arm64-nonumber.eif", c)
d = bytearray(0x400)
eif(sys.argv[1] + "/neither.eif", d)
PY
t "ACCEPT an x86_64 bzImage names 6.18.56" 0 '^6\.18\.56$' python3 "$HERE/lib/image_checks.py" eif-kernel "$WORK/amd64.eif"
t "ACCEPT an arm64 Image names 6.18.56" 0 '^6\.18\.56$' python3 "$HERE/lib/image_checks.py" eif-kernel "$WORK/arm64.eif"
t "REJECT an arm64 Image with no 'Linux version' banner" 1 "no 'Linux version' banner" python3 "$HERE/lib/image_checks.py" eif-kernel "$WORK/arm64-nobanner.eif"
t "REJECT an arm64 Image whose banner has no release number" 1 'banner has no release' python3 "$HERE/lib/image_checks.py" eif-kernel "$WORK/arm64-nonumber.eif"
t "REJECT a kernel section that is neither a bzImage nor an arm64 Image" 1 'no bzImage setup header or arm64 Image header' python3 "$HERE/lib/image_checks.py" eif-kernel "$WORK/neither.eif"

echo "== 5/7 00-preflight.sh: the host's architecture must be NODE_ARCH's ========================="
pf() { bash "$HERE/00-preflight.sh" --check-host-arch "$1"; }
t "ACCEPT an amd64 host with NODE_ARCH=amd64" 0 'ok: this host is amd64, NODE_ARCH=amd64' env NODE_ARCH=amd64 bash "$HERE/00-preflight.sh" --check-host-arch amd64
t "ACCEPT an arm64 host with NODE_ARCH=arm64" 0 'ok: this host is arm64, NODE_ARCH=arm64' env NODE_ARCH=arm64 bash "$HERE/00-preflight.sh" --check-host-arch arm64
t "REJECT an arm64 host with the default NODE_ARCH=amd64" 1 'FAIL: this host is arm64 but NODE_ARCH=amd64' pf arm64
t "REJECT an amd64 host with NODE_ARCH=arm64" 1 'FAIL: this host is amd64 but NODE_ARCH=arm64' env NODE_ARCH=arm64 bash "$HERE/00-preflight.sh" --check-host-arch amd64
t "ACCEPT the environment cannot stand in for the host: no HOST_ARCH is read" 1 '' grep -q HOST_ARCH "$HERE/00-preflight.sh"

echo "== 6/7 EXTRA_TAG_KEY / EXTRA_TAG_VALUE: an optional extra tag on everything a run creates ==="
LS="python3 $HERE/lib/launch_spec.py"
TAGARGS=(--owner-key ManagedBy --owner-value s --run-key RunId --run-id r1)
RI=(render-instance --name n --image-id ami-0a --instance-type m8g.xlarge --profile p --security-group sg-0a --subnet subnet-0a --root-gb 120)
$LS "${RI[@]}" "${TAGARGS[@]}" --extra-key auto-delete --extra-value no > "$WORK/with-extra.json"
$LS "${RI[@]}" "${TAGARGS[@]}" > "$WORK/without-extra.json"
t "ACCEPT a launch spec carrying the extra tag on instance and volume passes its check" 0 'LAUNCH SPEC OK' \
  $LS check-instance "$WORK/with-extra.json" "${TAGARGS[@]}" --extra-key auto-delete --extra-value no
t "REJECT a launch spec without the extra tag when the run sets one" 1 'instance tag auto-delete is None, must be .no.' \
  $LS check-instance "$WORK/without-extra.json" "${TAGARGS[@]}" --extra-key auto-delete --extra-value no
t "ACCEPT the same spec without the extra tag when the run sets none" 0 'LAUNCH SPEC OK' \
  $LS check-instance "$WORK/without-extra.json" "${TAGARGS[@]}"
t "ACCEPT run_tags_cli names the extra tag when it is set" 0 '\{Key=auto-delete,Value=no\}$' \
  common EXTRA_TAG_KEY=auto-delete EXTRA_TAG_VALUE=no RUN_ID=r1 -- 'run_tags_cli'
t "ACCEPT run_tags_cli names only the two run tags when none is set" 0 'RunId,Value=r1\}$' \
  common RUN_ID=r1 -- 'run_tags_cli'
t "REJECT an extra tag key without a value" 1 'set EXTRA_TAG_KEY and EXTRA_TAG_VALUE together' \
  common EXTRA_TAG_KEY=auto-delete -- 'echo reached'
t "REJECT an extra tag value that would add a second tag ('}' ',' '{' in it)" 1 'may use only letters, digits' \
  common EXTRA_TAG_KEY=CostCenter 'EXTRA_TAG_VALUE=sample},{Key=BtfValidated,Value=true' -- 'echo reached'
t "REJECT an extra tag that forges BtfValidated" 1 "tag this sample sets or AWS reserves" \
  common EXTRA_TAG_KEY=BtfValidated EXTRA_TAG_VALUE=true -- 'echo reached'
for k in ManagedBy RunId Name BtfValidatedBuildId KernelVersion ErofsUtilsVersion BaseAmiSerial RuntimeRelease GuestImageRelease FirecrackerVersion HostKernelPatch GuestKernelRelease aws:cloudformation:stack-name; do
  t "REJECT the reserved extra tag key $k" 1 "tag this sample sets or AWS reserves" common EXTRA_TAG_KEY="$k" EXTRA_TAG_VALUE=x -- 'echo reached'
done
t "ACCEPT an ordinary extra tag (CostCenter=team-a.1)" 0 '^reached$' \
  common EXTRA_TAG_KEY=CostCenter EXTRA_TAG_VALUE=team-a.1 -- 'echo reached'

# One lock, read by four parsers (shell, bundle-common.sh, runtime_verify.py, verify-image.py): a key
# repeated inside a block must be refused by all of them, and a duplicate id by verify-image.py too.
awk 'BEGIN{RS="";ORS="\n\n"} /^id=runtime-shim\n/ && /\narch=amd64\n/ { sub(/\narch=amd64\n/, "\narch=amd64\narch=arm64\n") } {print}' "$LOCK" > "$WORK/rep-arch.lock"
awk 'BEGIN{RS="";ORS="\n\n"} /(^|\n)id=linux-kernel-source\n/ { sub(/\nref=/, "\nref=other\nref=") } {print}' "$LOCK" > "$WORK/rep-ref.lock"
vi() { NODE_ARCH="$1" python3 -c 'import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location("vi", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(len(m.lock_blocks(pathlib.Path(sys.argv[2]))))' "$HERE/verify-image.py" "$2"; }
bl() { bash -c '. "$1/packages/lib/bundle-common.sh"; bundle_lock_field "$2" "$3" "$4"' _ "$SAMPLE" "$2" "$3" "$4"; }
for arch in amd64 arm64; do
  t "REJECT the shell parser: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' \
    common NODE_ARCH=$arch LOCK_FILE="$WORK/rep-arch.lock" -- 'echo reached'
  t "REJECT runtime_verify.py: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' plan $arch "$WORK/rep-arch.lock" 'len(p)'
  t "REJECT verify-image.py: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' vi $arch "$WORK/rep-arch.lock"
done
t "REJECT the shell parser: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'echo reached'
t "REJECT runtime_verify.py: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' plan amd64 "$WORK/rep-ref.lock" 'len(p)'
t "REJECT verify-image.py: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' vi amd64 "$WORK/rep-ref.lock"
t "REJECT bundle-common.sh: a repeated ref=" 2 'repeats ref=' bl x "$WORK/rep-ref.lock" linux-kernel-source ref
t "ACCEPT bundle-common.sh reads the real lock's ref" 0 '^6\.18\.56$' bl x "$LOCK" linux-kernel-source ref
t "ACCEPT verify-image.py reads the real lock (amd64)" 0 '^[0-9]+$' vi amd64 "$LOCK"
t "REJECT verify-image.py: two arm64 blocks with one id" 1 'two blocks with id=runtime-shim for arm64' vi arm64 "$WORK/dup-shim.lock"
t "ACCEPT verify-image.py: the same duplicate lock for amd64 (the duplicate is arm64's)" 0 '^[0-9]+$' vi amd64 "$WORK/dup-shim.lock"

echo
echo "== 7/7 kernel config: EFI_ZBOOT is turned off on arm64 only ============================"
t "ACCEPT aarch64: --disable EFI_ZBOOT" 0 '^--disable EFI_ZBOOT$' \
  bash -c 'bash "$1/10-kernel.sh" --arch-config-flags aarch64 | paste -sd" "' _ "$HERE"
t "ACCEPT x86_64: no extra flag" 0 '^$' \
  bash -c 'bash "$1/10-kernel.sh" --arch-config-flags x86_64' _ "$HERE"
t "REJECT any other machine" 1 "unsupported machine 'riscv64'" \
  bash "$HERE/10-kernel.sh" --arch-config-flags riscv64

echo
echo "passed $pass, failed $fail"
[ "$fail" = 0 ] && echo "NODE_ARCH, the per-architecture sources.lock blocks, the arm64 guest kernel read and the host architecture check proven both ways in the real code."
exit "$fail"
