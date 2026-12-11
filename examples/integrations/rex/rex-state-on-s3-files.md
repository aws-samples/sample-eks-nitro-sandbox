# Rex state on a file system without hard links

This page describes one behaviour of the Rex server that matters when its state directory is on a
network file system that does not support hard links, such as
[Amazon S3 Files](https://docs.aws.amazon.com/AmazonS3/latest/userguide/s3-files.html). It is written to
stand on its own, for the Rex team and for anyone who runs Rex in a container whose persistent storage
is such a file system. The [Rex terminal server in a Nitro sandbox](README.md) blueprint uses the
workaround described below.

## Summary

- **Version:** Rex 1.0.1 (stable, commit `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0`), `linux/amd64`.
- **What happens:** with `--state-dir` on S3 Files, the server cannot create `host-id`, and a restart
  brings back none of the sessions.
- **Why:** on a new state directory Rex writes `host-id` to a temporary file and then hard-links it into
  place. S3 Files refuses that `linkat`. It was the only hard link in the traced runs (a first start
  and a restart, below).
- **Possible change in Rex:** when the hard link fails, fall back to `rename` of the temporary file, or
  to an exclusive create of `host-id`.

## The file system

S3 Files supports `rename` and symbolic links, and refuses hard links. From a pod with the S3 Files
volume mounted at `/workspace`:

```text
$ touch a
exit 0
$ ln a b
ln: failed to create hard link to 'a': Too many links
exit 1
$ ln -s a c
exit 0
$ mv a d
exit 0
$ ls -l
total 8
lrwxrwxrwx. 1 rex1 rex1 1 Dec 11  2026 c -> a
-rw-r--r--. 1 rex1 rex1 0 Dec 11  2026 d
```

## What Rex logs

`rex server run --state-dir` on that volume, a first start with one new session, then a stop and a
second start (`<server>` stands for the 64-character directory name):

```text
== Rex with --state-dir on S3 Files: first start, one session, stop
$ rex server run --state-dir /workspace/t-rexstate
LABEL   ID
keepme  8b93bc
-- server log (warnings and errors)
2026/12/11 11:12:56 WARN  continuing without host identity command="rex server run" err="publishing host identity: link /workspace/t-rexstate/host-id-2274549965.tmp /workspace/t-rexstate/host-id: too many links"
2026/12/11 11:12:56 WARN  not saving sessions: opening the saved sessions failed command="rex server run" dir=/workspace/t-rexstate/servers/<server>/snapshot err="snapshot: Options.HostID is empty"
2026/12/11 11:12:56 WARN  continuing without host identity command="rex server run" err="publishing host identity: link /workspace/t-rexstate/host-id-3199197112.tmp /workspace/t-rexstate/host-id: too many links"
== second start on the same state directory
LABEL  ID
-- server log (warnings and errors)
2026/12/11 11:12:56 WARN  continuing without host identity command="rex server run" err="publishing host identity: link /workspace/t-rexstate/host-id-3406418487.tmp /workspace/t-rexstate/host-id: too many links"
2026/12/11 11:12:56 WARN  not saving sessions: opening the saved sessions failed command="rex server run" dir=/workspace/t-rexstate/servers/<server>/snapshot err="snapshot: Options.HostID is empty"
2026/12/11 11:12:56 WARN  continuing without host identity command="rex server run" err="publishing host identity: link /workspace/t-rexstate/host-id-1452304104.tmp /workspace/t-rexstate/host-id: too many links"
== state directory on S3 Files
         0  ./terminal/.locks/2891-ef08652239b3e298
         0  ./uploads/.locks/2891-ef08652239b3e298
```

The link fails with `too many links`, the server goes on without a host identity, and it logs that
it is not saving sessions. After the restart `rex ls` lists no session, and the state directory
holds only two empty lock files.

## Reproduce it

On any mount where `link()` fails, such as S3 Files, as an ordinary user:

```bash
export REX_RUNTIME_DIR=/tmp/rex-run REX_AUTOSTART=0
mkdir -p "$REX_RUNTIME_DIR" && chmod 700 "$REX_RUNTIME_DIR"
rex server run --state-dir /mnt/s3files/rex-state &   # a new, empty state directory on that mount
rex new keepme
rex ls
kill -TERM %1; wait
rex server run --state-dir /mnt/s3files/rex-state &   # the same state directory
rex ls                                                # keepme is not listed
```

The same steps with a state directory on local disk list `keepme` after the restart.

## The trace

Every call that creates a link or renames a file in the state directory, traced with `strace -f -e
trace=link,linkat,symlink,symlinkat,rename,renameat,renameat2` across two runs of the server on a local
file system: a first start on an empty state directory (new session, split, stop), then a restart that
restores the session (new session, stop).

```text
--- first start: hard links (link/linkat)
      1 linkat(AT_FDCWD, "host-id-371208748.tmp", AT_FDCWD, "host-id", 0) = 0
--- first start: renames (count by target basename)
      1 runtime.json
      2 t<id>
--- restart: hard links (link/linkat)
--- restart: renames (count by target basename)
      1 runtime.json
      3 t<id>
```

- One `linkat`, on the first start only: `host-id-<n>.tmp` to `host-id`.
- No hard link on the restart, which reads the existing `host-id`.
- The other calls the trace shows are renames, which S3 Files supports.
- The symbolic links Rex creates (`symlinkat`) are in the runtime directory (`REX_RUNTIME_DIR`), not in
  the state directory.

## The state directory

Every file in the state directory of the blueprint's pod: on the left while the server runs with five
sessions, on the right the copy on S3 Files that the pod saved at its last stop and restored at this
start. Sizes in bytes; `<server>` is the 64-character directory name, `<block>` a block ID,
`<pid-id>` the server's per-process ID.

| File | While running | Saved copy | What it is |
|---|---|---|---|
| `host-id` | 37 | 37 | Created on a new state directory, with the hard link above |
| `machine-owner` | 33 | 33 | Written by Rex beside `host-id` |
| `servers/<server>/snapshot.lock` | 93 | 0 | A lock file beside `snapshot/` |
| `servers/<server>/snapshot/snapshot.db` | 45056 | 45056 | The saved sessions: Rex docs, [*Session Restore*](https://www.superlogical.com/rex/docs/features/session-restore): the server "saves its sessions in `servers/<id>/snapshot` below its state directory" |
| `servers/<server>/snapshot/snapshot.db-wal` | 70072 | not present | Beside `snapshot.db` while the server runs |
| `servers/<server>/snapshot/snapshot.db-shm` | 32768 | not present | Beside `snapshot.db` while the server runs |
| `servers/<server>/snapshot/blocks/<block>/<n>/state.json` | 78 to 301, five files | 78 to 301, the same five blocks | One per block (pane) |
| `terminal/<pid-id>/<uuid>.snap` | 715 to 1669, five files | not present | Present while the server runs |
| `terminal/resume-tried/<block>` | 65, ten files | 65, seven files | One file per block, named by its block ID |
| `terminal/.locks/<pid-id>`, `uploads/.locks/<pid-id>` | 0 | left out of the copy | Per-process lock files |

The blueprint adds two files of its own to the same directory, which are not Rex's: `machine-id` (33
bytes, the pod's `/etc/machine-id`) and `ssh/ssh_host_ed25519_key` with its `.pub` (387 and 85 bytes).
All of it is small: 169325 bytes for `rex/` while the server ran, and 19 files (140 KiB) restored at
the start.

<details><summary>The listings the table comes from</summary>

While the server runs (`/data`):

```text
        33  ./machine-id
        37  ./rex/host-id
        33  ./rex/machine-owner
        93  ./rex/servers/<server>/snapshot.lock
        78  ./rex/servers/<server>/snapshot/blocks/01a264a9-27d8-74d3-abc7-a52a3a6d0268/5/state.json
       301  ./rex/servers/<server>/snapshot/blocks/01a264c8-b0fb-7967-ade2-81216755bea2/4/state.json
       233  ./rex/servers/<server>/snapshot/blocks/01a264c8-b63d-7957-97ac-e57b53f4984b/4/state.json
       241  ./rex/servers/<server>/snapshot/blocks/01a264c8-bb84-714c-975b-216aef0acd0c/3/state.json
       249  ./rex/servers/<server>/snapshot/blocks/01a264c8-c0aa-78f5-9500-788bc8b3bd6e/3/state.json
     45056  ./rex/servers/<server>/snapshot/snapshot.db
     32768  ./rex/servers/<server>/snapshot/snapshot.db-shm
     70072  ./rex/servers/<server>/snapshot/snapshot.db-wal
         0  ./rex/terminal/.locks/100-f1448f46483005f0
      1382  ./rex/terminal/100-f1448f46483005f0/6354f0ce-1369-41ed-94c9-5bc39b2a1a8c.snap
      1486  ./rex/terminal/100-f1448f46483005f0/7cfa59de-5e8f-4893-b747-150b36bda91b.snap
      1304  ./rex/terminal/100-f1448f46483005f0/96a9cc80-38a3-48f9-8876-6287c77e7242.snap
      1669  ./rex/terminal/100-f1448f46483005f0/a62d56fb-ecbb-4bee-be29-32d9878c9906.snap
       715  ./rex/terminal/100-f1448f46483005f0/d71dda44-2908-4931-a3c5-2eb07c5ebdfc.snap
        65  ./rex/terminal/resume-tried/01a264a9-8659-7376-9ac6-c766d13037ee
        65  ./rex/terminal/resume-tried/01a264a9-91e1-76b3-9c2d-8b452221c97c
        65  ./rex/terminal/resume-tried/01a264a9-97b2-77f0-9b89-97b1ad575b6d
        65  ./rex/terminal/resume-tried/01a264ad-84e9-7a89-b76d-b63689f26f5e
        65  ./rex/terminal/resume-tried/01a264ad-8f25-7095-a918-69518f458c6e
        65  ./rex/terminal/resume-tried/01a264ad-9442-7ee6-9f83-6c6f296ca583
        65  ./rex/terminal/resume-tried/01a264c8-b0fb-7967-ade2-81216755bea2
        65  ./rex/terminal/resume-tried/01a264c8-b63d-7957-97ac-e57b53f4984b
        65  ./rex/terminal/resume-tried/01a264c8-bb84-714c-975b-216aef0acd0c
        65  ./rex/terminal/resume-tried/01a264c8-c0aa-78f5-9500-788bc8b3bd6e
         0  ./rex/uploads/.locks/100-f1448f46483005f0
       387  ./ssh/ssh_host_ed25519_key
        85  ./ssh/ssh_host_ed25519_key.pub
169325	/data/rex
```

The copy on S3 Files (`/workspace/.rex-data`):

```text
        33  ./machine-id
        37  ./rex/host-id
        33  ./rex/machine-owner
         0  ./rex/servers/<server>/snapshot.lock
        78  ./rex/servers/<server>/snapshot/blocks/01a264a9-27d8-74d3-abc7-a52a3a6d0268/5/state.json
       301  ./rex/servers/<server>/snapshot/blocks/01a264c8-b0fb-7967-ade2-81216755bea2/3/state.json
       233  ./rex/servers/<server>/snapshot/blocks/01a264c8-b63d-7957-97ac-e57b53f4984b/3/state.json
       242  ./rex/servers/<server>/snapshot/blocks/01a264c8-bb84-714c-975b-216aef0acd0c/2/state.json
       249  ./rex/servers/<server>/snapshot/blocks/01a264c8-c0aa-78f5-9500-788bc8b3bd6e/2/state.json
     45056  ./rex/servers/<server>/snapshot/snapshot.db
        65  ./rex/terminal/resume-tried/01a264a9-27d8-74d3-abc7-a52a3a6d0268
        65  ./rex/terminal/resume-tried/01a264a9-8659-7376-9ac6-c766d13037ee
        65  ./rex/terminal/resume-tried/01a264a9-91e1-76b3-9c2d-8b452221c97c
        65  ./rex/terminal/resume-tried/01a264a9-97b2-77f0-9b89-97b1ad575b6d
        65  ./rex/terminal/resume-tried/01a264ad-84e9-7a89-b76d-b63689f26f5e
        65  ./rex/terminal/resume-tried/01a264ad-8f25-7095-a918-69518f458c6e
        65  ./rex/terminal/resume-tried/01a264ad-9442-7ee6-9f83-6c6f296ca583
       387  ./ssh/ssh_host_ed25519_key
        85  ./ssh/ssh_host_ed25519_key.pub
```

</details>

## The workaround

The blueprint keeps the live state directory on a local `emptyDir` and the persistent copy on S3 Files:

1. **Before Rex starts**, the pod's entrypoint copies each entry of the saved state from S3 Files into
   the `emptyDir`, and the pod stops if the copy fails, so a server never starts on part of the
   state. On the first start there is nothing to copy, Rex creates `host-id` on local disk, and the
   hard link succeeds.
2. **On SIGTERM**, the entrypoint stops Rex, waits while it saves its sessions, then copies the state
   directory to S3 Files: into a new directory first, then swapped into place, without hard links and
   without the per-process `.locks` directories.

A first start, then a start after a stop, from the pod's log:

```text
[rex-pod 10:31:26] no saved state in /workspace/.rex-data: first start
[rex-pod 10:31:26] machine-id 456adc0c41214be5816d35bb0eb153e0, host key SHA256:Xxmw2aYcVHVgkrPSFGXiA4ugjsaIWT4/wJb3MNDqLgE
[rex-pod 10:31:28] sshd listening on 2222
[rex-pod 10:31:28] Rex server started (pid 97), 2080 ms after the pod started
```

```text
[rex-pod 11:09:45] restored 19 files (140 KiB) from /workspace/.rex-data
[rex-pod 11:09:45] machine-id 456adc0c41214be5816d35bb0eb153e0, host key SHA256:Xxmw2aYcVHVgkrPSFGXiA4ugjsaIWT4/wJb3MNDqLgE
[rex-pod 11:09:46] sshd listening on 2222
[rex-pod 11:09:46] Rex server started (pid 100), 2437 ms after the pod started
2026/12/11 11:09:46 INFO  restored saved sessions command="rex server run" component=persist sessions=5 skipped_sessions=0 skipped_blocks=0 kept_blocks=0 from_build=1.0.1 clean_shutdown=true
```

The machine ID and SSH host key are the same, and Rex restored all five sessions after a clean
shutdown.

**What it costs.** A pod that stops without SIGTERM (node failure, out of memory, a forced delete) keeps
the state from its last graceful stop, so it loses the sessions, panes and history changed since its
start. The files in the workspace itself are written to S3 Files directly and are not affected.

## The change that would remove the need

With `host-id` made on local disk first and copied into a new state directory on S3 Files, the rest
works there: the server saves its session, and a restart brings it back.

```text
$ cp <local state dir>/host-id /workspace/t-rexstate2/ && rex server run --state-dir /workspace/t-rexstate2
LABEL    ID
keepme2  0e0c9e
-- server log (warnings and errors)
-- after a restart:
LABEL    ID
keepme2  0e0c9e
-- server log (warnings, errors, restore)
2026/12/11 11:13:01 INFO  restored saved sessions command="rex server run" component=persist sessions=1 skipped_sessions=0 skipped_blocks=0 kept_blocks=0 from_build=1.0.1 clean_shutdown=true
2026/12/11 11:13:01 INFO  starting restored blocks command="rex server run" component=persist blocks=1 workers=8
2026/12/11 11:13:01 INFO  stopped starting restored blocks, which the next start restores command="rex server run" component=persist err="context canceled"
== state directory on S3 Files, second try
        37  ./host-id
         0  ./servers/<server>/snapshot.lock
        69  ./servers/<server>/snapshot/blocks/01a264ce-697a-77e6-b437-2b78864b5793/1/state.json
     32768  ./servers/<server>/snapshot/snapshot.db
         0  ./terminal/.locks/3031-0c963844f5d03a3c
         0  ./uploads/.locks/3031-0c963844f5d03a3c
```

The first start logged no warning or error, the restart restored the one session after a clean
shutdown, and `rex ls` listed `keepme2` again. (The last INFO line is from the server being stopped
right after the check.) So in this run `host-id` was the only thing in the way.

Either of these would let `host-id` be created on S3 Files:

- When `link()` for `host-id` fails, fall back to `rename()` of the temporary file, or to an exclusive
  create (`O_CREAT|O_EXCL`) of `host-id`.
- Log the error at startup, so that a server that cannot create `host-id` says so instead of running
  without saving its sessions.
