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
  place. S3 Files refuses that `linkat`. It is the only hard link Rex makes in its state directory.
- **Possible change in Rex:** when the hard link fails, fall back to `rename` of the temporary file, or
  to an exclusive create of `host-id`.

## The file system

S3 Files supports `rename` and symbolic links, and refuses hard links: on an S3 Files mount,
`ln a b` fails with `Too many links` (`EMLINK`), while `ln -s a c` and `mv a d` succeed.

## What Rex does on it

On a new state directory, Rex creates `host-id` by writing `host-id-<n>.tmp` and then calling
`linkat` to link it to `host-id`. On S3 Files that link fails. The server then goes on without a host identity, logs
`continuing without host identity` with `link ... host-id: too many links`, and logs
`not saving sessions: opening the saved sessions failed` with `snapshot: Options.HostID is empty`.
It runs and serves sessions, but saves none of them, and after a restart `rex ls` lists no session.
The state directory then holds only two empty lock files, under `terminal/.locks` and
`uploads/.locks`.

That link is the only one in the way. Across a first start on an empty state directory and a
restart that restores the sessions, Rex's link and rename calls (`link`, `linkat`, `symlink`,
`symlinkat`, `rename`, `renameat`, `renameat2`, as `strace` lists them) are:

- one `linkat`, on the first start only, from `host-id-<n>.tmp` to `host-id`;
- no hard link on the restart, which reads the existing `host-id`;
- renames otherwise, of `runtime.json` and of files named `t<id>`, which S3 Files supports;
- symbolic links (`symlinkat`) in the runtime directory (`REX_RUNTIME_DIR`) only, not in the state
  directory.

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

## The state directory

What Rex keeps in its state directory, with `<server>` for the 64-character directory name and
`<block>` for a block (pane) ID:

| File | What it is |
|---|---|
| `host-id` | The host identity, created on a new state directory with the hard link above |
| `machine-owner` | Written by Rex beside `host-id` |
| `servers/<server>/snapshot/snapshot.db` | The saved sessions. Rex's [*Session Restore*](https://www.superlogical.com/rex/docs/features/session-restore) documentation: the server "saves its sessions in `servers/<id>/snapshot` below its state directory". While the server runs, `snapshot.db-wal` and `snapshot.db-shm` are beside it. |
| `servers/<server>/snapshot.lock` | A lock file beside `snapshot/` |
| `servers/<server>/snapshot/blocks/<block>/<n>/state.json` | One per block |
| `terminal/resume-tried/<block>` | One file per block, named by its block ID |
| `terminal/<pid-id>/*.snap` | Terminal snapshots of the running server |
| `uploads/<pid-id>/<block>/<id>/<name>` | A file dropped onto a pane, one folder per drop |
| `terminal/.locks/<pid-id>`, `uploads/.locks/<pid-id>` | Per-process lock files |

It is small: a state directory with six sessions, with the blueprint's own machine ID and SSH host
key beside it, is 19 files and 140 KiB.

## The workaround

The blueprint keeps the live state directory on a local `emptyDir` and the persistent copy on S3 Files:

1. **Before Rex starts**, the pod's entrypoint copies each entry of the saved state from S3 Files into
   the `emptyDir`, and the pod stops if the copy fails, so a server never starts on part of the
   state. On the first start there is nothing to copy, Rex creates `host-id` on local disk, and the
   hard link succeeds.
2. **On SIGTERM**, the entrypoint stops Rex, waits while it saves its sessions, then copies the state
   directory to S3 Files: into a new directory first, then swapped into place, without hard links,
   without the per-process `.locks` directories, and without `uploads`, where files dropped onto a
   pane land. Those can be large, and the copy has a deadline, so they are neither saved nor
   restored.

When a new pod starts on the saved state, its log and Rex's read like this (abridged):

```text
[rex-pod 17:54:41] restored 19 files (140 KiB) from /workspace/.rex-data
[rex-pod 17:54:41] machine-id 4dd184591bbc485db612eead32bc2ef9, host key SHA256:q7+gplgGSGbCYze26GZQq9DT9JN4K1QsdRFwjKR1inU
2026/12/11 17:54:43 INFO  restored saved sessions command="rex server run" component=persist sessions=6 skipped_sessions=0 skipped_blocks=0 kept_blocks=0 from_build=1.0.1 clean_shutdown=true
```

The machine ID and SSH host key are the ones the first pod made, and Rex restores every session
after a clean shutdown.

**What it costs.** A pod that stops without SIGTERM (node failure, out of memory, a forced delete) keeps
the state from its last graceful stop, so it loses the sessions, panes and history changed since its
start. The files in the workspace itself are written to S3 Files directly and are not affected.

## The change that would remove the need

With a `host-id` made on local disk copied into a new state directory on S3 Files, the rest of Rex
works there: the first start logs no warning or error, the server saves its sessions, and a restart
restores them after a clean shutdown. `host-id` is the only thing in the way.

Either of these would let `host-id` be created on S3 Files:

- When `link()` for `host-id` fails, fall back to `rename()` of the temporary file, or to an exclusive
  create (`O_CREAT|O_EXCL`) of `host-id`.
- Log the error at startup, so that a server that cannot create `host-id` says so instead of running
  without saving its sessions.
