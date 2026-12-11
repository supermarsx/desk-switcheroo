#!/usr/bin/env python3
"""Turn a canonical release inventory into Chocolatey source packages."""
import argparse
import json
import re
from pathlib import Path, PureWindowsPath
from urllib.parse import urlsplit
from xml.etree import ElementTree as ET

NUSPEC = "http://schemas.microsoft.com/packaging/2015/06/nuspec.xsd"
ARCHITECTURES = {"x64": "AMD64", "arm64": "ARM64"}
SAFE_ALIAS = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
SAFE_COMPONENT = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.()+ -]*")
SAFE_VERSION = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){1,2}")
SAFE_ID = re.compile(r"mariana\.[a-z0-9]+(?:[.-][a-z0-9]+)*")
RESERVED = {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)), *(f"LPT{i}" for i in range(1, 10))}


def required(record, key):
    value = record.get(key)
    if not isinstance(value, str) or not value.strip() or any(ord(c) < 32 for c in value):
        raise ValueError(f"{key} must be a non-empty single-line string")
    return value


def https_url(value, *, suffix=None):
    if any(c.isspace() or c in "'\"<>" for c in value):
        raise ValueError("invalid HTTPS URL")
    uri = urlsplit(value)
    if uri.scheme != "https" or not uri.hostname or uri.username or uri.password or uri.fragment:
        raise ValueError("expected an absolute HTTPS URL without credentials or fragment")
    if suffix and (uri.hostname != "github.com" or uri.query or
                   not re.fullmatch(r"/supermarsx/[^/]+/releases/download/[^/]+/[^/]+", uri.path, re.I) or
                   not uri.path.lower().endswith(suffix)):
        raise ValueError("installer must be an immutable supermarsx GitHub release asset")
    return value


def nested_path(value):
    parts = value.replace("\\", "/").split("/")
    if any(not SAFE_COMPONENT.fullmatch(p) or p.endswith((".", " ")) or
           p.split(".")[0].upper() in RESERVED for p in parts) or not parts[-1].lower().endswith(".exe"):
        raise ValueError("nestedFile must be a clean relative Windows .exe path")
    return str(PureWindowsPath(*parts))


def quote(value):
    return "'" + value.replace("'", "''") + "'"


def add(parent, key, value):
    ET.SubElement(parent, key).text = value


def render_nuspec(package, package_id, version):
    root = ET.Element("package", xmlns=NUSPEC)
    metadata = ET.SubElement(root, "metadata")
    for key, value in {
        "id": package_id, "version": version, "title": required(package, "name"),
        "authors": required(package, "publisher"), "description": required(package, "description"),
        "projectUrl": https_url(required(package, "homepage")),
        "licenseUrl": https_url(required(package, "licenseUrl")),
        "requireLicenseAcceptance": "false",
    }.items():
        add(metadata, key, value)
    ET.SubElement(ET.SubElement(root, "files"), "file", src=r"tools\**", target="tools")
    ET.indent(root, space="  ")
    return ET.tostring(root, encoding="unicode", xml_declaration=True) + "\n"


PREAMBLE = r"""$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tools = Split-Path -Parent $MyInvocation.MyCommand.Definition
$environmentPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
$native = (Get-ItemProperty -LiteralPath $environmentPath -Name PROCESSOR_ARCHITECTURE).PROCESSOR_ARCHITECTURE
"""

PER_USER = r"""
# A per-user MSI is registered for the account running Chocolatey, not a
# different signed-in user. Do not silently install it as a service identity.
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($sid -in @('S-1-5-18', 'S-1-5-19', 'S-1-5-20') -or $sid -match '^S-1-5-80-') {
    throw 'This per-user MSI must be installed or removed from the intended user account, not a service identity.'
}
"""

MSI_INSTALL = r"""
$msi = Join-Path ([IO.Path]::GetTempPath()) ("mariana-" + [Guid]::NewGuid().ToString("N") + ".msi")
try {
    Get-ChocolateyWebFile -PackageName $packageId -FileFullPath $msi -Url $asset.Url -Checksum $asset.Sha -ChecksumType 'sha256' | Out-Null
    # Use the Unicode Windows Installer API rather than PowerShell COM binding.
    if (-not ('MarianaFeedMsiReader' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class MarianaFeedMsiReader {
    [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint MsiOpenDatabaseW(string path, IntPtr persist, out uint db);
    [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint MsiDatabaseOpenViewW(uint db, string query, out uint view);
    [DllImport("msi.dll", ExactSpelling = true)]
    private static extern uint MsiViewExecute(uint view, uint record);
    [DllImport("msi.dll", ExactSpelling = true)]
    private static extern uint MsiViewFetch(uint view, out uint record);
    [DllImport("msi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint MsiRecordGetStringW(uint record, uint field, StringBuilder value, ref uint length);
    [DllImport("msi.dll", ExactSpelling = true)]
    private static extern uint MsiCloseHandle(uint handle);
    private static void Check(uint status, string action) {
        if (status != 0) throw new InvalidOperationException(action + " failed: " + status);
    }
    public static string ReadProductCode(string path) {
        uint db = 0, view = 0, record = 0;
        try {
            Check(MsiOpenDatabaseW(path, IntPtr.Zero, out db), "MsiOpenDatabase");
            Check(MsiDatabaseOpenViewW(db, "SELECT `Value` FROM `Property` WHERE `Property` = 'ProductCode'", out view), "MsiDatabaseOpenView");
            Check(MsiViewExecute(view, 0), "MsiViewExecute");
            Check(MsiViewFetch(view, out record), "MsiViewFetch");
            var value = new StringBuilder(39);
            uint length = (uint)value.Capacity;
            Check(MsiRecordGetStringW(record, 1, value, ref length), "MsiRecordGetString");
            return value.ToString();
        } finally {
            if (record != 0) MsiCloseHandle(record);
            if (view != 0) MsiCloseHandle(view);
            if (db != 0) MsiCloseHandle(db);
        }
    }
}
'@
    }
    $productCode = [MarianaFeedMsiReader]::ReadProductCode($msi)
    if ($productCode -notmatch '^\{[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}$') {
        throw 'Invalid MSI ProductCode.'
    }
    Install-ChocolateyInstallPackage -PackageName $packageId -FileType 'msi' -File $msi -SilentArgs '/qn /norestart' -ValidExitCodes @(0,1641,3010)
    Set-Content -LiteralPath (Join-Path $tools 'installed-msi-product-code.txt') -Value $productCode -Encoding ASCII
} finally {
    if (Test-Path -LiteralPath $msi) { Remove-Item -LiteralPath $msi -Force }
}
"""

MSI_UNINSTALL = r"""$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tools = Split-Path -Parent $MyInvocation.MyCommand.Definition
{per_user}
{owner_check}
$marker = Join-Path $tools 'installed-msi-product-code.txt'
if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {{
    throw 'The package has no recorded MSI ProductCode. Remove the app in Windows Settings or with its exact MSI.'
}}
$productCode = (Get-Content -LiteralPath $marker -Raw).Trim()
if ($productCode -notmatch '^\{{[0-9a-fA-F]{{8}}(?:-[0-9a-fA-F]{{4}}){{3}}-[0-9a-fA-F]{{12}}\}}$') {{
    throw 'Stored MSI ProductCode is invalid.'
}}
Start-ChocolateyProcessAsAdmin -ExeToRun "$env:WINDIR\System32\msiexec.exe" -Statements "/x $productCode /qn /norestart" -ValidExitCodes @(0,1605,1614,1641,3010)
"""

ZIP_INSTALL = r"""
$payload = Join-Path $tools 'app'
Install-ChocolateyZipPackage -PackageName $packageId -Url $asset.Url -UnzipLocation $payload -Checksum $asset.Sha -ChecksumType 'sha256'
$entry = Join-Path $payload $asset.NestedFile
if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) {
    throw "The expected executable is missing from the release ZIP: $($asset.NestedFile)"
}
# Keep Chocolatey from creating shims for incidental binaries in the archive.
Get-ChildItem -LiteralPath $payload -Filter '*.exe' -File -Recurse | ForEach-Object {
    New-Item -ItemType File -Path ($_.FullName + '.ignore') -Force | Out-Null
}
Install-BinFile -Name $asset.Alias -Path $entry
"""


def render(package):
    package_id = required(package, "id").lower()
    version = required(package, "version")
    if (not SAFE_ID.fullmatch(package_id) or not SAFE_VERSION.fullmatch(version) or
            any(int(segment) > 2147483647 for segment in version.split("."))):
        raise ValueError("expected a mariana.* package ID and a two- or three-part numeric version")
    if version.count(".") == 1:
        version += ".0"
    required(package, "license")
    installers = package.get("installers")
    if not isinstance(installers, list) or not installers:
        raise ValueError(f"{package_id}: installers must be a non-empty list")
    choices = {}
    kinds, scopes, aliases = set(), set(), set()
    for entry in installers:
        kind = required(entry, "type")
        scope = entry.get("scope", "machine")
        arch = required(entry, "architecture")
        digest = required(entry, "sha256").lower()
        if (kind not in {"msi", "zip"} or arch not in ARCHITECTURES or arch in choices or
                scope not in {None, "user", "machine"} or not re.fullmatch(r"[a-f0-9]{64}", digest)):
            raise ValueError(f"{package_id}: invalid or duplicate installer")
        asset = {"Url": https_url(required(entry, "url"), suffix=f".{kind}"), "Sha": digest}
        if kind == "zip":
            alias = required(entry, "nestedAlias")
            if not SAFE_ALIAS.fullmatch(alias) or alias.upper() in RESERVED:
                raise ValueError("nestedAlias is not a safe shim name")
            asset.update(NestedFile=nested_path(required(entry, "nestedFile")), Alias=alias)
            aliases.add(alias)
        kinds.add(kind)
        scopes.add(scope or "machine")
        choices[arch] = asset
    if len(kinds) != 1 or len(scopes) != 1 or len(aliases) > 1:
        raise ValueError(f"{package_id}: architectures must use the same installer type, scope and shim name")
    install = PREAMBLE + f"$packageId = {quote(package_id)}\n" + "$asset = switch ($native) {\n"
    for arch, asset in sorted(choices.items()):
        members = "; ".join(f"{key} = {quote(value)}" for key, value in asset.items())
        install += f"    {quote(ARCHITECTURES[arch])} {{ @{{ {members} }} }}\n"
    install += f'    default {{ throw "{package_id} has no installer for native Windows architecture $native." }}\n}}\n'
    if kinds == {"msi"}:
        per_user = PER_USER if scopes == {"user"} else ""
        install += per_user + MSI_INSTALL
        owner_check = ""
        if per_user:
            install += "Set-Content -LiteralPath (Join-Path $tools 'installed-user-sid.txt') -Value $sid -Encoding ASCII\n"
            owner_check = """
$ownerMarker = Join-Path $tools 'installed-user-sid.txt'
if (-not (Test-Path -LiteralPath $ownerMarker -PathType Leaf) -or
    (Get-Content -LiteralPath $ownerMarker -Raw).Trim() -ne $sid) {
    throw 'This per-user MSI must be removed under the Windows account that installed it.'
}
"""
        uninstall = MSI_UNINSTALL.format(per_user=per_user, owner_check=owner_check)
    else:
        install += ZIP_INSTALL
        uninstall = "$ErrorActionPreference = 'Stop'\nUninstall-BinFile -Name " + quote(next(iter(aliases))) + "\n"
    return package_id, render_nuspec(package, package_id, version), install, uninstall


def generate(catalog, output):
    packages = catalog.get("packages")
    if not isinstance(packages, list) or not packages:
        raise ValueError("catalog must contain at least one package")
    rendered = [render(package) for package in packages]
    ids = {row[0] for row in rendered}
    if len(ids) != len(rendered):
        raise ValueError("duplicate Chocolatey package ID")
    for package_id, nuspec, install, uninstall in rendered:
        path = output / package_id
        tools = path / "tools"
        tools.mkdir(parents=True, exist_ok=True)
        for file, value in ((path / f"{package_id}.nuspec", nuspec),
                            (tools / "chocolateyInstall.ps1", install),
                            (tools / "chocolateyUninstall.ps1", uninstall)):
            file.write_text(value, encoding="utf-8", newline="\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("catalog", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        generate(json.loads(args.catalog.read_text(encoding="utf-8")), args.output)
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
