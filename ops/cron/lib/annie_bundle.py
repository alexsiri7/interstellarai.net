#!/usr/bin/env python3
"""Write an Annie game bundle (the JSON of GET /api/projects/<id>/game/export) into a game repo.

Usage: annie_bundle.py <bundle.json> <repo-dir>

The repo says where each part of the bundle lives in its `.annie-bundle` file, one
`<bundle-prefix> <repo-path>` pair per line (`#` comments allowed), for example:

    content/            frontend/src/content/
    assets/models.json  frontend/src/assets/models.json

A bundle file goes to the first prefix it starts with, the prefix swapped for the repo path.
Files no prefix matches (manifest.json, for a game built into its engine) are not written.
Paths are checked: nothing is written outside the repo. Prints one line per written file.
"""

import json
import os
import sys


def load_map(repo):
    path = os.path.join(repo, ".annie-bundle")
    pairs = []
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) != 2:
                raise SystemExit(f".annie-bundle: expected '<bundle-prefix> <repo-path>', got: {raw.rstrip()}")
            pairs.append((parts[0], parts[1]))
    if not pairs:
        raise SystemExit(".annie-bundle: no mappings")
    return pairs


def target(pairs, bundle_path):
    for prefix, dest in pairs:
        if bundle_path == prefix or (prefix.endswith("/") and bundle_path.startswith(prefix)):
            return dest + bundle_path[len(prefix):]
    return None


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    bundle_file, repo = sys.argv[1], os.path.realpath(sys.argv[2])
    with open(bundle_file, encoding="utf-8") as f:
        bundle = json.load(f)
    files = bundle.get("files")
    if not isinstance(files, list) or not files:
        raise SystemExit("bundle has no files")
    pairs = load_map(repo)
    for entry in files:
        path, content = entry.get("path"), entry.get("content")
        if entry.get("encoding", "utf8") != "utf8" or not isinstance(path, str) or not isinstance(content, str):
            raise SystemExit(f"bundle file not understood: {str(path)[:80]}")
        rel = target(pairs, path)
        if rel is None:
            continue
        dest = os.path.realpath(os.path.join(repo, rel))
        if not dest.startswith(repo + os.sep) or os.path.relpath(dest, repo).split(os.sep)[0] == ".git":
            raise SystemExit(f"bundle path escapes the repo: {path}")
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "w", encoding="utf-8") as out:
            out.write(content)
        print(rel)


if __name__ == "__main__":
    main()
