#!/usr/bin/env python3
"""Create a deterministic, static, project-local NuGet V3 source."""
import argparse
import html
import io
import json
import re
import zipfile
from pathlib import Path

from collect import BASE, catalog, get_release
from generate_chocolatey import render

TYPES = """<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="nuspec" ContentType="application/octet-stream"/>
  <Default Extension="ps1" ContentType="application/octet-stream"/>
</Types>"""
REL = """<?xml version="1.0" encoding="utf-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="R1" Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/{id}.nuspec"/>
</Relationships>"""


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode()


def pack(pid, nuspec, install, uninstall):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w") as archive:
        for path, data in {
            "[Content_Types].xml": TYPES, "_rels/.rels": REL.format(id=pid),
            f"{pid}.nuspec": nuspec, "tools/chocolateyInstall.ps1": install,
            "tools/chocolateyUninstall.ps1": uninstall,
        }.items():
            info = zipfile.ZipInfo(path, date_time=(2020, 1, 1, 0, 0, 0))
            archive.writestr(info, data, compress_type=zipfile.ZIP_STORED)
    return output.getvalue()


def outputs(source):
    if len(source["packages"]) != 1:
        raise ValueError("This feed owns exactly one package")
    p = source["packages"][0]
    if p["id"] != "Mariana.DeskSwitcheroo" or len(p["installers"]) != 1:
        raise ValueError("Unexpected package in the Desk Switcheroo feed")
    installer = p["installers"][0]
    if ((installer["architecture"], installer["type"], installer["scope"]) != ("x64", "msi", "user") or
        not re.fullmatch(r"https://github.com/supermarsx/desk-switcheroo/releases/download/v\d+\.\d+/DeskSwitcheroo_Setup\.msi", installer["url"])):
        raise ValueError("Unexpected Desk Switcheroo installer")
    pid, nuspec, install, uninstall = render(p)
    ver = p["version"]
    root = BASE + "chocolatey/"
    reg = root + f"registration/{pid}/index.json"
    leaf = root + f"registration/{pid}/{ver}.json"
    pkg = root + f"flat/{pid}/{ver}/{pid}.{ver}.nupkg"
    details = root + f"catalog/{pid}/{ver}.json"
    item = {
        "@id": details, "@type": ["PackageDetails", "catalog:Permalink"], "id": pid, "version": ver,
        "title": p["name"], "description": p["description"], "summary": p["description"],
        "authors": p["publisher"], "tags": [],
        "projectUrl": p["homepage"], "licenseUrl": p["licenseUrl"],
        "listed": True, "published": source["published"], "packageContent": pkg,
        "requireLicenseAcceptance": False, "dependencyGroups": [],
    }
    entry = {
        "@id": leaf, "@type": "Package", "catalogEntry": item, "listed": True,
        "packageContent": pkg, "published": source["published"], "registration": reg,
    }
    urls = {
        "PackageBaseAddress/3.0.0": root + "flat/",
        "RegistrationsBaseUrl/3.4.0": root + "registration/",
        "SearchQueryService/3.0.0-beta": root + "search.json",
    }
    feed = {
        "index.json": {"version": "3.0.0", "resources": [
            {"@id": addr, "@type": kind} for kind, addr in urls.items()
        ]},
        "search.json": {"totalHits": 1, "data": [
            {**item, "@id": reg, "@type": "Package", "registration": reg, "totalDownloads": 0,
             "authors": [p["publisher"]], "owners": [p["publisher"]],
            "versions": [{"version": ver, "downloads": 0, "@id": leaf}]}
        ]},
        f"flat/{pid}/index.json": {"versions": [ver]},
        f"registration/{pid}/index.json": {"@id": reg, "count": 1, "items": [
            {"@id": reg + "#page", "@type": "catalog:CatalogPage", "count": 1,
             "lower": ver, "upper": ver, "items": [entry]}
        ]},
        f"registration/{pid}/{ver}.json": {**entry, "catalogEntry": details},
        f"catalog/{pid}/{ver}.json": item,
    }
    q = json.dumps
    winget = "\n".join([
        "# yaml-language-server: $schema=https://aka.ms/winget-manifest.singleton.1.6.0.schema.json",
        f"PackageIdentifier: {p['id']}", f"PackageVersion: {ver}", "PackageLocale: en-US",
        f"Publisher: {q(p['publisher'])}", f"PublisherUrl: {p['homepage']}",
        f"PackageName: {q(p['name'])}", f"PackageUrl: {p['homepage']}", f"License: {p['license']}",
        f"LicenseUrl: {p['licenseUrl']}", f"ShortDescription: {q(p['description'])}",
        "InstallerType: msi", "Scope: user", "Installers:",
        "  - Architecture: x64", f"    InstallerUrl: {installer['url']}",
        f"    InstallerSha256: {installer['sha256'].upper()}",
        "ManifestType: singleton", "ManifestVersion: 1.6.0", "",
    ]).encode()
    e = html.escape
    homepage = f"""<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Desk Switcheroo Windows packages</title>
<style>body{{font:1rem/1.6 system-ui;max-width:48rem;margin:auto;padding:2rem;color:#172135;background:#f8fafc}}a{{color:#1149a5}}pre{{overflow:auto;padding:1rem;background:#edf2f7}}</style>
<h1>Desk Switcheroo Windows packages</h1>
<p>Release <a href="{e(p['releaseUrl'],quote=True)}">{e(ver)}</a>. The x64 MSI installs for the Windows user running the command, not the whole machine.</p>
<h2>Chocolatey 2.x</h2><pre>choco install {pid} --source="{root}index.json"</pre>
<p>Run from the intended Windows account. Do not deploy this per-user package as SYSTEM.</p>
<h2>WinGet local manifest</h2>
<p><a href="winget.yaml">Download winget.yaml</a> and, if you permit local manifests, run <code>winget install --manifest winget.yaml --scope user</code>. Local manifests must be enabled in WinGet settings. This static site is not a WinGet REST source.</p>
<p><a href="catalog.json">Release catalog</a> · <a href="../">Desk Switcheroo docs</a></p></html>
""".encode()
    result = {"catalog.json": json_bytes(source), "index.html": homepage, "winget.yaml": winget}
    result.update({"chocolatey/" + path: json_bytes(data) for path, data in feed.items()})
    result[f"chocolatey/flat/{pid}/{ver}/{pid}.nuspec"] = nuspec.encode()
    result[f"chocolatey/flat/{pid}/{ver}/{pid}.{ver}.nupkg"] = pack(pid, nuspec, install, uninstall)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path("docs/package-feed"))
    parser.add_argument("--check", action="store_true", help="Validate checked-in files without HTTP")
    args = parser.parse_args()
    source = json.loads((args.out / "catalog.json").read_text()) if args.check else catalog(get_release())
    for name, data in outputs(source).items():
        path = args.out / name
        if args.check:
            if path.read_bytes() != data:
                raise SystemExit(f"Generated file mismatch: {path}")
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)


if __name__ == "__main__":
    main()
