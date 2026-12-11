# Exercise the real Windows Installer path on an isolated CI runner.
[CmdletBinding()]
param([string] $BuildDir = (Join-Path $PSScriptRoot '..\build'))
$ErrorActionPreference = 'Stop'
$BuildDir = (Resolve-Path -LiteralPath $BuildDir).Path
$msi = Join-Path $BuildDir 'DeskSwitcheroo_Setup.msi'
$install = Join-Path $env:LOCALAPPDATA 'DeskSwitcheroo'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'Desk Switcheroo.lnk'
$logDir = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }

if ((Test-Path -LiteralPath $install) -or (Test-Path -LiteralPath $shortcut)) {
    throw 'MSI smoke test requires a clean user profile. Refusing to modify an existing install.'
}

function Invoke-Msi([string] $Operation, [string] $Name) {
    $log = Join-Path $logDir "DeskSwitcheroo-msi-$Name.log"
    $process = Start-Process msiexec.exe -ArgumentList "$Operation `"$msi`" /qn /norestart /l*v `"$log`"" -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "msiexec $Name failed ($($process.ExitCode)); see $log" }
}

$installed = $false
try {
    Invoke-Msi '/i' 'install'
    $installed = $true
    $payload = @('DeskSwitcheroo.exe', 'VirtualDesktopAccessor.dll', 'VERSION', 'license.md')
    foreach ($folder in 'fonts', 'locales', 'examples') {
        $pattern = @{ fonts = '*.ttf'; locales = '*.ini'; examples = '*.ini' }[$folder]
        $payload += Get-ChildItem (Join-Path $BuildDir $folder) -File -Filter $pattern |
            ForEach-Object { "$folder/$($_.Name)" }
    }
    foreach ($file in $payload) {
        $expected = (Get-FileHash -LiteralPath (Join-Path $BuildDir $file)).Hash
        $actual = (Get-FileHash -LiteralPath (Join-Path $install $file)).Hash
        if ($actual -ne $expected) { throw "Wrong installed payload: $file" }
    }
    if (-not (Test-Path -LiteralPath $shortcut -PathType Leaf)) { throw 'Start menu shortcut is missing.' }

    $settings = Join-Path $install 'desk_switcheroo.ini'
    Set-Content -LiteralPath $settings -Value '[SmokeTest]' -NoNewline
    Invoke-Msi '/x' 'uninstall'
    $installed = $false
    foreach ($file in $payload) {
        if (Test-Path -LiteralPath (Join-Path $install $file)) { throw "Uninstall left packaged file: $file" }
    }
    if (Test-Path -LiteralPath $shortcut) { throw 'Uninstall left the Start menu shortcut.' }
    if ((Get-Content -Raw -LiteralPath $settings) -ne '[SmokeTest]') { throw 'Uninstall removed or changed settings.' }
    Remove-Item -LiteralPath $settings -Force
    Remove-Item -LiteralPath $install
    Write-Host "MSI install/uninstall verified for $($payload.Count) files; settings survived."
} finally {
    if ($installed) {
        try { Invoke-Msi '/x' 'cleanup' } catch { Write-Warning $_ }
    }
}
