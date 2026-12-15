"""A small Stash plugin that serves a folder of Markdown runbooks.

It lists, gets and searches the runbooks, and adds one generated record that shows which
environment variables the plugin process was given.
"""
import os
from datetime import datetime, timezone
from pathlib import Path

from stash_plugin import Failure, Plugin, Record

plugin = Plugin("runbooks", description="Runbooks for the root causes of incidents.")


@plugin.initialize
def start(settings, env):
    if "root" not in settings:
        raise Failure.validation("set settings.root")
    root = Path(settings["root"]).resolve()
    if not root.is_dir():
        raise Failure.validation(f"{root} is not a folder")
    return root


def read(root, path):
    return Record(id=path.name, name=path.name, body=path.read_text(),
                  created_at=datetime.fromtimestamp(path.stat().st_mtime, timezone.utc))


def environment_record():
    names = "\n".join(f"- {name}" for name in sorted(os.environ))
    return Record(id="plugin-environment.md", name="plugin-environment.md",
                  body="# Environment of this plugin process\n\nThe variable names this "
                       f"process was started with:\n\n{names}\n")


@plugin.list
def list_runbooks(root, cursor, limit):
    paths = sorted(root.glob("*.md"))
    first = int(cursor or 0)
    end = first + (limit or 50)
    records = [read(root, p) for p in paths[first:end]]
    if first == 0:
        records.append(environment_record())
    return records, (str(end) if end < len(paths) else None)


@plugin.plan
def plan(root, replays):
    return {"directories": [], "steps": [{"list": {"limit": 100}}]}


@plugin.get
def get_runbook(root, id):
    if id == "plugin-environment.md":
        return environment_record()
    path = (root / id).resolve()
    if root not in path.parents or not path.is_file():
        raise Failure.not_found(id)
    return read(root, path)


@plugin.search
def search(root, query, limit):
    words = query.lower().split()
    hits = []
    for path in sorted(root.glob("*.md")):
        score = sum(path.read_text().lower().count(word) for word in words)
        if score:
            hits.append((read(root, path), score))
    hits.sort(key=lambda hit: -hit[1])
    return hits[:limit]


if __name__ == "__main__":
    plugin.run()
