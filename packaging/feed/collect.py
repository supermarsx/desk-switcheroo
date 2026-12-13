#!/usr/bin/env python3
"""Read Desk Switcheroo's public stable GitHub release. Authentication is optional."""
import json
import os
import re
import urllib.request

REPO = "supermarsx/desk-switcheroo"
GITHUB = f"https://github.com/{REPO}"
BASE = "https://supermarsx.github.io/desk-switcheroo/package-feed/"
ASSET = "DeskSwitcheroo_Setup.msi"


def get_release():
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "desk-switcheroo-feed"}
    token = os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(
        f"https://api.github.com/repos/{REPO}/releases/latest",
        headers=headers,
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def catalog(release):
    tag = release.get("tag_name", "")
    match = re.fullmatch(r"v((?:0|[1-9][0-9]*))\.((?:0|[1-9][0-9]*))", tag)
    if release.get("draft") is not False or release.get("prerelease") is not False or not release.get("published_at") or not match:
        raise ValueError(f"Not a published stable Desk Switcheroo release: {tag!r}")
    major, revision = match.groups()
    if int(major) > 255 or int(revision) > 65535:
        raise ValueError("MSI product version out of range")
    candidates = [a for a in release.get("assets", []) if a.get("name") == ASSET]
    if len(candidates) != 1:
        raise ValueError("Exactly one original-name stable MSI is required")
    asset = candidates[0]
    digest = re.fullmatch(r"sha256:([a-f0-9]{64})", asset.get("digest") or "")
    url = f"{GITHUB}/releases/download/{tag}/{ASSET}"
    if not digest or asset.get("browser_download_url") != url or asset.get("state") != "uploaded" or asset.get("size", 0) <= 0:
        raise ValueError("Missing or unverified stable MSI")
    return {"packages": [{
        "id": "Mariana.DeskSwitcheroo", "name": "Desk Switcheroo", "publisher": "supermarsx",
        "description": "A lightweight Windows virtual desktop switcher widget.",
        "version": f"{major}.0.{revision}", "homepage": GITHUB, "license": "MIT",
        "licenseUrl": f"{GITHUB}/blob/main/license.md",
        "releaseUrl": f"{GITHUB}/releases/tag/{tag}",
        "installers": [{
            "architecture": "x64", "url": url, "sha256": digest[1], "type": "msi", "scope": "user",
        }],
    }], "published": release["published_at"]}
