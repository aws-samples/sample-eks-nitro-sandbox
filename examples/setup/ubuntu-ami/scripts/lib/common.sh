# common.sh: sourced by every script in this sample, on the workstation and on the build
# host alike. Loads config.env, sets defaults, and provides logging, assertion and
# ownership-tag helpers. Sourced, never executed, and never sets `set -e`: callers choose
# their own error discipline, and some stages (bake-prep, smoke) must run to completion so
# they can report why they failed instead of stopping at the first non-zero command.

SAMPLE_DIR="${SAMPLE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
# The repository root is three levels up from this sample folder
# (examples/setup/ubuntu-ami). Local runtime artifacts, logs and output belong under the
# repository's gitignored tmp/, never inside the sample folder (see AGENTS.md).
REPO_ROOT="${REPO_ROOT:-$(cd "$SAMPLE_DIR/../../.." && pwd)}"
# IN_CHECKOUT=1 when this copy of the sample sits in a repository checkout
# (<repo>/examples/<section>/<sample>, with AGENTS.md at the root). On the build host and on
# a node the sample is unpacked under /usr/local/share/ubuntu-ami-sample instead, and its
# local state defaults under /var/lib/ubuntu-ami-sample (setup.sh also passes it explicitly).
if [ -f "$REPO_ROOT/AGENTS.md" ] && [ "$(basename "$(cd "$SAMPLE_DIR/../.." && pwd)")" = examples ]; then
  IN_CHECKOUT=1
else
  IN_CHECKOUT=0
fi

# Logging and failure helpers, defined before the path-containment guard below so it can
# `die` with a clear message. Defined once; the rest of the file uses them too.
log()  { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die()  { printf 'FATAL: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# All local runtime state (logs, output, downloaded runtime artifacts) lives under a single
# repository-root base, tmp/issue10/run, which the root .gitignore already ignores. Nothing
# defaults inside the sample folder: see AGENTS.md ("Keep local files in the repository's
# tmp/ ... Never put them in a sample folder or its .gitignore").
if [ "$IN_CHECKOUT" = 1 ]; then
  : "${ISSUE10_RUN_DIR:=$REPO_ROOT/tmp/issue10/run}"
else
  : "${ISSUE10_RUN_DIR:=/var/lib/ubuntu-ami-sample/run}"
fi
: "${LOG_DIR:=$ISSUE10_RUN_DIR/logs}"
: "${OUT_DIR:=$ISSUE10_RUN_DIR/out}"

# config.env is local and gitignored; config.env.example documents every variable with a
# placeholder. Both the workstation driver and a build-host copy of this directory look for
# it in the sample root. UBUNTU_AMI_TESTS_IGNORE_CONFIG_ENV=1 is a TEST HOOK: the clusterless
# suites (scripts/test-*.sh, packages/test-*.sh) export it so a reader's own config.env cannot
# change what they test; nothing else sets it, so a real run always reads config.env.
if [ "${UBUNTU_AMI_TESTS_IGNORE_CONFIG_ENV:-}" != 1 ]; then
  for __common_cfg in "$SAMPLE_DIR/config.env" "$HOME/ubuntu-ami/config.env"; do
    [ -f "$__common_cfg" ] && { . "$__common_cfg"; break; }
  done
  unset __common_cfg
fi

: "${AWS_REGION:=us-west-2}"
: "${CLUSTER_NAME:=sandbox-demo}"   # the home page's default; the shell's own value wins
: "${RESOURCE_PREFIX:=ubuntu-ami-sample}"
: "${TAGS_OWNER_KEY:=ManagedBy}"
# An optional extra tag on every resource a run creates, for an account whose own policy needs one
# (for example one that removes untagged resources). Both or neither; unset by default.
: "${EXTRA_TAG_KEY:=}"; : "${EXTRA_TAG_VALUE:=}"
{ [ -z "$EXTRA_TAG_KEY" ] && [ -z "$EXTRA_TAG_VALUE" ]; } || { [ -n "$EXTRA_TAG_KEY" ] && [ -n "$EXTRA_TAG_VALUE" ]; } \
  || die "set EXTRA_TAG_KEY and EXTRA_TAG_VALUE together, or neither"
# The pair is spliced into AWS CLI shorthand (Key=..,Value=..), so only characters that cannot end
# an item or a list are allowed, and a key the sample owns (or that AWS reserves) is refused: the
# extra tag must not forge BtfValidated or the run's own tags.
if [ -n "$EXTRA_TAG_KEY" ]; then
  [[ "$EXTRA_TAG_KEY" =~ ^[A-Za-z0-9_.:/@+-]{1,128}$ && "$EXTRA_TAG_VALUE" =~ ^[A-Za-z0-9_.:/@+-]{1,256}$ ]] \
    || die "EXTRA_TAG_KEY and EXTRA_TAG_VALUE may use only letters, digits and _ . : / @ + - (a key up to 128 characters, a value up to 256)"
  case "$EXTRA_TAG_KEY" in
    Name|RunId|BtfValidated|BtfValidatedBuildId|KernelVersion|ErofsUtilsVersion|BaseAmiSerial|RuntimeRelease|GuestImageRelease|FirecrackerVersion|HostKernelPatch|GuestKernelRelease|[Aa][Ww][Ss]:*|"${TAGS_OWNER_KEY:-ManagedBy}"|"${TAGS_RUN_KEY:-RunId}") die "EXTRA_TAG_KEY '$EXTRA_TAG_KEY' is a tag this sample sets or AWS reserves; pick another key" ;;
  esac
fi
: "${TAGS_OWNER_VALUE:=$RESOURCE_PREFIX}"
: "${NAMESPACE:=ubuntu-ami-sample}"
: "${KERNEL_VERSION:=6.18.56}"
# The host kernel's local version suffix: the built kernel reports uname -r
# ${KERNEL_VERSION}${KERNEL_LOCALVERSION} (6.18.56-nitro-ga).
: "${KERNEL_LOCALVERSION:=-nitro-ga}"
: "${EROFS_UTILS_VERSION:=1.8.10}"
: "${RUNTIME_ARTIFACTS_DIR:=$ISSUE10_RUN_DIR/runtime}"

# Architecture: amd64 (x86_64) by default, or arm64 (Graviton). It picks the base AMI, the
# sources.lock blocks (runtime release, guest image, Firecracker) and the instance types. The AMI's
# architecture is the build host's, so a type of the other architecture is refused, before any call.
: "${NODE_ARCH:=amd64}"
case "$NODE_ARCH" in amd64|arm64) ;; *) die "NODE_ARCH must be amd64 or arm64, got '$NODE_ARCH'" ;; esac
export NODE_ARCH
case "$NODE_ARCH" in
  amd64) : "${BUILD_INSTANCE_TYPE:=m8i.4xlarge}"; : "${VERIFY_INSTANCE_TYPE:=m8i.xlarge}"; : "${NODE_INSTANCE_TYPE:=m8i.xlarge}" ;;
  arm64) : "${BUILD_INSTANCE_TYPE:=m8g.4xlarge}"; : "${VERIFY_INSTANCE_TYPE:=m8g.xlarge}"; : "${NODE_INSTANCE_TYPE:=m8g.xlarge}" ;;
esac
arch_matches_type() { # arch_matches_type <instance type>: an early, local guess; setup.sh asks EC2 for the real architecture
  # Graviton families: a1, or a 'g' after the generation with at most a d, n or en after it (m8g, c7gn, is4gen).
  local graviton=0; [[ "$1" =~ ^(a1|[a-z]+[0-9]+g(d|n|en)?)\.[a-z0-9-]+$ ]] && graviton=1
  { [ "$NODE_ARCH" = arm64 ] && [ "$graviton" = 1 ]; } || { [ "$NODE_ARCH" = amd64 ] && [ "$graviton" = 0 ]; }
}
for __t in BUILD_INSTANCE_TYPE VERIFY_INSTANCE_TYPE NODE_INSTANCE_TYPE; do
  arch_matches_type "${!__t}" || die "$__t '${!__t}' is not a $NODE_ARCH instance type; set NODE_ARCH to match, or pick a matching type"
done
unset __t

# Every local runtime directory must sit where nothing is one `git add` from publication
# (AGENTS.md: "Keep local files in the repository's tmp/ ... Never put them in a sample folder
# or its .gitignore"):
#   * in a checkout, ISSUE10_RUN_DIR, LOG_DIR, OUT_DIR and RUNTIME_ARTIFACTS_DIR must each resolve
#     at or under $REPO_ROOT/tmp/; anything else (inside the sample, elsewhere in the repository,
#     or outside the repository) is refused;
#   * outside a checkout (the build host's unpacked copy), they must not resolve inside that copy.
# A relative override is read relative to the sample folder (a fixed base, not the caller's
# working directory), and every value is canonicalized with `realpath -m` (symlinks in existing
# components resolved, missing components kept), then compared as whole path components. The
# guard runs once, before any directory is created, and replaces each value with its canonical
# absolute path, so a refused path is never created.
canon_path() { # canon_path <path> : absolute canonical path; relative paths are under SAMPLE_DIR
  local p="$1"
  case "$p" in /*) ;; *) p="$SAMPLE_DIR/$p" ;; esac
  if realpath -m / >/dev/null 2>&1; then
    realpath -m -- "$p"
  else
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$p"
  fi
}
path_within() { # path_within <path> <base> : 0 when <path> is <base> or below it (whole components)
  [ "$1" = "$2" ] || case "$1/" in "$2"/*) true ;; *) false ;; esac
}
if [ "$IN_CHECKOUT" = 1 ]; then
  __state_root=$(canon_path "$REPO_ROOT/tmp")
else
  __sample_copy=$(canon_path "$SAMPLE_DIR")
fi
guard_state_dir() { # guard_state_dir <var-name> : canonicalize the variable, refuse a forbidden location
  local name="$1" raw resolved
  raw="${!name}"
  [ -n "$raw" ] || die "$name is empty"
  resolved=$(canon_path "$raw") || die "$name: cannot resolve '$raw'"
  if [ "$IN_CHECKOUT" = 1 ]; then
    path_within "$resolved" "$__state_root" \
      || die "$name resolves to '$resolved', which is not under the repository's tmp/ ('$__state_root'). AGENTS.md keeps local files in the repository's gitignored tmp/ ('Keep local files in the repository's tmp/ ... Never put them in a sample folder or its .gitignore'). Leave it unset for the default under tmp/issue10/run, or point it below tmp/."
  else
    ! path_within "$resolved" "$__sample_copy" \
      || die "$name resolves to '$resolved', which is inside the sample copy ('$__sample_copy'); local state must live outside it (default /var/lib/ubuntu-ami-sample/run)."
  fi
  printf -v "$name" '%s' "$resolved"
}
guard_state_dir ISSUE10_RUN_DIR
guard_state_dir LOG_DIR
guard_state_dir OUT_DIR
guard_state_dir RUNTIME_ARTIFACTS_DIR
mkdir -p "$LOG_DIR" "$OUT_DIR" "$RUNTIME_ARTIFACTS_DIR"
# In a checkout, every temporary file the workstation scripts make (mktemp, Python's tempfile)
# goes to a private folder under ISSUE10_RUN_DIR, never the system temp folder; a TMPDIR the
# caller set is replaced. The build-host copy keeps the host's own default.
# The base, $ISSUE10_RUN_DIR/tmp, must be a real directory owned by this user with mode 0700
# (created so when absent); a symlink there is refused, so nothing is written where it points.
# Each process gets its own folder in the base with an unpredictable name (mktemp -d, mode 0700).
# A script that sources this file again keeps the TMPDIR it inherited only when that is such a
# folder: a direct child of the base, not a symlink, owned by this user, mode 0700. Nothing
# removes these folders on exit.
private_dir() { # private_dir <path>: 0 when <path> is a directory (not a symlink) owned by this user, mode 0700
  python3 -c 'import os, stat, sys
s = os.lstat(sys.argv[1])
sys.exit(0 if stat.S_ISDIR(s.st_mode) and s.st_uid == os.geteuid() and stat.S_IMODE(s.st_mode) & 0o777 == 0o700 else 1)' "$1" 2>/dev/null
}
if [ "$IN_CHECKOUT" = 1 ]; then
  __tmp_base="$ISSUE10_RUN_DIR/tmp"
  [ ! -L "$__tmp_base" ] || die "$__tmp_base is a symlink; the private temporary folder must be a real directory under $ISSUE10_RUN_DIR. Remove the link; nothing was written."
  [ -e "$__tmp_base" ] || { mkdir -p "$ISSUE10_RUN_DIR" && mkdir -m 0700 "$__tmp_base"; } || die "could not create the private temporary folder $__tmp_base"
  private_dir "$__tmp_base" || die "$__tmp_base must be a directory owned by you with mode 0700, and it is not; fix it (chmod 0700) or remove it."
  __tmp_base=$(canon_path "$__tmp_base")
  path_within "$__tmp_base" "$ISSUE10_RUN_DIR" || die "the private temporary folder resolves to '$__tmp_base', which is not under ISSUE10_RUN_DIR ('$ISSUE10_RUN_DIR')"
  __tmp_in=""
  if [ -n "${TMPDIR:-}" ] && [ ! -L "$TMPDIR" ]; then
    __tmp_in=$(canon_path "$TMPDIR")
    { [ "$(dirname "$__tmp_in")" = "$__tmp_base" ] && private_dir "$__tmp_in"; } || __tmp_in=""
  fi
  if [ -n "$__tmp_in" ]; then
    TMPDIR="$__tmp_in"
  else
    TMPDIR=$(mktemp -d "$__tmp_base/p.XXXXXXXXXX") || die "could not create a private temporary folder in $__tmp_base"
  fi
  export TMPDIR
  unset __tmp_base __tmp_in
fi

: "${LOCK_FILE:=$SAMPLE_DIR/packages/sources.lock}"
# Where the guest image is staged on the node (latest.eif, latest-disk.img and the rootfs.ext4
# symlink), and the shim's own data folder, which must NOT be inside the image folder.
: "${NITRO_SANDBOX_IMAGE_DIR:=/var/lib/nitro-sandbox-images}"
: "${NITRO_SANDBOX_DATA_DIR:=/var/lib/nitro-sandbox}"
# Off by default, the production setting: enclaves attest their real measurements.
# SHIM_DEBUG=true gives debug-mode enclaves whose attestation PCRs read zero; troubleshooting only.
: "${SHIM_DEBUG:=false}"
# SYSROOT is a TEST HOOK, empty on every real host: the build-host stages that write system
# files (31-wire-containerd.sh, 35-apparmor.sh, 50-bake-prep.sh) and scripts/verify-image.py
# prefix their fixed system paths with it, so the tracked clusterless tests can run the real
# scripts against a fixture tree.
: "${SYSROOT:=}"
if [ -n "$SYSROOT" ]; then
  case "$SYSROOT" in /*) ;; *) die "SYSROOT must be an absolute path, got '$SYSROOT'" ;; esac
  [ -d "$SYSROOT" ] || die "SYSROOT '$SYSROOT' is not a directory"
fi
# The on-image provenance manifest every build stage appends one line to.
: "${IMAGE_MANIFEST:=$SYSROOT/etc/ubuntu-ami-sample-manifest}"
# Node labels the isolated-sandbox RuntimeClass schedules on; both must be on the node.
: "${NODE_LABELS:=eks.amazonaws.com/nitro-sandbox=true,sandbox.preview/nitro=true}"

# Assert a condition and say what it means when it does not hold, so a failed build names
# the prerequisite it is missing rather than only a line number.
must() { # must <description> <command...>
  local what=$1; shift
  if "$@"; then printf 'ok: %s\n' "$what"; else printf 'FAILED: %s\n  (%s)\n' "$what" "$*" >&2; return 1; fi
}

# The ownership tag every AWS resource this sample creates must carry, in the shape the AWS
# CLI --tags argument and TagSpecifications both accept.
ownership_tag_cli() { printf 'Key=%s,Value=%s' "$TAGS_OWNER_KEY" "$TAGS_OWNER_VALUE"; }

# --- Run scope ---------------------------------------------------------------------------
# Every AWS resource the sample creates carries TWO tags, ManagedBy=<RESOURCE_PREFIX> and
# RunId=<RUN_ID>, and has a name derived from both, so two runs in one account never share or
# delete each other's resources. setup.sh picks RUN_ID (new_run_id: a UTC timestamp plus four
# random hex digits), reserves its run folder (reserve_run_dir) and persists it in
# $RUN_STATE_FILE; clean.sh, test.sh and the helper scripts read it from there, or from the
# RUN_ID environment variable (clean.sh: --run-id).
: "${TAGS_RUN_KEY:=RunId}"
: "${RUN_STATE_FILE:=$OUT_DIR/run-state.env}"
guard_state_dir RUN_STATE_FILE
valid_run_id() { [[ "${1:-}" =~ ^[a-z0-9]{1,20}$ ]]; }
# new_run_id: 16 characters of UTC time (20261028t221500z) and 4 random hex digits, 20 in all,
# so two starts in the same second still get different ids.
new_run_id() {
  local r
  r=$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n') && [[ "$r" =~ ^[0-9a-f]{4}$ ]] || die "could not read /dev/urandom for a run id"
  printf '%s%s\n' "$(date -u +%Y%m%dt%H%M%Sz)" "$r"
}
# reserve_run_dir: create $RUN_STATE_DIR with a plain mkdir (no -p), which fails when the
# folder already exists, so two runs can never share one.
reserve_run_dir() {
  mkdir -p "$OUT_DIR/runs"
  mkdir "$RUN_STATE_DIR" 2>/dev/null || die "run folder $RUN_STATE_DIR already exists: another run has id $RUN_ID. Start again for a new id, or pass RUN_ID=$RUN_ID only to resume that run."
}
# check_run_record: for an explicit RUN_ID (a resume, --join, test.sh, or clean.sh of a run this
# checkout has a record of), the run's own record $RUN_STATE_DIR/run-state.env must exist, and its
# RUN_ID, RESOURCE_PREFIX, NODEGROUP_NAME, NAMESPACE, CLUSTER_NAME and AWS_REGION lines must all
# equal this run's values (a missing line is a mismatch, so a record written before the cluster
# and Region were recorded is refused too). Otherwise it stops, naming the field and both values,
# before any call is made.
RUN_RECORD_KEYS="RUN_ID RESOURCE_PREFIX NODEGROUP_NAME NAMESPACE CLUSTER_NAME AWS_REGION NODE_ARCH EXTRA_TAG_KEY EXTRA_TAG_VALUE"
# AWS_ACCOUNT_ID is written into every record and checked by check_run_record for every caller (clean.sh
# included), after the keys above, against the account of the current credentials.
# ami_arch_matches <EC2 architecture>: 0 when it is NODE_ARCH's (x86_64 for amd64, arm64 for arm64).
ami_arch_matches() { case "$NODE_ARCH:$1" in amd64:x86_64|arm64:arm64) return 0 ;; *) return 1 ;; esac; }
write_run_record() { # write_run_record: the record setup.sh writes when it reserves the run
  local k
  resolve_account
  { for k in $RUN_RECORD_KEYS; do printf '%s=%s\n' "$k" "${!k}"; done
    printf 'AWS_ACCOUNT_ID=%s\n' "$AWS_ACCOUNT_ID"; } > "$RUN_STATE_DIR/run-state.env"
}
# check_run_record [<key>...]: the keys default to RUN_RECORD_KEYS (a resume, --join, test.sh: they build
# or read with NODE_ARCH and the extra tag, so those must match too). clean.sh passes RUN_SCOPE_KEYS only:
# it finds resources by ManagedBy and RunId and uses neither the architecture nor the extra tag, so an
# arm64 run is cleaned from a shell that has NODE_ARCH unset, and a record written before those lines
# existed is still cleaned.
RUN_SCOPE_KEYS="RUN_ID RESOURCE_PREFIX NODEGROUP_NAME NAMESPACE CLUSTER_NAME AWS_REGION"
# no_nul <file>: 0 when <file> holds no NUL byte. Bash drops a NUL from a $(...) value, so a state
# file read that way must be checked first: RUN_ID=te<NUL>strun1 would otherwise read as testrun1.
no_nul() { [ "$(LC_ALL=C tr -d '\0' < "$1" | wc -c)" = "$(wc -c < "$1")" ]; }
# state_value <file> <line prefix, e.g. RUN_ID= or 'export STAGE_BUCKET='>: print the value of a
# single-value state line. Returns 0 with the value, 1 (nothing printed) when the file or the line
# is absent, and 2 (with the reason on stderr) when the file holds a NUL byte or the line appears more
# than once: a repeated line makes the value ambiguous whichever copy is right. Callers stop on 2.
state_value() {
  local f="$1" p="$2" n
  [ -f "$f" ] || return 1
  no_nul "$f" || { echo "FATAL: $f contains a NUL byte; refusing to read ${p%=} from it. Nothing was changed." >&2; return 2; }
  n=$(awk -v p="$p" 'index($0, p) == 1 { c++ } END { print c + 0 }' "$f")
  case "$n" in
    0) return 1 ;;
    1) awk -v p="$p" 'index($0, p) == 1 { print substr($0, length(p) + 1) }' "$f" ;;
    *) echo "FATAL: $f has $n ${p%=} lines; it names that value once. Refusing to act on it. Nothing was changed." >&2; return 2 ;;
  esac
}
# read_node_role_arn: set NODE_ROLE_ARN from the run's iam.env without executing it. Only the single
# 'export NODE_ROLE_ARN=' line is read, and it must be the ARN of the node role this run's names
# derive (NODE_ROLE_NAME from RUN_ID), so a file naming another role, two ARNs, a NUL byte or shell
# text is refused. Nothing else in the file is used: the other names come from derive_run_names.
read_node_role_arn() {
  local f="$RUN_STATE_DIR/iam.env" v rc=0
  v=$(state_value "$f" 'export NODE_ROLE_ARN=') || rc=$?
  case "$rc" in
    0) ;;
    1) die "run $RUN_ID's $f has no NODE_ROLE_ARN line; build its AMI first with ./setup.sh --ami-only" ;;
    *) die "run $RUN_ID's $f is ambiguous (see above); refusing to use it. Nothing was changed." ;;
  esac
  [[ "$v" =~ ^arn:aws(-[a-z]+)*:iam::[0-9]{12}:role/${NODE_ROLE_NAME}$ ]] \
    || die "run $RUN_ID's $f names node role ARN '$v', which is not this run's role $NODE_ROLE_NAME; refusing to use it. Nothing was changed."
  # The role is in this run's account (the account check_run_record bound the record to, or the
  # current credentials' account on a fresh run): a string compare, no IAM call.
  resolve_account
  [[ "$v" == *":iam::${AWS_ACCOUNT_ID}:role/"* ]] \
    || die "run $RUN_ID's $f names node role ARN '$v', which is not in AWS account $AWS_ACCOUNT_ID; refusing to use it. Nothing was changed."
  NODE_ROLE_ARN="$v"
}
# require_recorded <variable> <record key>: the caller-supplied value of <variable> must equal the one
# <record key> line setup.sh wrote into the run's record when it established that resource, so a helper
# run by hand acts only on this run's AMI or security group. A string compare, no AWS call.
require_recorded() {
  local got rc=0
  got=$(state_value "$RUN_STATE_DIR/run-state.env" "$2=") || rc=$?
  [ "$rc" != 2 ] || die "run $RUN_ID's record is ambiguous about $2 (see above); refusing to act on it. Nothing was changed."
  [ "$rc" = 0 ] && [ -n "$got" ] || die "run $RUN_ID's record has no $2 line: ./setup.sh records it when it establishes that resource; refusing $1=${!1}. Nothing was changed."
  [ "${!1}" = "$got" ] || die "$1=${!1} is not run $RUN_ID's recorded $2 ($got); refusing to act on it. Nothing was changed."
}
check_run_record() {
  local f="$RUN_STATE_DIR/run-state.env" k got keys="${*:-$RUN_RECORD_KEYS}"
  [ -f "$f" ] || die "run $RUN_ID has no record at $f: RUN_ID=<id> only resumes a run this checkout started (leave RUN_ID unset for a new run). Nothing was changed."
  no_nul "$f" || die "run $RUN_ID's record $f contains a NUL byte; refusing to act on it. Nothing was changed."
  local n
  for k in $keys; do
    # Exactly one line per key: a repeated key is an ambiguous record, whichever of its values is right.
    n=$(grep -c "^$k=" "$f" || true)
    case "$n" in
      0) die "run $RUN_ID's record $f has no $k line, but this run has $k=${!k}; refusing to act on it. Nothing was changed." ;;
      1) ;;
      *) die "run $RUN_ID's record $f has $n $k lines; a record names each setting once. Refusing to act on it. Nothing was changed." ;;
    esac
    got=$(sed -n "s/^$k=//p" "$f")
    [ "$got" = "${!k}" ] || die "run $RUN_ID's record $f has $k=$got, but this run has $k=${!k}; refusing to act on it with different settings. Nothing was changed."
  done
  check_record_account "$f"
}
# resolve_account: AWS_ACCOUNT_ID is the account of the current credentials (one sts call per
# process). A failed or malformed lookup is a refusal, never a pass. Neither the flag nor the value
# is taken from the environment: each process that sources this file looks the account up itself.
unset __ACCOUNT_RESOLVED AWS_ACCOUNT_ID
resolve_account() {
  [ -z "${__ACCOUNT_RESOLVED:-}" ] || return 0
  local out rc=0
  out=$(aws sts get-caller-identity --query Account --output text 2>&1) || rc=$?
  { [ "$rc" = 0 ] && [[ "$out" =~ ^[0-9]{12}$ ]]; } \
    || die "could not determine the AWS account of these credentials (sts get-caller-identity: ${out:-exit $rc}); nothing was changed."
  AWS_ACCOUNT_ID="$out"; __ACCOUNT_RESOLVED=1
}
# check_record_account <record>: the run's record names exactly one AWS_ACCOUNT_ID, and it is the
# account of the current credentials. The record's other keys are checked first, so a record that
# fails on them is refused before this makes its one sts call.
check_record_account() {
  local f="$1" n got
  n=$(grep -c '^AWS_ACCOUNT_ID=' "$f" || true)
  [ "$n" -le 1 ] || die "run $RUN_ID's record $f has $n AWS_ACCOUNT_ID lines; refusing to act on it. Nothing was changed."
  [ "$n" = 1 ] || die "run $RUN_ID's record $f names no AWS account (it was written before that line existed). If you are sure which account the run used, add AWS_ACCOUNT_ID=<that 12-digit account> to $f and run this again. Nothing was changed."
  got=$(sed -n 's/^AWS_ACCOUNT_ID=//p' "$f")
  resolve_account
  [ "$got" = "$AWS_ACCOUNT_ID" ] \
    || die "run $RUN_ID's record $f is for AWS account $got, but these credentials are for $AWS_ACCOUNT_ID; refusing to act on it. Nothing was changed."
}
# lock_run: an exclusive, non-blocking lock on $RUN_STATE_DIR/run.lock, held for the rest of this
# process's life on file descriptor 9 (the kernel releases it when the process exits, however it
# exits), so two processes never act on one run at once; a second one is refused. The lock is
# flock(2), taken by Python's fcntl module on the descriptor the shell opened, so no flock
# command is needed.
lock_run() {
  local f="$RUN_STATE_DIR/run.lock" rc=0
  exec 9>>"$f" || die "could not open the run lock $f"
  python3 -c 'import errno, fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError as e:
    sys.exit(3 if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES) else "flock: %s" % e)' || rc=$?
  [ "$rc" != 3 ] || die "run $RUN_ID is in use: another process holds its lock $f. Wait for it to finish, then try again. Nothing was changed."
  [ "$rc" = 0 ] || die "could not lock $f (see the error above)"
}
# load_run_id: RUN_ID from the environment, else from $RUN_STATE_FILE. Returns 1 when neither
# has one; dies when the value found is malformed.
load_run_id() {
  local v
  if [ -n "${RUN_ID:-}" ]; then
    valid_run_id "$RUN_ID" || die "RUN_ID '$RUN_ID' is not 1 to 20 lowercase letters and digits"
    return 0
  fi
  [ -f "$RUN_STATE_FILE" ] || return 1
  no_nul "$RUN_STATE_FILE" || die "run state $RUN_STATE_FILE contains a NUL byte; refusing to read a run id from it. Nothing was changed."
  local rc=0
  v=$(state_value "$RUN_STATE_FILE" RUN_ID=) || rc=$?
  [ "$rc" != 2 ] || exit 1   # state_value printed why
  valid_run_id "$v" || die "run state $RUN_STATE_FILE has no valid RUN_ID line"
  RUN_ID=$v
}
# require_name <kind> <name> <max-length> <regex>: refuse a derived name the API would reject.
require_name() {
  local kind="$1" name="$2" max="$3" rx="$4"
  [ "${#name}" -le "$max" ] || die "$kind name '$name' is ${#name} characters; the limit is $max. Shorten RESOURCE_PREFIX ($RESOURCE_PREFIX)."
  [[ "$name" =~ $rx ]] || die "$kind name '$name' has characters the API refuses (allowed: $rx). Change RESOURCE_PREFIX."
}
# derive_run_names: every per-run name, from RESOURCE_PREFIX and RUN_ID, checked against the
# IAM, EC2, EKS and S3 name rules before anything uses it.
derive_run_names() {
  valid_run_id "${RUN_ID:-}" || die "derive_run_names: no valid RUN_ID"
  [[ "$RESOURCE_PREFIX" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "RESOURCE_PREFIX '$RESOURCE_PREFIX' must be lowercase letters, digits and hyphens, starting with a letter or digit"
  BUILD_ROLE_NAME="${RESOURCE_PREFIX}-${RUN_ID}-build"
  NODE_ROLE_NAME="${RESOURCE_PREFIX}-${RUN_ID}-node"
  INSTANCE_PROFILE="${RESOURCE_PREFIX}-${RUN_ID}-build"
  STAGE_POLICY_NAME="${RESOURCE_PREFIX}-${RUN_ID}-stage-read"
  SG_NAME="${RESOURCE_PREFIX}-${RUN_ID}-build-sg"
  LT_NAME="${RESOURCE_PREFIX}-${RUN_ID}-lt"
  NODEGROUP_NAME="${RESOURCE_PREFIX}-${RUN_ID}-ng"
  BUILD_NAME="${RESOURCE_PREFIX}-${RUN_ID}-build"
  VERIFY_NAME="${RESOURCE_PREFIX}-${RUN_ID}-verify"
  AMI_NAME="${RESOURCE_PREFIX}-${RUN_ID}"
  STAGE_BUCKET_PREFIX="${RESOURCE_PREFIX}-stage-${RUN_ID}"   # + "-<6 hex>" at creation
  RUN_STATE_DIR="$OUT_DIR/runs/$RUN_ID"
  EVIDENCE_DIR="${EVIDENCE_DIR:-$RUN_STATE_DIR/evidence}"
  guard_state_dir EVIDENCE_DIR
  require_name "IAM role" "$BUILD_ROLE_NAME" 64 '^[A-Za-z0-9+=,.@_-]+$'
  require_name "IAM role" "$NODE_ROLE_NAME" 64 '^[A-Za-z0-9+=,.@_-]+$'
  require_name "IAM instance profile" "$INSTANCE_PROFILE" 128 '^[A-Za-z0-9+=,.@_-]+$'
  require_name "IAM inline policy" "$STAGE_POLICY_NAME" 128 '^[A-Za-z0-9+=,.@_-]+$'
  require_name "EC2 security group" "$SG_NAME" 255 '^[A-Za-z0-9._-]+$'
  require_name "EC2 launch template" "$LT_NAME" 128 '^[A-Za-z0-9()./_-]{3,}$'
  require_name "EKS node group" "$NODEGROUP_NAME" 63 '^[A-Za-z0-9][A-Za-z0-9_-]*$'
  require_name "AMI" "$AMI_NAME" 128 '^[A-Za-z0-9()./_ -]{3,}$'
  require_name "S3 bucket" "${STAGE_BUCKET_PREFIX}-ffffff" 63 '^[a-z0-9][a-z0-9-]*[a-z0-9]$'
}
# require_run_id: load RUN_ID (env or run state) and derive the names, or stop.
require_run_id() {
  load_run_id || die "no RUN_ID: no RUN_ID environment variable and no run state at $RUN_STATE_FILE. Pass the run id (clean.sh --run-id <id>) or run ./setup.sh first."
  derive_run_names
}
# require_recorded_run: require_run_id, then check_run_record, for a helper that changes AWS. A helper
# runs as its own process (from setup.sh or by hand), so it checks the run's record, the account
# included, itself, before its first change.
require_recorded_run() {
  require_run_id
  check_run_record
}
# render_policy <template> <bucket>: a deploy/ policy with @STAGE_BUCKET@ and @RUN_ID@ filled in
# and its human-readable Comment key dropped, as compact JSON.
render_policy() {
  python3 -c '
import json, sys
text = open(sys.argv[1]).read().replace("@STAGE_BUCKET@", sys.argv[2]).replace("@RUN_ID@", sys.argv[3])
doc = json.loads(text)
doc.pop("Comment", None)
if "@" in json.dumps(doc):
    sys.exit("unrendered placeholder left in policy")
print(json.dumps(doc))
' "$1" "$2" "$RUN_ID"
}
# role_policy_is <expected-json>: read `aws iam get-role-policy --output json` on stdin; 0 only
# when its PolicyDocument (decoded when IAM returns it URL-encoded) equals <expected-json>.
role_policy_is() {
  python3 -c '
import json, sys, urllib.parse
doc = json.load(sys.stdin)["PolicyDocument"]
if isinstance(doc, str):
    doc = json.loads(urllib.parse.unquote(doc))
sys.exit(0 if json.dumps(doc, sort_keys=True) == json.dumps(json.loads(sys.argv[1]), sort_keys=True) else 1)
' "$1"
}
# run_tags_cli: both tags, as the items a shorthand TagSpecifications Tags=[...] list takes.
run_tags_cli() { printf '{Key=%s,Value=%s},{Key=%s,Value=%s}' "$TAGS_OWNER_KEY" "$TAGS_OWNER_VALUE" "$TAGS_RUN_KEY" "$RUN_ID"
  [ -z "$EXTRA_TAG_KEY" ] || printf ',{Key=%s,Value=%s}' "$EXTRA_TAG_KEY" "$EXTRA_TAG_VALUE"; }
# tags_match: read an AWS tag list ([{"Key":..,"Value":..}] or a {key: value} map) as JSON on
# stdin; 0 only when it carries ManagedBy=<RESOURCE_PREFIX> AND RunId=<RUN_ID>.
tags_match() {
  python3 -c '
import json, sys
t = json.load(sys.stdin)
if isinstance(t, list):
    t = {x.get("Key"): x.get("Value") for x in t}
sys.exit(0 if isinstance(t, dict) and t.get(sys.argv[1]) == sys.argv[2] and t.get(sys.argv[3]) == sys.argv[4] else 1)
' "$TAGS_OWNER_KEY" "$TAGS_OWNER_VALUE" "$TAGS_RUN_KEY" "$RUN_ID"
}
# json_get <python-expression over d>: read JSON on stdin and print the expression's value: one
# line per item for a list (an item that is itself a list is tab-joined), nothing for None.
json_get() {
  python3 -c '
import json, sys
d = json.load(sys.stdin)
r = eval(sys.argv[1], {"d": d})
if r is None:
    pass
elif isinstance(r, (list, tuple)):
    for x in r:
        print("\t".join(map(str, x)) if isinstance(x, (list, tuple)) else x)
else:
    print(r)
' "$1"
}
# json_pick <python-expression over d>: read JSON on stdin, print the expression's value as JSON.
json_pick() {
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(eval(sys.argv[1], {"d": d})))' "$1"
}
# launch_spec <render-instance|render-lt|check-instance|check-lt> [args]: scripts/lib/launch_spec.py
# with this run's tag arguments (IMDSv2 hop limit 1, enclaves on, both tags on instance and volume).
launch_spec() {
  local cmd="$1"; shift
  python3 "$SAMPLE_DIR/scripts/lib/launch_spec.py" "$cmd" "$@" \
    --owner-key "$TAGS_OWNER_KEY" --owner-value "$TAGS_OWNER_VALUE" --run-key "$TAGS_RUN_KEY" --run-id "$RUN_ID" \
    ${EXTRA_TAG_KEY:+--extra-key "$EXTRA_TAG_KEY" --extra-value "$EXTRA_TAG_VALUE"}
}
# --- The cluster kubectl talks to ----------------------------------------------------------------
# Every kubectl call goes through kc, which always passes --context "$KUBE_CONTEXT". KUBE_CONTEXT
# is required: there is no fallback to the kubeconfig's current context, which another session on
# a shared machine can change, and nothing here runs `kubectl config use-context`.
kc() {
  [ -n "${KUBE_CONTEXT:-}" ] || { printf 'FATAL: KUBE_CONTEXT is not set; set it to the kubectl context of cluster %s\n' "$CLUSTER_NAME" >&2; return 2; }
  kubectl --context "$KUBE_CONTEXT" "$@"
}
# require_kube_context: stop unless KUBE_CONTEXT is set, readable, and its cluster's server URL is
# the API endpoint `aws eks describe-cluster` reports for CLUSTER_NAME. Called before anything
# reads or changes the cluster, so the kubectl side and the AWS side are the same cluster.
require_kube_context() {
  local err server endpoint s e msg
  [ -n "${KUBE_CONTEXT:-}" ] || die "KUBE_CONTEXT is not set. Set it to the kubectl context of cluster $CLUSTER_NAME (see 'kubectl config get-contexts'); this sample never falls back to the current context and never runs 'kubectl config use-context'."
  err=$(mktemp)
  if ! server=$(kubectl --context "$KUBE_CONTEXT" config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>"$err"); then
    msg=$(head -n 2 "$err"); rm -f "$err"
    die "could not read kube context '$KUBE_CONTEXT' (refusing to guess which cluster it is): $msg"
  fi
  if [ -z "$server" ]; then rm -f "$err"; die "kube context '$KUBE_CONTEXT' names no cluster server; refusing to guess which cluster it is"; fi
  if ! endpoint=$(aws eks describe-cluster --region "$AWS_REGION" --name "$CLUSTER_NAME" --output json 2>"$err" | json_get 'd["cluster"]["endpoint"]') || [ -z "$endpoint" ]; then
    msg=$(head -n 2 "$err"); rm -f "$err"
    die "could not read the API endpoint of cluster $CLUSTER_NAME (describe-cluster failed), so kube context '$KUBE_CONTEXT' cannot be checked: $msg"
  fi
  rm -f "$err"
  # Compare scheme, host and port; case and a trailing slash or an explicit :443 do not matter.
  s=$(printf '%s' "$server" | tr 'A-Z' 'a-z' | sed -e 's#/*$##' -e 's#^\(https://[^/]*\):443$#\1#')
  e=$(printf '%s' "$endpoint" | tr 'A-Z' 'a-z' | sed -e 's#/*$##' -e 's#^\(https://[^/]*\):443$#\1#')
  [ "$s" = "$e" ] || die "kube context '$KUBE_CONTEXT' points at $server, but cluster $CLUSTER_NAME's API endpoint is $endpoint; refusing to act on a different cluster than the AWS calls use"
  log "kube context $KUBE_CONTEXT is cluster $CLUSTER_NAME ($endpoint)"
}

# arm_staging_revoke <bucket> <file-name>...: from now until disarm_staging_revoke, any exit of
# the calling script (a failed step, die, Ctrl-C) first runs `00b-stage-bucket.sh revoke` for
# these objects, so a failure between staging and the normal revocation never leaves the staged
# files or the build role's read in place. The script's own exit status is kept.
arm_staging_revoke() {
  STAGING_GUARD_ARGS=("$@")
  trap '__staging_rc=$?; __run_staging_revoke; exit $__staging_rc' EXIT
  trap 'exit 130' INT TERM
}
__run_staging_revoke() {
  [ "${#STAGING_GUARD_ARGS[@]}" -gt 0 ] || return 0
  warn "stopping before the staging revocation; revoking the staged objects and the build role's read now"
  bash "$SAMPLE_DIR/scripts/00b-stage-bucket.sh" revoke "${STAGING_GUARD_ARGS[@]}" \
    || warn "the staging revocation did not complete; see $RUN_STATE_DIR/stage-residue.txt, then run ./clean.sh --dry-run"
  STAGING_GUARD_ARGS=()
}
disarm_staging_revoke() { STAGING_GUARD_ARGS=(); trap - EXIT INT TERM; }

# aws_err_is <file> <code>...: 0 when the AWS CLI error text in <file> names one of the codes.
aws_err_is() {
  local f="$1" c; shift
  for c in "$@"; do grep -q -- "($c)" "$f" && return 0; done
  return 1
}

# lock_field <id> <field> : print the named field's value for the block whose id= line
# matches <id>, from LOCK_FILE. Multi-line fields (verify=) return only the first line;
# callers that need the fetch/verify note read the file directly. Returns 1 and prints
# nothing when the id or field is not found, so callers can fail closed rather than build
# with an empty pin.
lock_field() { # lock_field <id> <field>
  lock_check || return 2
  local val
  val="$(awk -F= -v id="$1" -v field="$2" -v arch="$NODE_ARCH" '
    function flush() { if (bid == id && (barch == "all" || barch == arch) && bval != "") val = bval; bid = ""; barch = ""; bval = "" }
    { sub(/\r$/, "") }   # one trailing CR, as the Python parsers strip
    /^$/ { flush(); next }
    $1 == "id" { bid = substr($0, 4) }
    bid == "" { next }   # a key before the id= of its block is read by no parser
    $1 == "arch" { barch = substr($0, 6) }
    $1 == field { bval = substr($0, length(field) + 2) }
    END { flush(); print val }
  ' < "$LOCK_FILE")"
  [[ -n "$val" ]] || return 1
  printf '%s\n' "$val"
}

# lock_ids_where <field> <value> : print, in file order, the id of every LOCK_FILE block for NODE_ARCH
# (arch=all or arch=NODE_ARCH) whose <field> line is exactly <field>=<value> (for example
# `lock_ids_where kind signed-archive`).
lock_ids_where() { # lock_ids_where <field> <value>
  lock_check || return 2
  awk -F= -v f="$1" -v want="$2" -v arch="$NODE_ARCH" '
    function flush() { if (bid != "" && hit && (barch == "all" || barch == arch)) print bid; bid = ""; barch = ""; hit = 0 }
    { sub(/\r$/, "") }   # one trailing CR, as the Python parsers strip
    /^$/ { flush(); next }
    $1 == "id" { bid = substr($0, 4) }
    bid == "" { next }
    $1 == "arch" { barch = substr($0, 6) }
    index($0, f "=") == 1 && substr($0, length(f) + 2) == want { hit = 1 }
    END { flush() }
  ' < "$LOCK_FILE"
}

# lock_check: stop unless every block of LOCK_FILE names its architecture (arch=amd64, arm64 or all,
# never missing) and no id is read twice for NODE_ARCH. A block without arch= would otherwise be
# read for both architectures, so a malformed lock could hand arm64 the x86_64 runtime.
lock_check() {
  [[ -f "$LOCK_FILE" && -s "$LOCK_FILE" ]] || { echo "sources.lock is missing or empty: $LOCK_FILE" >&2; return 1; }
  # Bytes first, as in the other three readers: a NUL (bash would drop it from a value) or text that is
  # not valid UTF-8 is refused before any line is read.
  [ "$(LC_ALL=C tr -d '\0' < "$LOCK_FILE" | wc -c)" = "$(wc -c < "$LOCK_FILE")" ] \
    || { echo "sources.lock holds a NUL byte" >&2; return 1; }
  # Strict UTF-8 is Python's decoder, the one the two Python readers use (iconv accepts code points above
  # U+10FFFF and 5-byte forms); no python3 is a refusal, not a pass.
  command -v python3 > /dev/null 2>&1 || { echo "python3 is required to check sources.lock as UTF-8" >&2; return 1; }
  local __u8=0
  python3 -c 'import sys
try:
    open(sys.argv[1], "rb").read().decode("utf-8")
except UnicodeDecodeError:
    sys.exit(3)' "$LOCK_FILE" > /dev/null 2>&1 || __u8=$?
  case "$__u8" in
    0) ;;
    3) echo "sources.lock is not valid UTF-8" >&2; return 1 ;;
    *) echo "python3 could not check sources.lock as UTF-8 (exit $__u8)" >&2; return 1 ;;
  esac
  awk -F= -v arch="$NODE_ARCH" '
    function flush() {
      if (bid == "") { delete keys; return }
      if (barch != "all" && barch != "amd64" && barch != "arm64") { printf "sources.lock block id=%s has arch=%s: it must be amd64, arm64 or all\n", bid, (barch == "" ? "<missing>" : barch) > "/dev/stderr"; bad = 1 }
      else if (barch == "all" || barch == arch) { nsel++; if (seen[bid]++) { printf "sources.lock has two blocks with id=%s for %s\n", bid, arch > "/dev/stderr"; bad = 1 } }
      bid = ""; barch = ""; delete keys
    }
    { sub(/\r$/, "") }   # one trailing CR, as the Python parsers strip
    /^$/ { flush(); next }
    # A key repeated inside one block is refused: the Python parsers keep the first line and these
    # keep the last, so the stages would read different pins (or architectures) from one lock.
    # A key before the id= of its block is read by no parser. A second id= with no empty line between
    # two blocks is a repeated id=; only an exactly empty line ends a block, a whitespace-only one does not.
    $0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/ {
      if (substr($0, length($1) + 2) == "") { printf "sources.lock has an empty value: %s=\n", $1 > "/dev/stderr"; bad = 1 }
      if ($1 != "id" && bid == "") next
      if ($1 in keys) { printf "sources.lock block id=%s repeats %s=\n", bid, $1 > "/dev/stderr"; bad = 1 }
      keys[$1] = 1
    }
    $1 == "id" { bid = substr($0, 4) }
    bid == "" { next }
    $1 == "arch" { barch = substr($0, 6) }
    END { flush(); if (!nsel && !bad) { printf "sources.lock has no block for %s\n", arch > "/dev/stderr"; bad = 1 } exit bad }
  ' < "$LOCK_FILE"
}
# The lock is checked where it is read, not when this file is sourced: clean.sh sources this file and
# never reads the lock, so a malformed lock must not stop a clean up. lock_field and lock_ids_where
# check it on every call (and return 2 without output); a script that reads the lock any other way, or
# that swallows a lookup failure with `|| continue`, calls lock_require first.
lock_require() { lock_check || die "$LOCK_FILE is malformed (see above)"; }

# verify_sha256 <file> <expected-sha256> : fail closed on any mismatch. No override flag:
# a changed artifact aborts rather than silently entering the build.
verify_sha256() {
  local file="$1" expected="$2" actual
  [[ -s "$file" ]] || die "missing or empty file: $file"
  actual="$(sha256sum "$file" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    die "SHA-256 mismatch for $file
  expected: $expected
  actual:   $actual
This artifact does not match packages/sources.lock. Do not use it. Either the download is
corrupt (re-fetch) or the upstream artifact changed (re-pin deliberately in
packages/sources.lock and packages/SOURCES.txt together). There is no override flag."
  fi
  log "verified sha256 $file"
}
