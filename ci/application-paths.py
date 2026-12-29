#!/usr/bin/env python3
"""Print the repo directory every Argo CD Application deploys from, one per line:
"<path><TAB><application name><TAB><destination namespace>" (path normalised: ./apps/x becomes apps/x).

Usage:  python3 ci/application-paths.py <repo root>      (called by ci/validate.sh, read-only)

Reads every YAML file in bootstrap/ and clusters/ with a YAML parser, so block style and inline
style ({path: ...}) are both seen. Only sources that point at this repo count (same repoURL as
bootstrap/root.yaml); a Helm chart pulled from elsewhere has no directory here.
Exit 0 with at least one line, exit 1 with a message on stderr when a file cannot be read, an
Application has no source in this repo, a path is absolute, or holds anything but letters, digits, . _ - and /,
or no Application is found at all.
"""
import pathlib
import posixpath
import re
import sys

import yaml


def main() -> int:
    root = pathlib.Path(sys.argv[1])
    apps = []
    for directory in ("bootstrap", "clusters"):
        for file in sorted((root / directory).rglob("*.y*ml")):
            for doc in yaml.safe_load_all(file.read_text()):
                if isinstance(doc, dict) and doc.get("kind") == "Application":
                    apps.append((file, doc))
    if not apps:
        print("no Application found in bootstrap/ and clusters/", file=sys.stderr)
        return 1
    this_repo = next(
        (doc["spec"]["source"]["repoURL"] for file, doc in apps if file.parent.name == "bootstrap"), None)
    if not this_repo:
        print("bootstrap/ has no Application with spec.source.repoURL", file=sys.stderr)
        return 1
    failed = False
    for file, doc in apps:
        name = doc.get("metadata", {}).get("name", "?")
        spec = doc.get("spec") or {}
        sources = ([spec["source"]] if "source" in spec else []) + list(spec.get("sources") or [])
        paths = [s["path"] for s in sources if s.get("repoURL") == this_repo and s.get("path")]
        if not paths:
            print(f"{file.relative_to(root)}: Application {name} has no source path in {this_repo}", file=sys.stderr)
            failed = True
        for path in paths:
            if not re.fullmatch(r"[A-Za-z0-9._/-]+", path) or ".." in path or posixpath.isabs(path):
                print(f"{file.relative_to(root)}: Application {name} has an unusable path {path!r}", file=sys.stderr)
                failed = True
                continue
            namespace = (spec.get("destination") or {}).get("namespace") or "-"
            print(f"{posixpath.normpath(path)}\t{name}\t{namespace}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
