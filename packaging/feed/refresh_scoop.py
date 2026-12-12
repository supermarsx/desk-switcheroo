#!/usr/bin/env python3
"""Refresh the Desk Switcheroo Scoop manifest from a verified stable ZIP."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import urllib.request
import zipfile

from collect import GITHUB, get_release

ASSET = "DeskSwitcheroo_Portable.zip"
LIMIT = 64 * 1024 * 1024
REQUIRED = {"DeskSwitcheroo.exe", "VirtualDesktopAccessor.dll", "VERSION"}
TAG = re.compile(r"v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))")


def version_tuple(version):
    return tuple(map(int, version.split(".")))


def refresh(release, manifest, download):
    tag = release.get("tag_name", "")
    match = TAG.fullmatch(tag)
    if not match or release.get("draft") is not False or release.get("prerelease") is not False or not release.get("published_at"):
        raise ValueError("Expected a published stable release")
    version = match[1]
    matches = [a for a in release.get("assets", []) if a.get("name") == ASSET]
    if len(matches) != 1:
        raise ValueError("Expected one portable release ZIP")
    asset = matches[0]
    url = f"{GITHUB}/releases/download/{tag}/{ASSET}"
    digest = re.fullmatch(r"sha256:([0-9a-f]{64})", asset.get("digest") or "")
    size = asset.get("size", 0)
    if asset.get("state") != "uploaded" or asset.get("browser_download_url") != url or not digest or not 0 < size <= LIMIT:
        raise ValueError("Unverified portable release metadata")
    if version_tuple(version) < version_tuple(manifest["version"]):
        raise ValueError("Refusing to downgrade the Scoop manifest")
    previous = manifest["architecture"]["64bit"].get("hash")
    if version == manifest["version"] and previous and previous != digest[1]:
        raise ValueError("Published asset changed without a version bump")
    data = download(url, size)
    if len(data) != size or hashlib.sha256(data).hexdigest() != digest[1]:
        raise ValueError("Portable release checksum or size mismatch")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if not REQUIRED <= set(archive.namelist()) or any(archive.namelist().count(p) != 1 for p in REQUIRED):
            raise ValueError("Portable release lacks its expected root files")
        if archive.getinfo("VERSION").file_size > 32 or archive.read("VERSION").decode("ascii").strip() != version:
            raise ValueError("Portable ZIP version does not match the release")
    manifest["version"] = version
    manifest["architecture"]["64bit"].update(url=url, hash=digest[1])
    manifest.pop("extract_dir", None)
    return manifest


def download(url, size):
    with urllib.request.urlopen(url, timeout=30) as response:
        return response.read(size + 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=Path("packaging/scoop/desk-switcheroo.json"))
    parser.add_argument("--release-json", type=Path)
    parser.add_argument("--zip", type=Path)
    args = parser.parse_args()
    release = json.loads(args.release_json.read_bytes()) if args.release_json else get_release()
    manifest = json.loads(args.manifest.read_bytes())
    fetch = (lambda _url, size: args.zip.open("rb").read(size + 1)) if args.zip else download
    result = refresh(release, manifest, fetch)
    args.manifest.write_text(json.dumps(result, indent=4) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
