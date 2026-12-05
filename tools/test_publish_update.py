import hashlib
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import publish_update as pu


class PublishUpdateTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.dist = self.root / "dist"
        self.dist.mkdir()
        self.manifest = self.root / "update.json"
        self.manifest.write_text(json.dumps({"package": {"downloadUrl": "old"}, "0.1.11": {
            "versionCode": 12, "changelog": ["old"], "changelog_ru": ["старое"]}}), encoding="utf-8")
        self.notes = self.root / "notes.md"
        self.notes.write_text("### What's new\n- New feature.\n\n### Что нового (RU)\n- Новая возможность.\n", encoding="utf-8")
        self.badging = self.root / "badging.txt"
        self.badging.write_text("package: name='app.singeiche.mobile' versionCode='13' versionName='0.1.12'", encoding="utf-8")
        lines = []
        for abi in pu.ABIS:
            name = f"SingeeIche_0.1.12_{abi}.apk"
            content = f"apk fixture {abi}".encode()
            (self.dist / name).write_bytes(content)
            lines.append(f"{hashlib.sha256(content).hexdigest()}  {name}")
            sidecar = self.dist / f"{name}.badging"
            sidecar.write_text("package: name='app.singeiche.mobile' versionCode='13' versionName='0.1.12'", encoding="utf-8")
        (self.dist / "SHA256SUMS").write_text("\n".join(lines) + "\n", encoding="utf-8")

    def tearDown(self):
        self.temp.cleanup()

    def run_update(self):
        return pu.update_manifest("v0.1.12", self.dist, self.notes, self.badging, self.manifest)

    def test_updates_without_dropping_history_and_adds_russian_changelog(self):
        self.assertTrue(self.run_update())
        data = json.loads(self.manifest.read_text(encoding="utf-8"))
        self.assertEqual(data["package"]["downloadUrl"],
                         "https://github.com/alex-rek/SingeeIche/releases/download/v0.1.12/SingeeIche_0.1.12_universal.apk")
        self.assertEqual(data["0.1.12"]["versionCode"], 13)
        self.assertEqual(data["0.1.12"]["changelog_ru"], ["Новая возможность."])
        self.assertEqual(data["0.1.11"]["changelog_ru"], ["старое"])
        self.assertFalse(self.run_update())

    def test_refuses_downgrade(self):
        self.badging.write_text("package: name='app.singeiche.mobile' versionCode='11' versionName='0.1.12'", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "downgrade"):
            self.run_update()

    def test_refuses_missing_or_corrupted_assets(self):
        (self.dist / "SingeeIche_0.1.12_x86.apk").unlink()
        with self.assertRaisesRegex(ValueError, "missing or empty"):
            self.run_update()

    def test_refuses_bad_checksums_or_app_identity(self):
        (self.dist / "SHA256SUMS").write_text("0" * 64 + "  SingeeIche_0.1.12_arm64-v8a.apk\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            self.run_update()
        self.badging.write_text("package: name='other.app' versionCode='13' versionName='0.1.12'", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "metadata"):
            self.run_update()


if __name__ == "__main__":
    unittest.main()
