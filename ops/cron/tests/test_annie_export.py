"""Unit tests for ops/cron/lib/annie_export.py: python3 -m pytest ops/cron/tests/test_annie_export.py"""

from __future__ import annotations

import copy
import hashlib
import io
import json
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "ops/cron/lib"))
import annie_export as ae

HALL_SKETCH = b"sketch of the hall"
HALL_MOOD = b"mood of the hall"
R2_ENV = {"ANNIE_R2_ACCOUNT_ID": "0123456789abcdef0123456789abcdef", "ANNIE_R2_ACCESS_KEY_ID": "key-id",
          "ANNIE_R2_SECRET_ACCESS_KEY": "secret"}
STORAGE = {"p/hall-sketch/full.webp": HALL_SKETCH, "p/hall-mood/full.webp": HALL_MOOD}


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


BIBLE = {
    "objects": [
        {"id": "hall", "type": "LOCATION", "name": "The Hall", "description": "A long hall.", "notes": "", "role": None, "tags": ""},
        {"id": "yard", "type": "LOCATION", "name": "The Yard", "description": "Grass.", "notes": "", "role": None, "tags": ""},
        {"id": "cat", "type": "CHARACTER", "name": "The Cat", "description": "A cat.", "notes": "", "role": None, "tags": ""},
    ],
    "relationships": [],
    "nodes": [],
    "images": [
        {"id": "img2", "storyObjectId": "hall", "kind": "mood", "caption": "At night", "orderIndex": 1,
         "isCover": False, "storagePath": "p/hall-mood/full.webp", "sha256": sha(HALL_MOOD)},
        {"id": "img1", "storyObjectId": "hall", "kind": "sketch", "caption": "", "orderIndex": 0,
         "isCover": True, "storagePath": "p/hall-sketch/full.webp", "sha256": sha(HALL_SKETCH)},
    ],
    "maps": [
        {"storyObjectId": "hall", "widthM": 12, "heightM": 4, "backgroundImageId": "img1", "items": [
            {"id": "i2", "kind": "exit", "label": "Door", "description": "", "x": 11.5, "y": 2, "w": 1, "h": 1,
             "rotation": 0, "targetLocationId": "yard"},
            {"id": "i1", "kind": "character", "label": "", "description": "Sleeps here", "x": 3, "y": 2, "w": 1,
             "h": 1, "rotation": 90, "storyObjectId": "cat"},
            {"id": "i3", "kind": "object", "label": "Lamp", "description": "", "x": 1, "y": 1, "w": 1, "h": 1,
             "rotation": 0, "storyObjectId": "gone"},
        ]},
    ],
    "annotations": [
        {"id": "a2", "locationId": "hall", "kind": "description", "thingKey": None, "thingName": None,
         "region": None, "text": "The hall should be shorter.", "storyObjectId": None, "build": None,
         "snapshotSha256": None, "createdAt": "2026-11-14T10:00:00"},
        {"id": "a1", "locationId": "hall", "kind": "note", "thingKey": "lamp-1", "thingName": "Lamp",
         "thingKind": "object",
         "region": {"type": "rect", "x": 10, "y": 20, "w": 30.5, "h": 40}, "text": "Too bright.",
         "storyObjectId": "cat", "build": "v1.2", "snapshotSha256": "abc123", "createdAt": "2026-11-13T10:00:00"},
    ],
}


class PlanningTest(unittest.TestCase):
    """The export's rules, tested without the filesystem."""

    def test_paths_are_deduplicated_within_a_type_in_name_then_id_order(self) -> None:
        objects = [
            {"id": "h3", "type": "LOCATION", "name": "The Hall!"},
            {"id": "h2", "type": "LOCATION", "name": "The Hall"},
            {"id": "h1", "type": "LOCATION", "name": "the hall"},
            {"id": "c1", "type": "CHARACTER", "name": "The Hall"},
            {"id": "p1", "type": "PLOT_POINT", "name": "?!"},
        ]
        expected = {
            "h1": Path("location/the-hall.md"),
            "h2": Path("location/the-hall-2.md"),
            "h3": Path("location/the-hall-3.md"),
            "c1": Path("character/the-hall.md"),
            "p1": Path("plot-point/untitled.md"),
        }
        self.assertEqual(ae.assign_paths(objects), expected)
        self.assertEqual(ae.assign_paths(objects[::-1]), expected)

    def test_a_suffixed_path_skips_one_another_name_already_took(self) -> None:
        objects = [{"id": "a", "type": "LOCATION", "name": "Hall"}, {"id": "b", "type": "LOCATION", "name": "Hall 2"},
                   {"id": "c", "type": "LOCATION", "name": "Hall!"}, {"id": "d", "type": "LOCATION", "name": "Hall?"}]
        self.assertEqual({oid: path.name for oid, path in ae.assign_paths(objects).items()},
                         {"a": "hall.md", "b": "hall-2.md", "c": "hall-3.md", "d": "hall-4.md"})

    def test_a_relationship_is_worded_from_both_ends(self) -> None:
        objects = [{"id": "cat", "name": "The Cat"}, {"id": "dog", "name": "The Dog"}]
        rels = [
            {"fromObjectId": "cat", "toObjectId": "dog", "label": " fears ", "type": "ENEMY"},
            {"fromObjectId": "dog", "toObjectId": "cat", "label": "", "type": "ALLY"},
            {"fromObjectId": "cat", "toObjectId": "dog", "label": None, "type": None},
            {"fromObjectId": "cat", "toObjectId": "in-another-project", "label": "knows", "type": "ALLY"},
        ]
        self.assertEqual(ae.relationship_lines(objects, rels), {
            "cat": ["fears → The Dog", "The Dog → ALLY (this)", "related → The Dog"],
            "dog": ["The Cat → fears (this)", "ALLY → The Cat", "The Cat → related (this)"],
        })

    def test_the_outline_is_depth_first_with_siblings_by_order_index_then_id(self) -> None:
        def node(id_: str, parent: str | None, index: int) -> dict:
            return {"id": id_, "parentId": parent, "orderIndex": index, "title": f"Node {id_}", "type": "SCENE"}

        nodes = [node("act2", None, 1), node("s2", "ch1", 1), node("ch2", "act1", 1), node("s1b", "ch1", 0),
                 node("act1", None, 0), node("s3", "ch2", 0), node("ch1", "act1", 0), node("s1a", "ch1", 0)]
        self.assertEqual([(depth, n["id"]) for depth, n in ae.outline_order(nodes)],
                         [(0, "act1"), (1, "ch1"), (2, "s1a"), (2, "s1b"), (2, "s2"), (1, "ch2"), (2, "s3"),
                          (0, "act2")])
        self.assertEqual([path.as_posix() for path in ae.outline_files(nodes)][:3],
                         ["outline/001-node-act1.md", "outline/002-node-ch1.md", "outline/003-node-s1a.md"])


class ExportTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.cache = self.tmp / "cache"
        self.downloads: list[str] = []
        self.storage = dict(STORAGE)

    def export(self, bible: dict, out: str = "out", rooms: Path | None = None) -> Path:
        def download(path: str) -> bytes:
            self.downloads.append(path)
            return self.storage[path]

        target = self.tmp / out
        argv = ["annie_export.py", str(target), str(self.cache)]
        if rooms is not None:
            argv.append(str(rooms))
        with mock.patch.object(ae, "download", download), \
                mock.patch.object(sys, "argv", argv), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(bible))):
            ae.main()
        return target

    def files(self, out: Path) -> dict[str, bytes]:
        return {p.relative_to(out).as_posix(): p.read_bytes() for p in sorted(out.rglob("*")) if p.is_file()}

    def test_a_location_exports_its_images_in_order_with_captions(self) -> None:
        out = self.export(BIBLE)
        self.assertEqual((out / "location/the-hall/01-sketch.webp").read_bytes(), HALL_SKETCH)
        self.assertEqual((out / "location/the-hall/02-mood.webp").read_bytes(), HALL_MOOD)
        md = (out / "location/the-hall.md").read_text()
        self.assertIn("- `the-hall/01-sketch.webp` (cover)\n", md)
        self.assertIn("- `the-hall/02-mood.webp`: At night\n", md)
        self.assertIn("## Map\n\n`the-hall.map.json`\n", md)

    def test_the_map_links_by_name_and_slug_sorted_without_ids(self) -> None:
        out = self.export(BIBLE)
        doc = json.loads((out / "location/the-hall.map.json").read_text())
        self.assertEqual(doc["widthM"], 12)
        self.assertEqual(doc["background"], "location/the-hall/01-sketch.webp")
        self.assertEqual([i["kind"] for i in doc["items"]], ["character", "exit", "object"])
        self.assertEqual(doc["items"][0]["link"], {"name": "The Cat", "slug": "character/the-cat"})
        self.assertEqual(doc["items"][1]["link"], {"name": "The Yard", "slug": "location/the-yard"})
        self.assertIsNone(doc["items"][2]["link"])
        self.assertNotIn('"id"', (out / "location/the-hall.map.json").read_text())

    def test_the_rooms_file_maps_each_location_to_its_deduped_room_slug(self) -> None:
        bible = copy.deepcopy(BIBLE)
        bible["objects"].append({"id": "hall2", "type": "LOCATION", "name": "The Hall", "description": "",
                                  "notes": "", "role": None, "tags": ""})
        bible["objects"].append({"id": "ist", "type": "LOCATION", "name": "İstanbul", "description": "",
                                  "notes": "", "role": None, "tags": ""})
        rooms = self.tmp / "rooms.json"
        self.export(bible, rooms=rooms)
        doc = json.loads(rooms.read_text())
        # "The Hall" names two distinct LOCATIONs: each still gets its own room id,
        # the same ids used for their .md file names (the-hall.md, the-hall-2.md).
        self.assertEqual(doc["hall"], "the-hall")
        self.assertEqual(doc["hall2"], "the-hall-2")
        # Unicode-aware case folding, same as Python's str.lower() used elsewhere in this file.
        self.assertEqual(doc["ist"], "i-stanbul")
        self.assertNotIn("cat", doc)  # a CHARACTER, not a room

    def test_with_no_rooms_file_argument_nothing_extra_is_written(self) -> None:
        out = self.export(BIBLE)
        self.assertFalse((out.parent / "rooms.json").exists())

    def test_review_lists_annotations_oldest_first_with_region_and_build(self) -> None:
        out = self.export(BIBLE)
        review = (out / "location/the-hall.review.md").read_text()
        self.assertLess(review.index("Too bright."), review.index("The hall should be shorter."))
        self.assertIn("- **Thing:** `lamp-1` (Lamp, object)\n", review)
        self.assertIn("- **Region:** rect at (10, 20), 30.5 × 40 (screenshot pixels)\n", review)
        self.assertIn("- **About:** The Cat (`character/the-cat`)\n", review)
        self.assertIn("- **Snapshot:** build `v1.2`, sha256 `abc123`\n", review)
        self.assertIn("- **Snapshot:** pruned\n", review)

    def test_a_path_region_lists_its_points(self) -> None:
        drawn = copy.deepcopy(BIBLE)
        drawn["annotations"][1]["region"] = {"type": "path", "points": [[1, 2], [3.5, 4]]}
        review = (self.export(drawn) / "location/the-hall.review.md").read_text()
        self.assertIn("- **Region:** path (1, 2) → (3.5, 4) (screenshot pixels)\n", review)

    def test_a_point_region_lists_its_pixel_coordinate(self) -> None:
        drawn = copy.deepcopy(BIBLE)
        drawn["annotations"][1]["region"] = {"type": "point", "x": 5, "y": 7}
        review = (self.export(drawn) / "location/the-hall.review.md").read_text()
        self.assertIn("- **Region:** point (5, 7) (screenshot pixels)\n", review)

    def test_a_second_export_is_identical_and_downloads_nothing(self) -> None:
        first = self.files(self.export(BIBLE, "one"))
        self.assertEqual(sorted(self.downloads), sorted(STORAGE))
        self.downloads.clear()
        second = self.files(self.export(BIBLE, "two"))
        self.assertEqual(first, second)
        self.assertEqual(self.downloads, [])

    def test_a_changed_image_changes_only_its_location_and_downloads_only_it(self) -> None:
        first = self.files(self.export(BIBLE, "one"))
        self.downloads.clear()
        changed = copy.deepcopy(BIBLE)
        self.storage["p/hall-mood-2/full.webp"] = b"new mood"
        changed["images"][0].update(storagePath="p/hall-mood-2/full.webp", sha256=sha(b"new mood"))
        second = self.files(self.export(changed, "two"))
        self.assertEqual(self.downloads, ["p/hall-mood-2/full.webp"])
        self.assertEqual({k for k in first.keys() | second.keys() if first.get(k) != second.get(k)},
                         {"location/the-hall/02-mood.webp"})
        self.assertFalse((self.cache / f"{sha(HALL_MOOD)}.webp").exists())

    def test_a_changed_map_changes_only_its_map_file(self) -> None:
        first = self.files(self.export(BIBLE, "one"))
        changed = copy.deepcopy(BIBLE)
        changed["maps"][0]["items"][0]["x"] = 10
        second = self.files(self.export(changed, "two"))
        self.assertEqual({k for k in first.keys() | second.keys() if first.get(k) != second.get(k)},
                         {"location/the-hall.map.json"})

    def test_a_location_with_neither_is_unchanged_from_the_plain_export(self) -> None:
        plain = {k: BIBLE[k] for k in ("objects", "relationships", "nodes")}
        before = self.files(self.export(plain, "plain"))
        after = self.files(self.export(BIBLE, "full"))
        self.assertEqual(after["location/the-yard.md"], before["location/the-yard.md"])
        self.assertEqual(after["character/the-cat.md"], before["character/the-cat.md"])
        self.assertFalse(any(k.startswith("location/the-yard.") and not k.endswith(".md") for k in after))

    def test_an_image_whose_bytes_do_not_match_its_sha256_fails_the_export(self) -> None:
        bad = copy.deepcopy(BIBLE)
        bad["images"][0]["sha256"] = sha(b"something else")
        with self.assertRaises(SystemExit):
            self.export(bad)
        self.assertFalse((self.cache / f"{sha(b'something else')}.webp").exists())

    def test_a_sha256_that_is_a_path_out_of_the_cache_fails_the_export_without_reading_it(self) -> None:
        self.cache.mkdir()
        (self.tmp / "outside.webp").write_bytes(b"not an Annie image")
        bad = copy.deepcopy(BIBLE)
        for traversal in ("../outside", str(self.tmp / "outside")):
            with self.subTest(sha256=traversal):
                bad["images"][0]["sha256"] = traversal
                with self.assertRaises(SystemExit):
                    self.export(bad)
                self.assertNotIn(b"not an Annie image", self.files(self.tmp / "out").values())

    def test_tied_map_items_export_in_the_same_order_whatever_annie_returns(self) -> None:
        tied = copy.deepcopy(BIBLE)
        tied["maps"][0]["items"] = [
            {"id": "n1", "kind": "note", "label": "", "description": "under the stairs", "x": 2, "y": 2, "w": 1,
             "h": 1, "rotation": 0},
            {"id": "n2", "kind": "note", "label": "", "description": "a draught", "x": 2, "y": 2, "w": 1, "h": 1,
             "rotation": 45},
        ]
        reversed_ = copy.deepcopy(tied)
        reversed_["maps"][0]["items"].reverse()
        self.assertEqual((self.export(tied, "one") / "location/the-hall.map.json").read_bytes(),
                         (self.export(reversed_, "two") / "location/the-hall.map.json").read_bytes())

    def test_a_download_without_storage_credentials_fails_the_export(self) -> None:
        with mock.patch.dict("os.environ", {}, clear=True), self.assertRaises(SystemExit) as raised, \
                mock.patch.object(sys, "argv", ["annie_export.py", str(self.tmp / "out"), str(self.cache)]), \
                mock.patch.object(sys, "stdin", io.StringIO(json.dumps(BIBLE))):
            ae.main()
        self.assertIn("ANNIE_R2_ACCOUNT_ID", str(raised.exception))

    def test_an_account_id_that_is_not_one_is_refused_before_any_request(self) -> None:
        env = {**R2_ENV, "ANNIE_R2_ACCOUNT_ID": "evil.example/"}
        with mock.patch.dict("os.environ", env, clear=True), \
                mock.patch.object(ae.urllib.request, "build_opener") as opener, self.assertRaises(SystemExit):
            ae.download("p/hall-sketch/full.webp")
        opener.assert_not_called()

    def test_a_download_is_a_signed_get_on_the_r2_bucket(self) -> None:
        opened: list[urllib.request.Request] = []

        class Opener:
            def open(self, request: urllib.request.Request, timeout: int) -> io.BytesIO:
                opened.append(request)
                return io.BytesIO(HALL_SKETCH)

        with mock.patch.dict("os.environ", R2_ENV, clear=True), \
                mock.patch.object(ae.urllib.request, "build_opener", return_value=Opener()) as build_opener:
            self.assertEqual(ae.download("p/hall sketch/full.webp"), HALL_SKETCH)
        build_opener.assert_called_once_with(ae._NoRedirect)
        request = opened[0]
        self.assertEqual(request.get_method(), "GET")
        self.assertEqual(request.full_url,
                         f"https://{R2_ENV['ANNIE_R2_ACCOUNT_ID']}.r2.cloudflarestorage.com"
                         "/annie-location-images/p/hall%20sketch/full.webp")
        self.assertRegex(request.get_header("Authorization"),
                         r"^AWS4-HMAC-SHA256 Credential=key-id/\d{8}/auto/s3/aws4_request, "
                         r"SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=[0-9a-f]{64}$")
        self.assertNotIn("secret", request.get_header("Authorization"))

    def test_a_redirect_from_storage_is_not_followed(self) -> None:
        handler = ae._NoRedirect()
        request = urllib.request.Request("https://bucket.example/p")
        with self.assertRaises(urllib.error.HTTPError):
            handler.redirect_request(request, None, 302, "Found", {}, "http://elsewhere.example/p")

    def test_the_signature_matches_the_aws_sigv4_example(self) -> None:
        # The GET Object example of the AWS S3 Signature Version 4 documentation.
        headers = {"host": "examplebucket.s3.amazonaws.com", "range": "bytes=0-9",
                   "x-amz-content-sha256": sha(b""), "x-amz-date": "20130524T000000Z"}
        self.assertTrue(ae.sigv4_authorization(
            "GET", "/test.txt", headers, "us-east-1", "s3", "AKIAIOSFODNN7EXAMPLE",
            "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        ).endswith("Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"))


if __name__ == "__main__":
    unittest.main()
