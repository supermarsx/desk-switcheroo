import io
import unittest
import zipfile
from xml.etree import ElementTree as ET

from collect import ASSET, GITHUB, BASE, catalog
from publish import outputs


def release():
    return {
        "tag_name": "v26.27", "draft": False, "prerelease": False, "published_at": "2026-12-11T14:06:23Z",
        "assets": [{
            "name": ASSET, "digest": "sha256:" + "a" * 64, "size": 20, "state": "uploaded",
            "browser_download_url": f"{GITHUB}/releases/download/v26.27/{ASSET}",
        }],
    }


class FeedTests(unittest.TestCase):
    def test_release_identity_fail_closed(self):
        for change in ({"draft": True}, {"prerelease": True}, {"tag_name": "v26.27-beta"}, {"assets": []}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                catalog(release() | change)
        r = release()
        r["assets"][0]["browser_download_url"] = "https://example.com/DeskSwitcheroo_Setup.msi"
        with self.assertRaises(ValueError):
            catalog(r)

    def test_nupkg_contents_and_determinism(self):
        data = outputs(catalog(release()))
        self.assertEqual(data, outputs(catalog(release())))
        path = next(p for p in data if p.endswith(".nupkg"))
        with zipfile.ZipFile(io.BytesIO(data[path])) as z:
            self.assertIsNone(z.testzip())
            self.assertEqual(len(z.namelist()), 5)
            self.assertIn(b"manifest", z.read("_rels/.rels"))
            spec = ET.fromstring(z.read("mariana.deskswitcheroo.nuspec"))
            self.assertEqual(spec.findtext(".//{*}version"), "26.0.27")
            install = z.read("tools/chocolateyInstall.ps1")
            self.assertIn(b"a" * 64, install)
            self.assertIn(b"AMD64", install)
            self.assertIn(b"per-user MSI", install)
            self.assertIn(b"ProductCode", z.read("tools/chocolateyUninstall.ps1"))

    def test_v3_routes_and_scope(self):
        data = outputs(catalog(release()))
        for path in ["chocolatey/index.json", "chocolatey/search.json",
                     "chocolatey/flat/mariana.deskswitcheroo/index.json",
                     "chocolatey/registration/mariana.deskswitcheroo/index.json"]:
            self.assertIn(path, data)
        self.assertTrue(BASE.endswith("/desk-switcheroo/package-feed/"))
        self.assertIn(b"Scope: user", data["winget.yaml"])
        self.assertIn(b"InstallerType: msi", data["winget.yaml"])
        self.assertIn(b"26.0.27", data["winget.yaml"])


if __name__ == "__main__":
    unittest.main()
