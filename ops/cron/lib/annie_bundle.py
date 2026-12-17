#!/usr/bin/env python3
"""Write an Annie game bundle (the JSON of GET /api/projects/<id>/game/export) into a game repo.

Usage: annie_bundle.py <bundle.json> <repo-dir> [<models-dir>]

The repo says where each part of the bundle lives in its `.annie-bundle` file, one
`<bundle-prefix> <repo-path>` pair per line (`#` comments allowed), for example:

    content/            frontend/src/content/
    assets/models.json  frontend/src/assets/models.json

A bundle file goes to the first prefix it starts with, the prefix swapped for the repo path.
Files no prefix matches (manifest.json, for a game built into its engine) are not written.
Paths are checked: nothing is written outside the repo. Prints one line per written file.

A directory mapping (a prefix ending in `/`) is the bundle's: a file in its repo directory that
the bundle no longer has is deleted, so a character or room removed in Annie leaves the game too.
Only files of the kinds the bundle writes (its file extensions, `.json`) are deleted, so the
repo's own code beside them (an `index.ts`) stays. Prints one `deleted <path>` line per deletion.

The bundle names its models' files (`model3d.file` in its registry, assets/models.json) but does
not carry them: they stay in the repo. Given the repo directory those paths are relative to (the
game's web root), every one that is not a file there is printed as a `missing <file>` line.
"""

import json
import os
import sys

REGISTRY = "assets/models.json"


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


def inside(repo, rel):
    """The real path of repo-relative `rel`, refusing anything outside the repo or in .git."""
    dest = os.path.realpath(os.path.join(repo, rel))
    if not dest.startswith(repo + os.sep) or os.path.relpath(dest, repo).split(os.sep)[0] == ".git":
        return None
    return dest


def prune(repo, pairs, written, extensions):
    """Delete files in the mapped directories that the bundle did not write. Returns their paths."""
    deleted = []
    for prefix, dest in pairs:
        if not prefix.endswith("/"):
            continue
        root = inside(repo, dest)
        if root is None:
            raise SystemExit(f".annie-bundle: {dest} is outside the repo")
        if not os.path.isdir(root):
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d != ".git"]
            for name in filenames:
                path = os.path.join(dirpath, name)
                if os.path.splitext(name)[1] not in extensions or os.path.islink(path):
                    continue
                if os.path.realpath(path) in written:
                    continue
                os.remove(path)
                deleted.append(os.path.relpath(path, repo))
    return sorted(deleted)


def missing_models(repo, files, models_dir):
    """The model files the bundle's registry names that are not in `models_dir` of the repo."""
    registry = next((entry["content"] for entry in files if entry["path"] == REGISTRY), None)
    if registry is None:
        return []
    named = {(model.get("model3d") or {}).get("file") for model in json.loads(registry).get("models", [])}
    named.discard(None)

    def present(file):
        path = inside(repo, os.path.join(models_dir, file))
        return path is not None and os.path.isfile(path)

    return sorted(file for file in named if not present(file))


def main():
    if len(sys.argv) not in (3, 4):
        raise SystemExit(__doc__)
    bundle_file, repo = sys.argv[1], os.path.realpath(sys.argv[2])
    models_dir = sys.argv[3] if len(sys.argv) == 4 else None
    with open(bundle_file, encoding="utf-8") as f:
        bundle = json.load(f)
    files = bundle.get("files")
    if not isinstance(files, list) or not files:
        raise SystemExit("bundle has no files")
    pairs = load_map(repo)
    written, extensions = set(), set()
    for entry in files:
        path, content = entry.get("path"), entry.get("content")
        if entry.get("encoding", "utf8") != "utf8" or not isinstance(path, str) or not isinstance(content, str):
            raise SystemExit(f"bundle file not understood: {str(path)[:80]}")
        rel = target(pairs, path)
        if rel is None:
            continue
        dest = inside(repo, rel)
        if dest is None:
            raise SystemExit(f"bundle path escapes the repo: {path}")
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "w", encoding="utf-8") as out:
            out.write(content)
        written.add(dest)
        extensions.add(os.path.splitext(dest)[1])
        print(rel)
    extensions.discard("")
    for rel in prune(repo, pairs, written, extensions):
        print(f"deleted {rel}")
    if models_dir is not None:
        for file in missing_models(repo, files, models_dir):
            print(f"missing {file}")


if __name__ == "__main__":
    main()
