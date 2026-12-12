import copy
import hashlib
import io
import unittest
import zipfile

from refresh_scoop import ASSET, GITHUB, refresh


class RefreshScoopTest(unittest.TestCase):
    def setUp(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            for name in ("DeskSwitcheroo.exe", "VirtualDesktopAccessor.dll"):
                archive.writestr(name, b"fixture")
            archive.writestr("VERSION", "26.27")
        self.data = buf.getvalue()
        self.url = f"{GITHUB}/releases/download/v26.27/{ASSET}"
        self.asset = dict(name=ASSET, state="uploaded", browser_download_url=self.url,
                          digest="sha256:" + hashlib.sha256(self.data).hexdigest(),
                          size=len(self.data))
        self.release = dict(tag_name="v26.27", draft=False, prerelease=False,
                            published_at="2026-12-11T00:00:00Z", assets=[self.asset])
        self.manifest = dict(version="26.6", architecture={"64bit": {"hash": ""}},
                             extract_dir="", bin="DeskSwitcheroo.exe")

    def get(self, url, size):
        self.assertEqual((url, size), (self.url, len(self.data)))
        return self.data

    def test_upgrades_install_target_and_is_idempotent(self):
        manifest = refresh(self.release, self.manifest, self.get)
        self.assertEqual(manifest["version"], "26.27")
        self.assertEqual(manifest["bin"], "DeskSwitcheroo.exe")
        self.assertNotIn("extract_dir", manifest)
        self.assertEqual(manifest["architecture"]["64bit"],
                         dict(url=self.url, hash=self.asset["digest"][7:]))
        self.assertEqual(refresh(self.release, copy.deepcopy(manifest), self.get), manifest)

    def test_refuses_untrusted_or_changed_asset_metadata(self):
        swaps = (
            dict(browser_download_url="https://example.org/a.zip"),
            dict(digest=""),
            dict(size=0),
        )
        for swap in swaps:
            release = dict(self.release, assets=[dict(self.asset, **swap)])
            with self.subTest(swap=swap), self.assertRaises(ValueError):
                refresh(release, self.manifest, self.get)
        for flag in ("draft", "prerelease"):
            with self.subTest(flag=flag), self.assertRaises(ValueError):
                refresh(dict(self.release, **{flag: True}), self.manifest, self.get)

    def test_refuses_rollback_and_unversioned_replacement(self):
        self.manifest["version"] = "26.28"
        with self.assertRaisesRegex(ValueError, "downgrade"):
            refresh(self.release, self.manifest, self.get)
        self.manifest["version"] = "26.27"
        self.manifest["architecture"]["64bit"]["hash"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "without a version bump"):
            refresh(self.release, self.manifest, self.get)

    def test_refuses_corrupt_or_malformed_zip(self):
        with self.assertRaisesRegex(ValueError, "checksum"):
            refresh(self.release, self.manifest, lambda *_: b"x" * len(self.data))
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("VERSION", "26.27")
        broken = buf.getvalue()
        self.asset.update(digest="sha256:" + hashlib.sha256(broken).hexdigest(), size=len(broken))
        with self.assertRaisesRegex(ValueError, "root files"):
            refresh(self.release, self.manifest, lambda *_: broken)
