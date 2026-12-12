#!/usr/bin/env bash
# test-arch.sh: NODE_ARCH=amd64|arm64, proven both ways in the real scripts, with no AWS call and no
# cluster. Run from this sample's folder:  bash scripts/test-arch.sh
#   1. instance types: the defaults follow NODE_ARCH; a type of the other architecture is refused
#      (scripts/lib/common.sh); NODE_ARCH itself must be amd64 or arm64.
#   2. packages/sources.lock: every per-architecture input has exactly one block per architecture,
#      and each architecture reads its own runtime release, shim, guest image and Firecracker pins;
#      the four parsers (shell, bundle-common.sh, runtime_verify.py, verify-image.py) agree on it and
#      on malformed blocks (a key before its id=, no separator, a whitespace-only separator).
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
unset NODE_ARCH BUILD_INSTANCE_TYPE VERIFY_INSTANCE_TYPE NODE_INSTANCE_TYPE EXTRA_TAG_KEY EXTRA_TAG_VALUE   # each case sets its own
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
  common NODE_ARCH=arm64 LOCK_FILE="$WORK/no-arch.lock" -- 'lock_require; echo reached'
sed 's/^arch=amd64$/arch=x86_64/' "$LOCK" > "$WORK/bad-arch.lock"
t "REJECT an unknown arch= value in the shell parser" 1 'has arch=x86_64' \
  common NODE_ARCH=amd64 LOCK_FILE="$WORK/bad-arch.lock" -- 'lock_require; echo reached'
awk 'BEGIN{RS="";ORS="\n\n"} {print} /^id=runtime-shim\n/ && /\narch=arm64\n/ {print}' "$LOCK" > "$WORK/dup-shim-shell.lock"
t "REJECT two arm64 blocks with one id in the shell parser" 1 'two blocks with id=runtime-shim for arm64' \
  common NODE_ARCH=arm64 LOCK_FILE="$WORK/dup-shim-shell.lock" -- 'lock_require; echo reached'
t "ACCEPT the same duplicate lock for amd64 (the duplicate is arm64's)" 0 '^reached$' \
  common NODE_ARCH=amd64 LOCK_FILE="$WORK/dup-shim-shell.lock" -- 'lock_require; echo reached'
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
bl() { NODE_ARCH="$1" bash -c '. "$1/packages/lib/bundle-common.sh"; bundle_lock_field "$2" "$3" "$4"' _ "$SAMPLE" "$2" "$3" "$4"; }
bi() { NODE_ARCH="$1" bash -c '. "$1/packages/lib/bundle-common.sh"; bundle_lock_ids "$2"' _ "$SAMPLE" "$2"; }
for arch in amd64 arm64; do
  t "REJECT the shell parser: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' \
    common NODE_ARCH=$arch LOCK_FILE="$WORK/rep-arch.lock" -- 'lock_require; echo reached'
  t "REJECT runtime_verify.py: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' plan $arch "$WORK/rep-arch.lock" 'len(p)'
  t "REJECT verify-image.py: a repeated arch= in one block ($arch)" 1 'block id=runtime-shim repeats arch=' vi $arch "$WORK/rep-arch.lock"
done
t "REJECT the shell parser: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'lock_require; echo reached'
t "REJECT runtime_verify.py: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' plan amd64 "$WORK/rep-ref.lock" 'len(p)'
t "REJECT verify-image.py: a repeated ref=" 1 'block id=linux-kernel-source repeats ref=' vi amd64 "$WORK/rep-ref.lock"
t "REJECT bundle-common.sh: a repeated ref=" 2 'repeats ref=' bl amd64 "$WORK/rep-ref.lock" linux-kernel-source ref
t "ACCEPT bundle-common.sh reads the real lock's ref" 0 '^6\.18\.56$' bl amd64 "$LOCK" linux-kernel-source ref

# bundle-common.sh (make-bundle.sh and the offline bundle check) selects blocks by NODE_ARCH like the
# other three parsers: it read the last block with the id, whatever the architecture.
t "ACCEPT bundle-common.sh: amd64 reads the x86_64 runtime release" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' bl amd64 "$LOCK" runtime-release source
t "ACCEPT bundle-common.sh: arm64 reads the aarch64 runtime release" 0 '/aarch64/nitro-sandboxes-runtime\.tar\.gz$' bl arm64 "$LOCK" runtime-release source
t "ACCEPT bundle-common.sh: NODE_ARCH unset is amd64" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' \
  bash -c 'unset NODE_ARCH; . "$1/packages/lib/bundle-common.sh"; bundle_lock_field "$2" runtime-release source' _ "$SAMPLE" "$LOCK"
t "REJECT bundle-common.sh: an arm64 block is no answer for a field only amd64 has (no fallback)" 1 '^$' \
  bash -c '. "$1/packages/lib/bundle-common.sh"; NODE_ARCH=arm64 bundle_lock_field "$2" runtime-release no-such-field' _ "$SAMPLE" "$LOCK"
t "REJECT bundle-common.sh: NODE_ARCH=aarch64" 2 'NODE_ARCH must be amd64 or arm64' bi aarch64 "$LOCK"
for arch in amd64 arm64; do
  t "ACCEPT bundle-common.sh ids ($arch): runtime-release once, and no id twice" 0 '^1 0$' \
    bash -c 'ids="$(NODE_ARCH=$2 bash -c ". \"\$1/packages/lib/bundle-common.sh\"; bundle_lock_ids \"\$2\"" _ "$1" "$3")"; echo "$(printf "%s\n" "$ids" | grep -c "^runtime-release\$") $(printf "%s\n" "$ids" | sort | uniq -d | wc -l)"' _ "$SAMPLE" "$arch" "$LOCK"
done
t "REJECT bundle-common.sh ids: the arm64 duplicate id (arm64)" 2 'two blocks with id=runtime-shim for arm64' bi arm64 "$WORK/dup-shim.lock"
t "ACCEPT bundle-common.sh ids: the same duplicate lock for amd64" 0 'runtime-shim' bi amd64 "$WORK/dup-shim.lock"
t "REJECT bundle-common.sh: a block with no arch=" 2 'block id=runtime-release has arch=<missing>' bi arm64 "$WORK/no-arch.lock"
t "ACCEPT bundle-common.sh: bundle_expected on the real lock for each architecture names the same ids once" 0 '^1$' \
  bash -c 'a="$(NODE_ARCH=amd64 bash -c ". \"\$1/packages/lib/bundle-common.sh\"; bundle_expected \"\$2\" | cut -d\" \" -f1" _ "$1" "$2" | sort | md5sum)"; b="$(NODE_ARCH=arm64 bash -c ". \"\$1/packages/lib/bundle-common.sh\"; bundle_expected \"\$2\" | cut -d\" \" -f1" _ "$1" "$2" | sort | md5sum)"; [ "$a" = "$b" ] && echo 1' _ "$SAMPLE" "$LOCK"

# Malformed block boundaries, read by all four parsers (shell lock_field, bundle-common.sh, runtime_verify.py,
# verify-image.py): a key before the id= of its block, a block that follows another with no empty line, and one
# that follows it with a whitespace-only line. Each is refused or ignored the same way by every parser.
awk 'BEGIN { RS = ""; ORS = "\n\n" }
  /(^|\n)id=runtime-release\n/ && /\narch=amd64\n/ { n = split($0, L, "\n"); out = ""; src = ""
    for (i = 1; i <= n; i++) if (L[i] ~ /^source=/) src = L[i]; else rest = rest L[i] "\n"
    sub(/\n$/, "", rest); print src "\n" rest; rest = ""; next }
  { print }' "$LOCK" > "$WORK/key-before-id.lock"
joiner() { # joiner <separator line, or '' for none> <out>: the lock with the amd64 runtime-release block joined to the next
  awk -v sep="$1" 'BEGIN { RS = ""; ORS = "" }
    { if (NR > 1) printf "%s", (join ? "\n" sep (sep == "" ? "" : "\n") : "\n\n"); join = ($0 ~ /(^|\n)id=runtime-release\n/ && $0 ~ /\narch=amd64\n/); printf "%s", $0 }
    END { printf "\n\n" }' "$LOCK" > "$2"
}
joiner "" "$WORK/no-sep.lock"
joiner "  " "$WORK/ws-sep.lock"
rv_src() { NODE_ARCH=amd64 python3 -c 'import sys; sys.path.insert(0, sys.argv[1] + "/packages/lib")
import runtime_verify as r
print(r.lock_blocks(sys.argv[2])["runtime-release"].get("source", "<none>"))' "$SAMPLE" "$1"; }
vi_src() { NODE_ARCH=amd64 python3 -c 'import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location("vi", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.lock_blocks(pathlib.Path(sys.argv[2]))["runtime-release"].get("source", "<none>"))' "$HERE/verify-image.py" "$1"; }
sh_src() { common NODE_ARCH=amd64 LOCK_FILE="$1" -- 'lock_require; lock_field runtime-release source || echo "<none>"'; }
bn_src() { local o rc=0; o="$(bl amd64 "$1" runtime-release source)" || rc=$?; case $rc in 0) echo "$o" ;; 1) echo "<none>" ;; *) return 1 ;; esac; }
for p in sh_src bn_src rv_src vi_src; do
  t "ACCEPT $p: the real lock names the x86_64 runtime release source" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' "$p" "$LOCK"
  t "REJECT $p: a source= before the id= of its block is not the block's source" 0 '^<none>$' "$p" "$WORK/key-before-id.lock"
  t "REJECT $p: a block that follows another with no separator" 1 'block id=runtime-release repeats id=' "$p" "$WORK/no-sep.lock"
  t "REJECT $p: a block that follows another with a whitespace-only line" 1 'block id=runtime-release repeats id=' "$p" "$WORK/ws-sep.lock"
done

# One grammar in all four readers: one trailing CR is stripped; a key line is [A-Za-z_][A-Za-z0-9_]*=, and any
# other line (bad-key=, a tab-indented bad=, a comment) is ignored; an empty value is refused.
sed 's/$/\r/' "$LOCK" > "$WORK/crlf.lock"
sed '/^id=runtime-release$/a bad-key=1\nbad-key=2' "$LOCK" > "$WORK/bad-key.lock"
sed '/^id=runtime-release$/a \\tbad=1\n\\tbad=2' "$LOCK" > "$WORK/tab-key.lock"
sed '/^id=runtime-release$/a status=' "$LOCK" > "$WORK/empty-status.lock"
{ cat "$LOCK"; printf '\nid=\narch=all\n'; } > "$WORK/empty-id.lock"
for p in sh_src bn_src rv_src vi_src; do
  t "ACCEPT $p: a CRLF lock reads as the LF lock does" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' "$p" "$WORK/crlf.lock"
  t "ACCEPT $p: a repeated bad-key= is no key, so it is ignored" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' "$p" "$WORK/bad-key.lock"
  t "ACCEPT $p: a repeated tab-indented bad= is ignored" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' "$p" "$WORK/tab-key.lock"
  t "REJECT $p: status= with an empty value" 1 'empty value: status=' "$p" "$WORK/empty-status.lock"
  t "REJECT $p: id= with an empty value" 1 'empty value: id=' "$p" "$WORK/empty-id.lock"
done
# Raw records in every reader: a bare CR is a character of its line (not a line end), and an invalid UTF-8 byte
# anywhere, even in an ignored comment line, makes every reader refuse the lock.
sed '/^id=runtime-release$/,/^$/s/^source=.*/source=a\rb/' "$LOCK" > "$WORK/cr-in-value.lock"
awk -v RS= -v ORS= '{ printf "%s%s", (NR > 1 ? "\r" : ""), $0 } END { printf "\n" }' "$LOCK" > "$WORK/bare-cr-sep.lock"
{ printf '# a comment with an invalid UTF-8 byte \377\n'; cat "$LOCK"; } > "$WORK/bad-utf8.lock"
for p in sh_src bn_src rv_src vi_src; do
  t "ACCEPT $p: source=a<CR>b keeps its CR" 0 '^a.b$' "$p" "$WORK/cr-in-value.lock"
  t "REJECT $p: blocks joined by a bare CR are one block with repeated keys" 1 'repeats [a-z_]+=' "$p" "$WORK/bare-cr-sep.lock"
  t "REJECT $p: an invalid UTF-8 byte anywhere, even in a comment" 1 'not valid UTF-8' "$p" "$WORK/bad-utf8.lock"
done
# Bytes that are not text: a NUL (bash drops it from a value, so 32 a + NUL + 32 b would read as a valid
# 64-hex checksum), invalid UTF-8 in a value, and the surrogate-looking sequence ed a0 80. Every reader refuses them.
a32="$(printf 'a%.0s' $(seq 32))"; b32="$(printf 'b%.0s' $(seq 32))"
{ sed '/^id=runtime-release$/,/^$/s/^sha256=.*/sha256=@@NUL@@/' "$LOCK" | awk -v a="$a32" -v b="$b32" '{ i = index($0, "@@NUL@@"); if (i) { printf "%s", substr($0, 1, i - 1) a; printf "\0"; printf "%s\n", b } else print }'; } > "$WORK/nul.lock"
sed '/^id=runtime-release$/,/^$/s/^sha256=.*/sha256=ab\xffcd/' "$LOCK" > "$WORK/bad-utf8-value.lock"
sed '/^id=runtime-release$/,/^$/s/^sha256=.*/sha256=ab\xed\xa0\x80cd/' "$LOCK" > "$WORK/surrogate.lock"
# UTF-8 as the strict decoder defines it, not as glibc iconv does: above U+10FFFF and the 5-byte forms are refused
# by all four readers. Each is placed in an ignored comment, so only the byte check can refuse it.
n=0
for seq in '\xf4\x90\x80\x80' '\xf5\x80\x80\x80' '\xf7\xbf\xbf\xbf' '\xf8\x88\x80\x80\x80'; do
  n=$((n+1)); { printf "# $seq\n"; cat "$LOCK"; } > "$WORK/utf8-ext-$n.lock"
  for p in sh_src bn_src rv_src vi_src; do
    t "REJECT $p: the byte sequence $seq" 1 'not valid UTF-8' "$p" "$WORK/utf8-ext-$n.lock"
  done
done
# A key made of non-ASCII letters is no key (only [A-Za-z_][A-Za-z0-9_]* is), whatever the locale awk runs in.
sed "/^id=runtime-release$/a été=1\nété=2\nａ=1\nａ=2" "$LOCK" > "$WORK/nonascii-key.lock"
inloc() { local l="$1"; shift; LC_ALL="$l" "$@"; }
for loc in C C.utf8; do
  for p in sh_src bn_src rv_src vi_src; do
    t "ACCEPT $p: repeated non-ASCII keys are ignored (LC_ALL=$loc)" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' inloc "$loc" "$p" "$WORK/nonascii-key.lock"
  done
done
# No python3 on PATH: the shell readers cannot check the bytes, so they refuse (never pass).
mkdir -p "$WORK/nopy"; for c in awk tr wc cat sed grep; do ln -sf "$(command -v $c)" "$WORK/nopy/$c"; done
t "REJECT bundle-common.sh with no python3 on PATH" 2 'python3 is required' \
  env PATH="$WORK/nopy" "$(command -v bash)" -c '. "$1/packages/lib/bundle-common.sh"; bundle_lock_field "$2" runtime-release source' _ "$SAMPLE" "$LOCK"
t "the NUL fixture really holds a NUL byte" 0 '^1$' \
  bash -c '[ "$(tr -d "\0" < "$1" | wc -c)" != "$(wc -c < "$1")" ] && echo 1' _ "$WORK/nul.lock"
# The other byte-level cases agree in all four readers: a one-megabyte comment line, a tab-indented line, a
# comment with trailing spaces, and a BOM-free file with no final newline all leave the real lock's pins as they are.
{ printf '# %s\n' "$(head -c 1000000 /dev/zero | tr '\0' x)"; printf '\ttabbed=1\n# trailing space   \n'; cat "$LOCK"; printf '\nid=tail-block\narch=all\nref=1'; } > "$WORK/odd-bytes.lock"
for p in sh_src bn_src rv_src vi_src; do
  t "ACCEPT $p: a one-megabyte comment, a tab line, trailing spaces and no final newline" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' "$p" "$WORK/odd-bytes.lock"
  t "REJECT $p: a NUL inside a sha256 value" 1 'NUL byte' "$p" "$WORK/nul.lock"
  t "REJECT $p: invalid UTF-8 in a value" 1 'not valid UTF-8' "$p" "$WORK/bad-utf8-value.lock"
  t "REJECT $p: the surrogate-looking sequence ed a0 80" 1 'not valid UTF-8' "$p" "$WORK/surrogate.lock"
done
# A lock file literally named "-" is a file to all four readers (awk reads "-" as stdin unless it is fed by
# redirection). Run in a folder holding only that file, with empty standard input.
mkdir -p "$WORK/dash"; cp "$LOCK" "$WORK/dash/-"
indash() { (cd "$WORK/dash" && "$@" < /dev/null); }
for p in sh_src bn_src rv_src vi_src; do
  t "ACCEPT $p: a lock file named '-' is read as a file" 0 '/x86_64/nitro-sandboxes-runtime\.tar\.gz$' indash "$p" -
done
# The lookups check the lock themselves (clean.sh sources common.sh and never reads it, so sourcing does not),
# and a script that swallows a lookup failure calls lock_require first.
t "REJECT lock_field on a malformed lock: rc 2, nothing printed" 2 'repeats ref=' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'lock_field linux-kernel-source ref'
t "REJECT lock_ids_where on a malformed lock: rc 2" 2 'repeats ref=' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'lock_ids_where kind signed-archive'
t "ACCEPT sourcing common.sh with a malformed lock (clean.sh does)" 0 '^sourced$' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'echo sourced'
t "REJECT lock_require on a malformed lock" 1 'is malformed' \
  common LOCK_FILE="$WORK/rep-ref.lock" -- 'lock_require; echo reached'
for s in 20-erofs-utils.sh 30-runtime-install.sh 50-bake-prep.sh; do
  t "ACCEPT scripts/$s calls lock_require right after sourcing common.sh" 0 '^1$' bash -c 'sed -n "/^\. \"\$HERE\/lib\/common.sh\"/{n;p;q}" "$1/$2" | grep -c "^lock_require"' _ "$HERE" "$s"
done
t "ACCEPT packages/fetch-kernel-patch.sh calls lock_require" 0 '^1$' bash -c 'grep -c "^lock_require" "$1/packages/fetch-kernel-patch.sh"' _ "$SAMPLE"
# A missing or empty lock is an error in every reader, not "nothing to check".
: > "$WORK/empty.lock"
for p in sh_src bn_src rv_src vi_src; do
  t "REJECT $p: an empty lock" 1 'missing or empty' "$p" "$WORK/empty.lock"
  t "REJECT $p: a missing lock" 1 'missing or (empty|unreadable)' "$p" "$WORK/no-such.lock"
done
# The scripts that call lock_require do it before their first change to the host: a `sudo` stub counts calls
# (and stops the script with 77), and with a missing or empty lock the real script exits 1 with no call.
mkdir -p "$WORK/stub" "$WORK/stubhome"
printf '#!/bin/sh\necho x >> "$SUDO_CALLS"\nexit 77\n' > "$WORK/stub/sudo"; chmod +x "$WORK/stub/sudo"
guarded() { # guarded <script path under the sample> <lock file>: run it with the stub; print rc and the call count
  local rc=0; : > "$WORK/sudo.calls"
  PATH="$WORK/stub:$PATH" SUDO_CALLS="$WORK/sudo.calls" LOCK_FILE="$2" \
    bash "$SAMPLE/$1" > "$WORK/guarded.log" 2>&1 < /dev/null || rc=$?
  echo "rc=$rc sudo_calls=$(wc -l < "$WORK/sudo.calls" | tr -d ' ') :: $(tr '\n' ' ' < "$WORK/guarded.log")"
}
t "ACCEPT the control: scripts/20-erofs-utils.sh with the real lock reaches its first sudo call" 0 'rc=77 sudo_calls=1' guarded scripts/20-erofs-utils.sh "$LOCK"
for s in scripts/20-erofs-utils.sh scripts/30-runtime-install.sh scripts/50-bake-prep.sh packages/fetch-kernel-patch.sh; do
  t "REJECT $s with an empty lock: no sudo call" 0 'rc=1 sudo_calls=0' guarded "$s" "$WORK/empty.lock"
  t "REJECT $s with a missing lock: no sudo call" 0 'rc=1 sudo_calls=0' guarded "$s" "$WORK/no-such.lock"
done
# A lock that selects no block for NODE_ARCH is refused by all four readers (comments only; blocks of the
# other architecture only), and the stage scripts resolve what they need before their first change.
printf '# only comments\n# id=none\n' > "$WORK/comments.lock"
awk 'BEGIN { RS = ""; ORS = "\n\n" } /\narch=arm64(\n|$)/ { print; exit }' "$LOCK" > "$WORK/arm-only.lock"
printf 'id=unrelated\nkind=file\nref=1\narch=all\nsha256=n/a\nstatus=available\n' > "$WORK/unrelated.lock"
for p in sh_src bn_src rv_src vi_src; do
  t "REJECT $p: a lock of comments only" 1 'has no block for amd64' "$p" "$WORK/comments.lock"
  t "REJECT $p: a lock with arm64 blocks only, read as amd64" 1 'has no block for amd64' "$p" "$WORK/arm-only.lock"
done
# The special-file matrix, each probe bounded by a timeout (a FIFO used to block the Python readers).
mkfifo "$WORK/fifo.lock"; mkdir "$WORK/dir.lock"; ln -s "$WORK/nowhere" "$WORK/broken.lock"
cp "$LOCK" "$WORK/mode000.lock"; chmod 000 "$WORK/mode000.lock"
bounded() { local fn="$1"; shift; timeout 10 bash -c "SAMPLE='$SAMPLE'; HERE='$HERE'; $(declare -f common sh_src bn_src rv_src vi_src bl); \"\$@\"" _ "$fn" "$@"; }
for p in sh_src bn_src rv_src vi_src; do
  for kind in fifo dir broken; do
    t "REJECT $p: a $kind as sources.lock (no hang)" 1 'missing or (empty|unreadable)' bounded "$p" "$WORK/$kind.lock"
  done
  if [ "$(id -u)" != 0 ]; then t "REJECT $p: an unreadable (mode 000) sources.lock" 1 'missing or (empty|unreadable)|not valid|NUL' bounded "$p" "$WORK/mode000.lock"; fi
done
chmod 600 "$WORK/mode000.lock"
# Stage scripts, with the sudo stub: a lock with no usable records stops before the first sudo call. 50-bake-prep.sh
# runs from a copy laid out as on the build host (it refuses to run in a checkout).
HL="$WORK/hostlayout"; mkdir -p "$HL/usr/local/share/ubuntu-ami-sample" "$WORK/hostrun"; cp -a "$SAMPLE/." "$HL/usr/local/share/ubuntu-ami-sample/"
guarded_host() { # guarded_host <script> <lock>
  local rc=0; : > "$WORK/sudo.calls"
  PATH="$WORK/stub:$PATH" SUDO_CALLS="$WORK/sudo.calls" LOCK_FILE="$2" SYSROOT="$HL" ISSUE10_RUN_DIR="$WORK/hostrun" \
    STAGE_DIR="$HL/var/lib/ubuntu-ami-sample/stage" bash "$HL/usr/local/share/ubuntu-ami-sample/$1" > "$WORK/guarded.log" 2>&1 < /dev/null || rc=$?
  echo "rc=$rc sudo_calls=$(wc -l < "$WORK/sudo.calls" | tr -d ' ') :: $(tr '\n' ' ' < "$WORK/guarded.log")"
}
t "REJECT scripts/20-erofs-utils.sh with a comments-only lock: no sudo call" 0 'rc=1 sudo_calls=0' guarded scripts/20-erofs-utils.sh "$WORK/comments.lock"
t "REJECT scripts/20-erofs-utils.sh with an unrelated block only: no sudo call" 0 'rc=1 sudo_calls=0 :: .*erofs-utils-source' guarded scripts/20-erofs-utils.sh "$WORK/unrelated.lock"
t "REJECT scripts/50-bake-prep.sh with a comments-only lock: no sudo call" 0 'rc=1 sudo_calls=0 :: .*has no block' guarded_host scripts/50-bake-prep.sh "$WORK/comments.lock"
t "REJECT scripts/50-bake-prep.sh with an unrelated block only: no sudo call" 0 'rc=1 sudo_calls=0 :: .*has no (file|ref)=' guarded_host scripts/50-bake-prep.sh "$WORK/unrelated.lock"
# The fetch and bundle tools create their destination only after the lock has been read.
dest_absent() { # dest_absent <script> <lock> <destination>
  rm -rf "$3" 2> /dev/null || true
  LOCK_FILE="$2" bash "$SAMPLE/$1" "$3" > /dev/null 2>&1 < /dev/null; local rc=$?
  if [ -e "$3" ]; then echo "created rc=$rc"; else echo "absent rc=$rc"; fi
}
for s in packages/fetch-kernel.sh packages/fetch-erofs-utils.sh packages/fetch-kernel-patch.sh; do
  for k in empty.lock no-such.lock comments.lock unrelated.lock; do
    t "REJECT $s with $k: the destination is not created" 0 '^absent rc=1$' dest_absent "$s" "$WORK/$k" "$WORK/dest-$(basename "$s" .sh)-$k"
  done
done
for k in empty.lock no-such.lock comments.lock; do
  t "REJECT packages/make-bundle.sh build with $k: no output folder" 0 '^absent rc=1$' bash -c 'LOCK_FILE="$2" bash "$1/packages/make-bundle.sh" build "$3" > /dev/null 2>&1 < /dev/null; rc=$?; if [ -e "$3" ]; then echo "created rc=$rc"; else echo "absent rc=$rc"; fi' _ "$SAMPLE" "$WORK/$k" "$WORK/bundle-out-$k"
done
# Two small checks in common.sh: the reserved tag prefix is case-insensitive, and a hyphenated size is not refused locally.
t "REJECT the reserved extra tag key AWS:owner (any case)" 1 'tag this sample sets or AWS reserves' common EXTRA_TAG_KEY=AWS:owner EXTRA_TAG_VALUE=x -- 'echo reached'
t "ACCEPT m8g.metal-24xl under arm64 (EC2 stays the authority)" 0 '^reached$' common NODE_ARCH=arm64 BUILD_INSTANCE_TYPE=m8g.metal-24xl -- 'echo reached'
t "REJECT m8i.metal-24xl under arm64" 1 'is not a arm64 instance type' common NODE_ARCH=arm64 BUILD_INSTANCE_TYPE=m8i.metal-24xl -- 'echo reached'
# scripts/test-smoke.sh makes its short socket folder under SMOKE_TMPDIR (else TMPDIR, else /tmp), and refuses
# a base too long for the socket paths before it creates anything.
LONGBASE="$WORK/$(printf 'b%.0s' $(seq 70))"; mkdir -p "$LONGBASE"
t "REJECT scripts/test-smoke.sh with a SMOKE_TMPDIR over 40 bytes, before anything is created" 0 '^rc=1 created=0 .*Unix socket paths need it at 40 or fewer' \
  bash -c 'rc=0; out=$(SMOKE_TMPDIR="$2" bash "$1/test-smoke.sh" 2>&1) || rc=$?; echo "rc=$rc created=$(find "$2" -mindepth 1 | wc -l) $out"' _ "$HERE" "$LONGBASE"
# The limit is in bytes: 20 x é is 20 characters but 40 bytes (accepted), 40 x é is 80 bytes (refused, though
# bash counts 40 characters). --print-base prints the base it would use and creates nothing.
E20="/$(printf 'é%.0s' $(seq 19))"; E40="/$(printf 'é%.0s' $(seq 40))"
t "REJECT SMOKE_TMPDIR of 40 x é: 81 bytes, though bash counts 41 characters" 0 '^rc=1 .*is 81 bytes' \
  bash -c 'rc=0; out=$(LC_ALL=C.utf8 SMOKE_TMPDIR="$2" bash "$1/test-smoke.sh" --print-base 2>&1) || rc=$?; echo "rc=$rc $out"' _ "$HERE" "$E40"
t "ACCEPT SMOKE_TMPDIR of 19 x é (39 bytes)" 0 "^rc=0 $E20\$" \
  bash -c 'rc=0; out=$(LC_ALL=C.utf8 SMOKE_TMPDIR="$2" bash "$1/test-smoke.sh" --print-base 2>&1) || rc=$?; echo "rc=$rc $out"' _ "$HERE" "$E20"
t "ACCEPT a TMPDIR of 40 x é (81 bytes) is not used: the base falls back to /tmp" 0 '^rc=0 /tmp$' \
  bash -c 'rc=0; out=$(LC_ALL=C.utf8 TMPDIR="$2" bash "$1/test-smoke.sh" --print-base 2>&1) || rc=$?; echo "rc=$rc $out"' _ "$HERE" "$E40"
t "ACCEPT a short TMPDIR is the base" 0 '^rc=0 /short/dir$' \
  bash -c 'rc=0; out=$(TMPDIR=/short/dir bash "$1/test-smoke.sh" --print-base 2>&1) || rc=$?; echo "rc=$rc $out"' _ "$HERE"
t "REJECT verify-image.py: NODE_ARCH=aarch64" 1 'NODE_ARCH must be amd64 or arm64' vi aarch64 "$LOCK"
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

# The production path: the real arch_config_flags and the real lines that call it, cut out of 10-kernel.sh and
# run with a stub uname, ./scripts/config and make. An unsupported machine must stop before `make olddefconfig`.
KB="$WORK/kernel-block"; mkdir -p "$KB/scripts"
{ echo 'set -euo pipefail'
  echo 'die() { echo "FATAL: $*" >&2; exit 1; }'
  echo 'uname() { echo "$FAKE_MACHINE"; }'
  echo 'make() { echo "MAKE-CALLED $*"; }'
  sed -n '/^arch_config_flags() {/,/^}/p' "$HERE/10-kernel.sh"
  sed -n '/^# Captured first/,/^make olddefconfig/p' "$HERE/10-kernel.sh"
} > "$KB/prod.sh"
printf '#!/bin/sh\necho "CONFIG-CALLED $*"\n' > "$KB/scripts/config"; chmod +x "$KB/scripts/config"
# The previous caller, `mapfile < <(...)`, as the mutant the test must reject.
sed -e '/^archflags_text=/d' -e '/^archflags=()/d' -e 's|^\[ -z "\$archflags_text" \].*|mapfile -t archflags < <(arch_config_flags "$(uname -m)")|' "$KB/prod.sh" > "$KB/prod-old.sh"
prod() { (cd "$KB" && FAKE_MACHINE="$2" bash "$1"); }
t "ACCEPT production path: aarch64 sets EFI_ZBOOT off, then runs make olddefconfig" 0 'CONFIG-CALLED --disable EFI_ZBOOT[[:space:]]*MAKE-CALLED olddefconfig' \
  bash -c 'prod() { (cd "$1" && FAKE_MACHINE="$3" bash "$2"); }; prod "$@" | paste -sd" "' _ "$KB" prod.sh aarch64
t "ACCEPT production path: x86_64 adds no flag and runs make olddefconfig" 0 '^MAKE-CALLED olddefconfig$' prod prod.sh x86_64
t "REJECT production path: riscv64 stops before make olddefconfig" 1 "FATAL: unsupported kernel build architecture 'riscv64'" prod prod.sh riscv64
t "REJECT production path: riscv64 never prints MAKE-CALLED" 0 '^0$' \
  bash -c 'cd "$1" && FAKE_MACHINE=riscv64 bash prod.sh 2>/dev/null | grep -c MAKE-CALLED || true' _ "$KB"
t "REJECT mutant: the old mapfile caller does reach make olddefconfig on riscv64" 0 '^1$' \
  bash -c 'cd "$1" && FAKE_MACHINE=riscv64 bash prod-old.sh 2>/dev/null | grep -c MAKE-CALLED || true' _ "$KB"

echo
echo "passed $pass, failed $fail"
[ "$fail" = 0 ] && echo "NODE_ARCH, the per-architecture sources.lock blocks, the arm64 guest kernel read and the host architecture check proven both ways in the real code."
exit "$fail"
