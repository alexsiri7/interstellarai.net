"""annie_export.py — write an Annie project's story bible as Markdown files.

Reads one JSON document on stdin (produced by story-sync.sh's read-only psql
query) and writes one file per story object, plus one per outline node, under
the output directory:

    <out>/README.md                     what this directory is
    <out>/<type>/<slug>.md              story objects (character, location, ...)
    <out>/<type>/<slug>/<NN>-<kind>.webp  a location's images, in Annie's order
    <out>/<type>/<slug>.map.json        a location's map
    <out>/<type>/<slug>.review.md       a location's open and sent snapshot annotations
    <out>/outline/<NNN>-<slug>.md       outline nodes in manuscript order

The output is deterministic: no timestamps or database ids in file names or
content, and only fields that carry story. Annie is the source of truth, so the
directory is rewritten from scratch every time, and a git diff of it is the
change.

Images live in Annie's private Cloudflare R2 bucket. Each is kept in
<image-cache> under its sha256 and downloaded only when no cached copy has that
sha256, since the export runs often. A download is a SigV4-signed GET through
R2's S3 API and needs ANNIE_R2_ACCOUNT_ID, ANNIE_R2_ACCESS_KEY_ID and
ANNIE_R2_SECRET_ACCESS_KEY in the environment. Cached images no longer exported
are deleted.

Given a <rooms-file> path, also writes it (outside <out-dir>, so it is never
mirrored into a repo) as a JSON object mapping each LOCATION story object's id
to the room id — the slug of its <out-dir>/location/<slug>.md path — this
export assigns it, for callers that need that id without reimplementing the
slug/dedup algorithm above.

Usage: python3 -I annie_export.py <out-dir> <image-cache> [<rooms-file>] < export.json
"""

import datetime
import hashlib
import hmac
import html
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

IMAGE_BUCKET = "annie-location-images"

README = """# Annie mirror (generated: do not edit)

This directory is a read-only mirror of the game's story bible in Annie, written
by ops/cron/story-sync.sh. Every sync rewrites it from scratch, so a hand edit
is lost. Change the story in Annie.

`story/CANON.md` is the curated story the game implements. The story-sync
workflow promotes only settled material from here into it. Anything tentative,
hedged or tagged `open` goes to `story/PENDING.md` instead.

A location can also carry:

- `location/<slug>/<NN>-<kind>.webp`: its images (reference, mood or sketch), in
  Annie's order. The location's Markdown file lists them with their captions.
- `location/<slug>.map.json`: its top-down map. `widthM` × `heightM` metres;
  each item has a `kind` (object, character, exit, area, note), a `label`, a
  `description`, its centre `x`, `y` and size `w`, `h` in metres from the map's
  top-left corner (y down), `rotation` in degrees clockwise, an area's `points`
  relative to its centre, and an optional `link` to a story object by `name` and
  `slug` (the path of its file here, without `.md`; `null` when the linked
  object was deleted). `background` is the image the map is drawn over, `null`
  when the map has none.
- `location/<slug>.review.md`: notes and name or description changes the owner
  made on game snapshots of the location and that are not resolved yet. Regions
  are in the snapshot's screenshot pixels; the screenshot itself is not here,
  the block names its build and sha256, or says `pruned` when that snapshot is
  gone.
"""


def html_to_text(markup: str) -> str:
    """Scene text is stored as editor HTML; keep paragraphs, drop the markup.

    Annie stores a beat (one structured line of a scene, the unit of the story
    format spec) as an HTML comment, `<!-- beat: ... -->`. Each beat becomes its
    own paragraph, before any tag is stripped: a beat may itself contain `>`.
    """
    text = re.sub(r"(?s)<!--\s*beat:\s*(.*?)\s*-->", lambda m: "\n\n" + m.group(1) + "\n\n", markup)
    text = re.sub(r"(?s)<!--.*?-->", "", text)
    text = re.sub(r"(?i)<br\s*/?>", "\n", text)
    text = re.sub(r"(?i)</(p|h[1-6]|li|blockquote)>", "\n\n", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = html.unescape(text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def slug(text: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return s or "untitled"


def object_file(obj: dict, related: list[str], images: list[tuple[str, dict]], map_file: str | None) -> str:
    lines = [f"# {obj['name']}", ""]
    meta = [f"- **Type:** {obj['type'].lower().replace('_', ' ')}"]
    if obj.get("role"):
        meta.append(f"- **Role:** {obj['role']}")
    if obj.get("tags"):
        meta.append(f"- **Tags:** {obj['tags']}")
    lines += meta + [""]
    if obj.get("description"):
        lines += [obj["description"].rstrip(), ""]
    if obj.get("notes"):
        lines += ["## Notes", "", obj["notes"].rstrip(), ""]
    if related:
        lines += ["## Relationships", ""] + [f"- {r}" for r in sorted(related)] + [""]
    if images:
        lines += ["## Images", ""]
        for path, image in images:
            cover = " (cover)" if image.get("isCover") else ""
            caption = f": {image['caption'].strip()}" if (image.get("caption") or "").strip() else ""
            lines.append(f"- `{path}`{cover}{caption}")
        lines.append("")
    if map_file:
        lines += ["## Map", "", f"`{map_file}`", ""]
    return "\n".join(lines)


def image_bytes(image: dict, cache: Path) -> bytes:
    """The image's bytes from the cache, downloading them only when the cache lacks its sha256."""
    if not re.fullmatch(r"[0-9a-f]{64}", image["sha256"]):
        raise SystemExit(f"image {image['storagePath']} has a malformed sha256 in Annie")
    cached = cache / f"{image['sha256']}.webp"
    if cached.exists():
        return cached.read_bytes()
    data = download(image["storagePath"])
    if hashlib.sha256(data).hexdigest() != image["sha256"]:
        raise SystemExit(f"image {image['storagePath']} does not match its sha256 in Annie")
    cache.mkdir(parents=True, exist_ok=True)
    partial = cached.with_suffix(".part")
    partial.write_bytes(data)
    partial.replace(cached)
    return data


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, f"refusing a redirect to {newurl}", headers, fp)


def sigv4_authorization(method: str, path: str, headers: dict[str, str], region: str, service: str,
                        access_key: str, secret_key: str) -> str:
    """The AWS Signature Version 4 Authorization header for a request with no query and an empty body.

    `headers` are the headers to sign, lowercase, and must include `host` and `x-amz-date`.
    """
    amz_date = headers["x-amz-date"]
    signed = ";".join(sorted(headers))
    canonical = "\n".join([method, path, "", "".join(f"{k}:{headers[k].strip()}\n" for k in sorted(headers)),
                           signed, hashlib.sha256(b"").hexdigest()])
    scope = f"{amz_date[:8]}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    key = ("AWS4" + secret_key).encode()
    for part in (amz_date[:8], region, service, "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    return f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, SignedHeaders={signed}, Signature={signature}"


def download(storage_path: str) -> bytes:
    account = os.environ.get("ANNIE_R2_ACCOUNT_ID", "")
    access_key = os.environ.get("ANNIE_R2_ACCESS_KEY_ID", "")
    secret_key = os.environ.get("ANNIE_R2_SECRET_ACCESS_KEY", "")
    if not account or not access_key or not secret_key:
        raise SystemExit("ANNIE_R2_ACCOUNT_ID, ANNIE_R2_ACCESS_KEY_ID and ANNIE_R2_SECRET_ACCESS_KEY are needed "
                         "to download location images")
    if not re.fullmatch(r"[0-9a-f]{32}", account):
        raise SystemExit("ANNIE_R2_ACCOUNT_ID must be a 32-character hex Cloudflare account id")
    host = f"{account}.r2.cloudflarestorage.com"
    path = "/" + "/".join(urllib.parse.quote(seg, safe="") for seg in [IMAGE_BUCKET, *storage_path.split("/")])
    headers = {"host": host, "x-amz-content-sha256": hashlib.sha256(b"").hexdigest(),
               "x-amz-date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")}
    headers["authorization"] = sigv4_authorization("GET", path, headers, "auto", "s3", access_key, secret_key)
    request = urllib.request.Request(f"https://{host}{path}", headers=headers)
    with urllib.request.build_opener(_NoRedirect).open(request, timeout=60) as response:
        return response.read()


def map_json(m: dict, links: dict[str, tuple[str, str]], image_paths: dict[str, str]) -> str:
    items = []
    for item in m.get("items") or []:
        out = {k: item[k] for k in ("kind", "label", "description", "x", "y", "w", "h", "rotation", "points") if k in item}
        link_id = item.get("storyObjectId") or item.get("targetLocationId")
        if link_id:
            link = links.get(link_id)
            out["link"] = {"name": link[0], "slug": link[1]} if link else None
        items.append(out)
    items.sort(key=lambda i: (i["kind"], i.get("label", ""), i["x"], i["y"], json.dumps(i, sort_keys=True)))
    doc = {"widthM": m["widthM"], "heightM": m["heightM"],
           "background": image_paths.get(m.get("backgroundImageId") or ""), "items": items}
    return json.dumps(doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def number(v: float) -> str:
    return f"{v:g}"


def region_text(region: dict | None) -> str | None:
    if not region:
        return None
    if region["type"] == "point":
        return f"point ({number(region['x'])}, {number(region['y'])})"
    if region["type"] == "rect":
        return f"rect at ({number(region['x'])}, {number(region['y'])}), {number(region['w'])} × {number(region['h'])}"
    return "path " + " → ".join(f"({number(x)}, {number(y)})" for x, y in region["points"])


def review_file(name: str, annotations: list[dict], links: dict[str, tuple[str, str]]) -> str:
    lines = [f"# Review notes: {name}", "",
             "Open and sent annotations on game snapshots of this location, oldest first.", ""]
    for i, a in enumerate(annotations, 1):
        lines += [f"## {i}. {a['kind']}", ""]
        if a.get("thingKey"):
            about = ", ".join(v for v in (a.get("thingName"), a.get("thingKind")) if v)
            thing = f"`{a['thingKey']}`" + (f" ({about})" if about else "")
            lines.append(f"- **Thing:** {thing}")
        region = region_text(a.get("region"))
        if region:
            lines.append(f"- **Region:** {region} (screenshot pixels)")
        if a.get("storyObjectId"):
            link = links.get(a["storyObjectId"])
            if link:
                lines.append(f"- **About:** {link[0]} (`{link[1]}`)")
        if a.get("build"):
            lines.append(f"- **Snapshot:** build `{a['build']}`, sha256 `{a['snapshotSha256']}`")
        else:
            lines.append("- **Snapshot:** pruned")
        lines += ["", a["text"].rstrip(), ""]
    return "\n".join(lines)


def group_in_order(rows: list[dict], group_key: str, order_key: str) -> dict[str | None, list[dict]]:
    """The rows by their `group_key`, each group in `order_key` order with ties broken by id."""
    groups: dict[str | None, list[dict]] = {}
    for row in sorted(rows, key=lambda r: (r[order_key], r["id"])):
        groups.setdefault(row[group_key], []).append(row)
    return groups


def assign_paths(objects: list[dict]) -> dict[str, Path]:
    """Each object's file, relative to the output directory, by object id.

    Objects of one type whose names share a slug are told apart by a `-2`, `-3`, ...
    suffix. A location's file name without `.md` is its room id.
    """
    paths: dict[str, Path] = {}
    used: set[Path] = set()
    for obj in sorted(objects, key=lambda o: (o["type"], o["name"].lower(), o["id"])):
        folder, stem = Path(slug(obj["type"])), slug(obj["name"])
        path = folder / f"{stem}.md"
        n = 2
        while path in used:
            path = folder / f"{stem}-{n}.md"
            n += 1
        used.add(path)
        paths[obj["id"]] = path
    return paths


def rooms_json(objects: list[dict], paths: dict[str, Path]) -> str:
    rooms = {o["id"]: paths[o["id"]].stem for o in objects if o["type"] == "LOCATION"}
    return json.dumps(rooms, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def relationship_lines(objects: list[dict], rels: list[dict]) -> dict[str, list[str]]:
    """Each related object's relationship sentences by object id, skipping a relationship with an unknown end."""
    names = {o["id"]: o["name"] for o in objects}
    related: dict[str, list[str]] = {}
    for r in rels:
        a, b = names.get(r.get("fromObjectId")), names.get(r.get("toObjectId"))
        if not a or not b:
            continue
        label = (r.get("label") or r.get("type") or "related").strip()
        related.setdefault(r["fromObjectId"], []).append(f"{label} → {b}")
        related.setdefault(r["toObjectId"], []).append(f"{a} → {label} (this)")
    return related


def export_images(by_object: dict[str, list[dict]], paths: dict[str, Path], out: Path, cache: Path) -> dict[str, str]:
    """Write every image under `out`, drop cached images no longer exported, and return each image's path by id."""
    image_paths: dict[str, str] = {}
    kept: set[str] = set()
    for oid, object_images in by_object.items():
        folder = paths[oid].with_suffix("")
        (out / folder).mkdir(parents=True, exist_ok=True)
        for i, image in enumerate(object_images, 1):
            file = folder / f"{i:02d}-{slug(image['kind'])}.webp"
            (out / file).write_bytes(image_bytes(image, cache))
            kept.add(f"{image['sha256']}.webp")
            image_paths[image["id"]] = file.as_posix()
    if cache.exists():
        for stale in cache.iterdir():
            if stale.name not in kept:
                stale.unlink()
    return image_paths


def object_files(data: dict, paths: dict[str, Path], images: dict[str, list[dict]],
                 image_paths: dict[str, str]) -> dict[Path, str]:
    """The text files of every story object, by path relative to the output directory."""
    objects = data.get("objects") or []
    links = {o["id"]: (o["name"], paths[o["id"]].with_suffix("").as_posix()) for o in objects}
    related = relationship_lines(objects, data.get("relationships") or [])
    maps = {m["storyObjectId"]: m for m in data.get("maps") or []}
    annotations = group_in_order(data.get("annotations") or [], "locationId", "createdAt")
    files: dict[Path, str] = {}
    for obj in objects:
        oid, path = obj["id"], paths[obj["id"]]
        object_images = [(Path(image_paths[i["id"]]).relative_to(path.parent).as_posix(), i)
                         for i in images.get(oid, [])]
        map_file = None
        if oid in maps:
            map_path = path.with_suffix(".map.json")
            files[map_path] = map_json(maps[oid], links, image_paths)
            map_file = map_path.name
        if oid in annotations:
            files[path.with_suffix(".review.md")] = review_file(obj["name"], annotations[oid], links)
        files[path] = object_file(obj, related.get(oid, []), object_images, map_file)
    return files


def outline_order(nodes: list[dict]) -> list[tuple[int, dict]]:
    """The nodes in manuscript order (depth-first, siblings by orderIndex), each with its depth."""
    children = group_in_order(nodes, "parentId", "orderIndex")
    order: list[tuple[int, dict]] = []
    pending = [(0, node) for node in reversed(children.get(None, []))]
    while pending:
        depth, node = pending.pop()
        order.append((depth, node))
        pending += [(depth + 1, child) for child in reversed(children.get(node["id"], []))]
    return order


def outline_file(depth: int, node: dict) -> str:
    lines = [f"# {node['title']}", "", f"- **Kind:** {node['type'].lower()}",
             f"- **Depth:** {depth}", f"- **Status:** {node.get('status', '').lower()}", ""]
    if node.get("synopsis"):
        lines += ["## Synopsis", "", node["synopsis"].rstrip(), ""]
    if node.get("content"):
        lines += ["## Text", "", html_to_text(node["content"]), ""]
    return "\n".join(lines)


def outline_files(nodes: list[dict]) -> dict[Path, str]:
    """The outline's files by path relative to the output directory, numbered so `ls` shows manuscript order."""
    return {Path("outline") / f"{i:03d}-{slug(node['title'])}.md": outline_file(depth, node)
            for i, (depth, node) in enumerate(outline_order(nodes), 1)}


def main() -> None:
    out, cache = Path(sys.argv[1]), Path(sys.argv[2])
    rooms_path = Path(sys.argv[3]) if len(sys.argv) > 3 else None
    data = json.load(sys.stdin)
    objects = data.get("objects") or []

    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    (out / "README.md").write_text(README)

    paths = assign_paths(objects)
    if rooms_path is not None:
        rooms_path.write_text(rooms_json(objects, paths))
    images = group_in_order(data.get("images") or [], "storyObjectId", "orderIndex")
    image_paths = export_images(images, paths, out, cache)
    files = object_files(data, paths, images, image_paths) | outline_files(data.get("nodes") or [])
    for path, text in files.items():
        (out / path).parent.mkdir(parents=True, exist_ok=True)
        (out / path).write_text(text)


if __name__ == "__main__":
    main()
