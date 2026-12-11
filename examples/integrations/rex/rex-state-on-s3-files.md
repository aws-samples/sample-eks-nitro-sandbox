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
TODO: output from the fresh run (touch a; ln a b; ln -s a c; mv a d)
```

## What Rex logs

`rex server run --state-dir` on that volume, a first start with one new session, then a stop and a
second start:

```text
TODO: output from the fresh run (the server's warnings and errors, and rex ls after the restart)
```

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

Every file in the state directory of the blueprint's pod: on the left while the server runs with nine
sessions, on the right in the copy saved to S3 Files when the pod stopped. Sizes in bytes; `<server>`
is the 64-character directory name, `<block>` a block ID, `<pid-id>` the server's per-process ID.

| File | While running | Saved copy | What it is |
|---|---|---|---|
| `host-id` | 37 | 37 | Created on a new state directory, with the hard link above |
| `machine-owner` | 33 | 33 | Written by Rex beside `host-id` |
| `servers/<server>/snapshot.lock` | 92 | 0 | A lock file beside `snapshot/` |
| `servers/<server>/snapshot/snapshot.db` | 40960 | 40960 | The saved sessions: Rex docs, [*Session Restore*](https://www.superlogical.com/rex/docs/features/session-restore): the server "saves its sessions in `servers/<id>/snapshot` below its state directory" |
| `servers/<server>/snapshot/snapshot.db-wal` | 45352 | not present | Beside `snapshot.db` while the server runs |
| `servers/<server>/snapshot/snapshot.db-shm` | 32768 | not present | Beside `snapshot.db` while the server runs |
| `servers/<server>/snapshot/blocks/<block>/<n>/state.json` | 77 to 251, five files | the same five | One per block (pane) |
| `terminal/<pid-id>/<uuid>.snap` | 715, 1488, 1677 | not present | Three files while the server runs |
| `terminal/resume-tried/<block>` | 65, two files | 65, four files | One file per block, named by its block ID |
| `terminal/.locks/<pid-id>`, `uploads/.locks/<pid-id>` | 0 | left out of the copy | Per-process lock files |

The blueprint adds two files of its own to the same directory, which are not Rex's: `machine-id` (33
bytes, the pod's `/etc/machine-id`) and `ssh/ssh_host_ed25519_key` with its `.pub` (387 and 85 bytes).
All of it is small: 128992 bytes for `rex/` while the server ran, and 18 files (148 KiB) restored on the
next start.

<details><summary>The listings the table comes from</summary>

While the server runs (`/data`):

```text
        33  ./machine-id
        37  ./rex/host-id
        33  ./rex/machine-owner
        92  ./rex/servers/<server>/snapshot.lock
        78  ./rex/servers/<server>/snapshot/blocks/01a26441-df19-7c72-b242-c4cd80976e02/4/state.json
        81  ./rex/servers/<server>/snapshot/blocks/01a26442-2437-76d2-9c68-d91adceb2ef4/4/state.json
        77  ./rex/servers/<server>/snapshot/blocks/01a26442-2965-72bb-b767-ee4aa319f3c8/3/state.json
       243  ./rex/servers/<server>/snapshot/blocks/01a26442-2e8e-7a78-9c08-5a83d72fbd4c/5/state.json
       251  ./rex/servers/<server>/snapshot/blocks/01a26442-33c0-776d-bdd6-76c16d826d48/5/state.json
     40960  ./rex/servers/<server>/snapshot/snapshot.db
     32768  ./rex/servers/<server>/snapshot/snapshot.db-shm
     45352  ./rex/servers/<server>/snapshot/snapshot.db-wal
         0  ./rex/terminal/.locks/98-cd62f19b35582d45
       715  ./rex/terminal/98-cd62f19b35582d45/0831a1e0-6c3a-4522-9597-d118ad5cb57c.snap
      1488  ./rex/terminal/98-cd62f19b35582d45/4aa3ae64-9676-4e28-bde0-5a816610403c.snap
      1677  ./rex/terminal/98-cd62f19b35582d45/925864cd-0150-4048-83e7-8525870ce40f.snap
        65  ./rex/terminal/resume-tried/01a26442-2e8e-7a78-9c08-5a83d72fbd4c
        65  ./rex/terminal/resume-tried/01a26442-33c0-776d-bdd6-76c16d826d48
         0  ./rex/uploads/.locks/98-cd62f19b35582d45
       387  ./ssh/ssh_host_ed25519_key
        85  ./ssh/ssh_host_ed25519_key.pub
128992	/data/rex
```

The copy saved on S3 Files after the stop (`/workspace/.rex-data`):

```text
        33  ./machine-id
        37  ./rex/host-id
        33  ./rex/machine-owner
         0  ./rex/servers/<server>/snapshot.lock
        78  ./rex/servers/<server>/snapshot/blocks/01a26441-df19-7c72-b242-c4cd80976e02/4/state.json
        81  ./rex/servers/<server>/snapshot/blocks/01a26442-2437-76d2-9c68-d91adceb2ef4/4/state.json
        77  ./rex/servers/<server>/snapshot/blocks/01a26442-2965-72bb-b767-ee4aa319f3c8/3/state.json
       243  ./rex/servers/<server>/snapshot/blocks/01a26442-2e8e-7a78-9c08-5a83d72fbd4c/4/state.json
       251  ./rex/servers/<server>/snapshot/blocks/01a26442-33c0-776d-bdd6-76c16d826d48/4/state.json
     40960  ./rex/servers/<server>/snapshot/snapshot.db
        65  ./rex/terminal/resume-tried/01a26441-df19-7c72-b242-c4cd80976e02
        65  ./rex/terminal/resume-tried/01a26442-2437-76d2-9c68-d91adceb2ef4
        65  ./rex/terminal/resume-tried/01a26442-2e8e-7a78-9c08-5a83d72fbd4c
        65  ./rex/terminal/resume-tried/01a26442-33c0-776d-bdd6-76c16d826d48
       387  ./ssh/ssh_host_ed25519_key
        85  ./ssh/ssh_host_ed25519_key.pub
```

</details>

## The workaround

The blueprint keeps the live state directory on a local `emptyDir` and the persistent copy on S3 Files:

1. **Before Rex starts**, the pod's entrypoint copies the saved state from S3 Files into the `emptyDir`.
   On the first start there is nothing to copy, Rex creates `host-id` on local disk, and the hard link
   succeeds.
2. **On SIGTERM**, the entrypoint stops Rex, waits while it saves its sessions, then copies the state
   directory to S3 Files: into a new directory first, then swapped into place, without hard links and
   without the per-process `.locks` directories.

A first start, then a start after a stop, from the pod's log:

```text
[rex-pod 08:38:38] no saved state in /workspace/.rex-data: first start
[rex-pod 08:38:38] machine-id 59ee30d58a4644b59eff32eab4d612c2, host key SHA256:aNOVxiSDy1I2eRy+L0Hwz0OmGymuPclU3Y8JyBvEfIU
[rex-pod 08:38:40] sshd listening on 2222
[rex-pod 08:38:40] Rex server started (pid 96), 2058 ms after the pod started
```

```text
[rex-pod 08:56:56] restored 18 files (148 KiB) from /workspace/.rex-data
[rex-pod 08:56:56] machine-id 59ee30d58a4644b59eff32eab4d612c2, host key SHA256:aNOVxiSDy1I2eRy+L0Hwz0OmGymuPclU3Y8JyBvEfIU
[rex-pod 08:56:58] sshd listening on 2222
[rex-pod 08:56:58] Rex server started (pid 103), 2774 ms after the pod started
2026/12/11 08:56:58 INFO  restored saved sessions command="rex server run" component=persist sessions=9 skipped_sessions=0 skipped_blocks=0 kept_blocks=0 from_build=1.0.1 clean_shutdown=true
```

The machine ID and SSH host key are the same, and Rex restored all nine sessions after a clean
shutdown.

**What it costs.** A pod that stops without SIGTERM (node failure, out of memory, a forced delete) keeps
the state from its last graceful stop, so it loses the sessions, panes and history changed since its
start. The files in the workspace itself are written to S3 Files directly and are not affected.

## The change that would remove the need

TODO: output from the fresh run (Rex with a `host-id` made on local disk first, then the rest of the
state directory on S3 Files), which shows whether `host-id` is the only thing in the way.

Either of these would let `host-id` be created on S3 Files:

- When `link()` for `host-id` fails, fall back to `rename()` of the temporary file, or to an exclusive
  create (`O_CREAT|O_EXCL`) of `host-id`.
- Log the error at startup, so that a server that cannot create `host-id` says so instead of running
  without saving its sessions.
