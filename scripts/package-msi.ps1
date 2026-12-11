# Build an x64 MSI from the packaged AutoIt payload (not from the NSIS EXE).
[CmdletBinding()]
param(
    [string] $Wix = 'wix',
    [string] $BuildDir = (Join-Path $PSScriptRoot '..\build')
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$BuildDir = (Resolve-Path -LiteralPath $BuildDir).Path
$version = (Get-Content -Raw -LiteralPath (Join-Path $BuildDir 'VERSION')).Trim()
if ($version -notmatch '^([0-9]{1,2})\.([1-9][0-9]{0,4})$' -or [int]$Matches[2] -gt 65535) {
    throw "Invalid release version '$version'; expected YY.N with N <= 65535."
}
# ProductVersion allows 255.255.65535; put the release sequence in the build field.
$msiVersion = '{0}.0.{1}' -f [int]$Matches[1], [int]$Matches[2]

# This is an explicit payload allowlist: never harvest ZIPs, other installers, logs, or user INIs.
function New-FileComponent {
    param([string] $RelativePath, [string] $Id, [switch] $CleanFolder)
    $source = Join-Path $BuildDir $RelativePath
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing MSI payload: $source" }

    # Windows Installer tracks component identities across releases. Derive stable GUIDs from
    # the normalized destination, never from content hashes or the release version.
    $name = 'desk-switcheroo-msi/file/' + $RelativePath.Replace('\', '/').ToLowerInvariant()
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($name))).ToLowerInvariant()
    $guid = [guid]::ParseExact($hash.Substring(0, 32), 'N')
    $componentId = "File_" + $hash.Substring(0, 32)
    if (-not $Id) { $Id = "Payload_" + $hash.Substring(0, 32) }
    $sourceXml = [System.Security.SecurityElement]::Escape($source)
    $remove = if ($CleanFolder) { '<RemoveFolder On="uninstall" />' } else { '' }

    # Per-user component key paths must be in HKCU (ICE38). Files still belong to the MSI.
    @"
    <Component Id="$componentId" Guid="$guid">
      <File Id="$Id" Source="$sourceXml" />
      $remove
      <RegistryValue Root="HKCU" Key="Software\DeskSwitcheroo\MSI\Files" Name="$componentId"
                     Type="integer" Value="1" KeyPath="yes" />
    </Component>
"@
    $script:componentRefs.Add("    <ComponentRef Id=`"$componentId`" />")
}

$componentRefs = [System.Collections.Generic.List[string]]::new()
$body = @(
    New-FileComponent -RelativePath 'DeskSwitcheroo.exe' -Id AppExecutable
    New-FileComponent -RelativePath 'VirtualDesktopAccessor.dll'
    New-FileComponent -RelativePath 'VERSION'
    New-FileComponent -RelativePath 'license.md'
)
foreach ($folder in 'fonts', 'locales', 'examples') {
    $pattern = @{ fonts = '*.ttf'; locales = '*.ini'; examples = '*.ini' }[$folder]
    $files = @(Get-ChildItem -LiteralPath (Join-Path $BuildDir $folder) -File -Filter $pattern | Sort-Object Name)
    if ($files.Count -eq 0) { throw "Missing MSI payload files in $folder" }
    $body += "<Directory Id=`"Payload_$folder`" Name=`"$folder`">"
    foreach ($file in $files) {
        $body += New-FileComponent -RelativePath "$folder/$($file.Name)" -CleanFolder:($file -eq $files[0])
    }
    $body += '</Directory>'
}

$temp = Join-Path ([IO.Path]::GetTempPath()) "DeskSwitcheroo-wix-$([guid]::NewGuid())"
New-Item $temp -ItemType Directory | Out-Null
$out = Join-Path $BuildDir 'DeskSwitcheroo_Setup.msi'
try {
    $include = Join-Path $temp 'payload.wxi'
    @('<Include xmlns="http://wixtoolset.org/schemas/v4/wxs">'; $body; '</Include>') |
        Set-Content -LiteralPath $include -Encoding utf8
    $refs = Join-Path $temp 'components.wxs'
    @('<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs"><Fragment><ComponentGroup Id="Payload">';
      $componentRefs; '</ComponentGroup></Fragment></Wix>') |
        Set-Content -LiteralPath $refs -Encoding utf8

    & $Wix build -arch x64 -o (Join-Path $temp 'DeskSwitcheroo_Setup.msi') `
        -d "MsiVersion=$msiVersion" -d "PayloadInclude=$include" `
        -d "AppIcon=$(Join-Path $root 'assets\desk_switcheroo.ico')" `
        (Join-Path $root 'installer\desk_switcheroo.wxs') $refs
    if ($LASTEXITCODE -ne 0) { throw "WiX build failed ($LASTEXITCODE)" }

    Copy-Item -LiteralPath (Join-Path $temp 'DeskSwitcheroo_Setup.msi') -Destination $out -Force
    Write-Host "MSI: $out" -ForegroundColor Green
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}
