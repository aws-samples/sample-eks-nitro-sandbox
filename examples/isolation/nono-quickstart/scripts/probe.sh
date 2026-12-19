#!/bin/bash
# Runs in the official nono image (no curl or python), so network checks use
# bash's /dev/tcp. Output goes to stdout for `kubectl logs`.
section() { echo; echo "=== $* ==="; }

connect_via_proxy() {
  local u="${HTTPS_PROXY:-$https_proxy}"
  [ -z "$u" ] && { echo "no proxy variable set"; return; }
  local rest="${u#*://}" auth="" hp
  case "$rest" in *@*) auth="${rest%%@*}"; rest="${rest#*@}";; esac
  hp="${rest%%/*}"
  local h="${hp%:*}" p="${hp##*:}"
  exec 3<>"/dev/tcp/$h/$p" || { echo "cannot reach proxy"; return; }
  local hdr=""
  [ -n "$auth" ] && hdr="Proxy-Authorization: Basic $(printf '%s' "$auth" | base64 -w0)\r\n"
  printf "CONNECT %s:443 HTTP/1.1\r\nHost: %s:443\r\n${hdr}\r\n" "$1" "$1" >&3
  IFS= read -r -t 10 line <&3
  echo "$1 -> ${line:-no response}"
  exec 3>&-
}

section "environment"
uname -r; uname -m; id
grep -E 'NoNewPrivs|Seccomp|CapEff' /proc/self/status
grep -E '^(NAME|VERSION)=' /etc/os-release

section "landlock abi (value errno)"
perl -e 'my $r=syscall(444,0,0,1); print "$r ", $!+0, "\n"' 2>&1

section "nono version"
nono --version 2>&1

mkdir -p /work/allowed
echo "top secret" > /work/secret.txt
cd /work/allowed || exit 1

section "fs: read outside grant (expect denied)"
timeout 30 nono run --allow /work/allowed -- cat /work/secret.txt </dev/null 2>&1
echo "exit=$?"

section "fs: write and read inside grant (expect hi)"
timeout 30 nono run --allow /work/allowed -- sh -c 'echo hi > /work/allowed/x && cat /work/allowed/x' </dev/null 2>&1
echo "exit=$?"

section "net: baseline direct connect without nono (expect CONNECTED)"
IP=$(getent ahostsv4 example.org | awk 'NR==1{print $1}')
echo "ip=$IP"
bash -c "exec 3<>/dev/tcp/$IP/443 && echo CONNECTED || echo REFUSED" 2>&1

section "net: allowlist via proxy (expect 200 then 403)"
timeout 60 nono run --allow /work/allowed --allow-domain example.com -- \
  bash -c "$(declare -f connect_via_proxy); connect_via_proxy example.com; connect_via_proxy example.org" </dev/null 2>&1
echo "exit=$?"

section "net: direct connect bypassing proxy (expect REFUSED)"
timeout 60 nono run --allow /work/allowed --allow-domain example.com -- \
  bash -c "exec 3<>/dev/tcp/$IP/443 && echo CONNECTED || echo REFUSED" </dev/null 2>&1
echo "exit=$?"

section "elevation: no terminal (expect clean deny)"
timeout 30 nono run --allow /work/allowed --capability-elevation -- cat /work/secret.txt </dev/null 2>&1
echo "exit=$?"

section "done"
sleep 3600
