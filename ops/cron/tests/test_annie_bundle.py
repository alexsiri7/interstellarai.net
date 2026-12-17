"""Unit tests for ops/cron/lib/annie_bundle.py: python3 -m pytest ops/cron/tests/test_annie_bundle.py"""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "ops/cron/lib"))
import annie_bundle as ab


def bundle_file(path: str, value: object) -> dict:
    return {"path": path, "encoding": "utf8", "content": json.dumps(value) + "\n"}


class WriteBundleTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        (self.repo / ".annie-bundle").write_text(
            "content/ web/content/\nassets/models.json web/models.json\ncharacters/ api/characters/\n")

    def tearDown(self):
        self.tmp.cleanup()

    def put(self, rel: str, text: str = "{}\n") -> Path:
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def run_bundle(self, files: list[dict], *models_dir: str) -> list[str]:
        bundle = Path(self.tmp.name) / "bundle.json"
        bundle.write_text(json.dumps({"files": files, "warnings": []}))
        out = io.StringIO()
        argv = ["annie_bundle.py", str(bundle), str(self.repo), *models_dir]
        with mock.patch.object(sys, "argv", argv), redirect_stdout(out):
            ab.main()
        return out.getvalue().splitlines()

    def test_files_the_bundle_dropped_are_deleted_from_its_directories_only(self):
        stale_character = self.put("api/characters/bouncer.json")
        stale_room = self.put("web/content/rooms/cellar.json")
        code = self.put("web/content/index.ts", "export {};\n")
        notes = self.put("web/content/README.md", "# notes\n")
        unmapped = self.put("web/other/old.json")
        models = self.put("web/models.json")
        out = self.run_bundle([
            bundle_file("manifest.json", {}),
            bundle_file("content/acts.json", {"acts": []}),
            bundle_file("content/rooms/pub.json", {"id": "pub"}),
            bundle_file("characters/cop.json", {"id": "cop"}),
        ])
        self.assertFalse(stale_character.exists())
        self.assertFalse(stale_room.exists())
        for kept in (code, notes, unmapped, models):
            self.assertTrue(kept.exists(), kept)
        self.assertEqual(json.loads((self.repo / "web/content/rooms/pub.json").read_text()), {"id": "pub"})
        self.assertEqual(json.loads((self.repo / "api/characters/cop.json").read_text()), {"id": "cop"})
        self.assertIn("deleted api/characters/bouncer.json", out)
        self.assertIn("deleted web/content/rooms/cellar.json", out)
        self.assertEqual(len([line for line in out if line.startswith("deleted ")]), 2)

    def test_a_file_the_bundle_still_has_is_rewritten_not_deleted(self):
        self.put("api/characters/cop.json", '{"old": true}\n')
        out = self.run_bundle([bundle_file("characters/cop.json", {"id": "cop"})])
        self.assertEqual(json.loads((self.repo / "api/characters/cop.json").read_text()), {"id": "cop"})
        self.assertEqual(out, ["api/characters/cop.json"])

    def test_a_symlink_in_a_managed_directory_is_left_alone(self):
        target = self.put("elsewhere/keep.json")
        (self.repo / "api/characters").mkdir(parents=True)
        os.symlink(target, self.repo / "api/characters/link.json")
        self.run_bundle([bundle_file("characters/cop.json", {"id": "cop"})])
        self.assertTrue((self.repo / "api/characters/link.json").is_symlink())
        self.assertTrue(target.exists())

    def test_a_mapped_directory_outside_the_repo_is_refused(self):
        outside = Path(self.tmp.name) / "outside"
        outside.mkdir()
        (outside / "victim.json").write_text("{}\n")
        (self.repo / ".annie-bundle").write_text("content/ web/content/\ncharacters/ ../outside/\n")
        with self.assertRaises(SystemExit):
            self.run_bundle([bundle_file("content/acts.json", {"acts": []})])
        self.assertTrue((outside / "victim.json").exists())

    def registry(self, *files: str) -> dict:
        return bundle_file("assets/models.json", {"models": [
            {"id": f"m{i}", "kind": "object", "model3d": {"file": file}} for i, file in enumerate(files)]})

    def test_a_model_file_the_registry_names_and_the_repo_lacks_is_listed_missing(self):
        self.put("web/public/models/objects/cup.glb", "glb")
        out = self.run_bundle([self.registry(
            "models/objects/cup.glb", "models/objects/lute.glb", "../../../etc/passwd")], "web/public")
        self.assertEqual([line for line in out if line.startswith("missing ")],
                         ["missing ../../../etc/passwd", "missing models/objects/lute.glb"])
        self.assertIn("web/models.json", out)

    def test_without_a_models_dir_no_model_is_checked(self):
        out = self.run_bundle([self.registry("models/objects/lute.glb")])
        self.assertEqual(out, ["web/models.json"])


if __name__ == "__main__":
    unittest.main()
