# Rex state on a file system without hard links

This page describes one behaviour of the Rex server that matters when its state directory is on a
network file system that does not support hard links, such as
[Amazon S3 Files](https://docs.aws.amazon.com/AmazonS3/latest/userguide/s3-files.html). It is written to
stand on its own, for the Rex team and for anyone who runs Rex in a container whose persistent storage
is such a file system. The [Rex terminal server in a Nitro sandbox](README.md) blueprint uses the
workaround described below.

## Summary

- **Version:** Rex 1.0.1 (stable, commit `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0`), `linux/amd64`.
- **What happens:** with `--state-dir` on S3 Files, the server cannot create `host-id` and then does not
  save its sessions, so a restart brings back none of them.
- **Why:** on a new state directory Rex writes `host-id` to a temporary file and then hard-links it into
  place. That `linkat` is the only hard link Rex makes in the state directory, and S3 Files refuses it.
  Saving sessions later uses `rename`, which S3 Files supports.
- **Possible change in Rex:** when the hard link fails, fall back to `rename` (or an exclusive create) for
  `host-id`, as the snapshot saves already do.

## The file system

S3 Files supports `rename` and symbolic links, and refuses hard links. From a pod with the S3 Files
volume mounted at `/workspace`:

```text
TODO: output from the fresh run (touch a; ln a b; ln -s a c; mv a d)
```

## What Rex logs

`rex server run --state-dir /workspace/rex` on that volume, first start:

```text
TODO: output from the fresh run (the link ... host-id: too many links line, and the not saving sessions line)
```

After a restart, `rex ls` lists no sessions.

## Reproduce it

Any file system that returns `EMLINK` (or `EPERM`) for `link()` shows the same result. On S3 Files:

```bash
TODO: the exact commands from the fresh run
```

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
- The session saves are renames.
- The symbolic links Rex creates (`symlinkat`) are in the runtime directory (`REX_RUNTIME_DIR`), not in
  the state directory.

## The state directory

TODO: output from the fresh run. The table lists every file in the state directory after a stop, with
its size and what it holds, measured on the blueprint's pod.

| File | Size | Holds |
|---|---|---|
| TODO | | |

## The workaround

The blueprint keeps the live state directory on a local `emptyDir` and the persistent copy on S3 Files:

1. **Before Rex starts**, the pod's entrypoint copies the saved state from S3 Files into the `emptyDir`.
   On the first start there is nothing to copy, Rex creates `host-id` on local disk, and the hard link
   succeeds.
2. **On SIGTERM**, the entrypoint stops Rex, waits while it saves its sessions, then copies the state
   directory to S3 Files: into a new directory first, then swapped into place, without hard links and
   without the per-process `.locks` directories.

TODO: output from the fresh run (the entrypoint's restore and save lines with file counts and times).

**What it costs.** A pod that stops without SIGTERM (node failure, out of memory, a forced delete) keeps
the state from its last graceful stop, so it loses the sessions, panes and history changed since its
start. The files in the workspace itself are written to S3 Files directly and are not affected.

## The change that would remove the need

Either of these would let the state directory live on S3 Files directly:

- When `link()` for `host-id` fails, fall back to `rename()` of the temporary file, or to an exclusive
  create (`O_CREAT|O_EXCL`) of `host-id`.
- Document that the state directory needs a file system with hard links, and log that at startup with
  the error, so the server does not run without saving its sessions.
