# Desk Switcheroo quick installer for Windows x64. Installs the current-user MSI.
& {
    $ErrorActionPreference = 'Stop'
    $architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if ($env:OS -ne 'Windows_NT' -or $architecture -ne 'AMD64') {
        throw 'Desk Switcheroo quick install requires x64 Windows.'
    }
    if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
        throw 'Run this as the Windows user who will use Desk Switcheroo, not as SYSTEM.'
    }

    $repo = 'supermarsx/desk-switcheroo'
    $name = 'DeskSwitcheroo_Setup.msi'
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -Headers @{
        Accept = 'application/vnd.github+json'
        'User-Agent' = 'DeskSwitcheroo-QuickInstall'
    } -TimeoutSec 30
    $tag = [string]$release.tag_name
    if ($tag -cnotmatch '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' -or $release.draft -ne $false -or
        $release.prerelease -ne $false -or -not $release.published_at) {
        throw 'GitHub did not return a published stable Desk Switcheroo release.'
    }
    $asset = @($release.assets | Where-Object { $_.name -ceq $name })
    $url = "https://github.com/$repo/releases/download/$tag/$name"
    if ($asset.Count -ne 1 -or $asset[0].state -cne 'uploaded' -or $asset[0].browser_download_url -cne $url -or
        $asset[0].size -le 0 -or $asset[0].digest -cnotmatch '^sha256:([a-f0-9]{64})$') {
        throw 'The latest release does not provide a verifiable Desk Switcheroo MSI.'
    }
    $sha256 = ([string]$asset[0].digest).Substring(7)

    $work = Join-Path ([IO.Path]::GetTempPath()) ("DeskSwitcheroo-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work | Out-Null
    try {
        $msi = Join-Path $work $name
        Write-Host "Downloading Desk Switcheroo $tag..."
        Invoke-WebRequest -Uri $url -OutFile $msi -UseBasicParsing -TimeoutSec 120
        if ((Get-Item -LiteralPath $msi).Length -ne $asset[0].size -or
            (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash -ine $sha256) {
            throw 'The MSI does not match the published size and SHA-256. Nothing was installed.'
        }
        $arguments = '/i "{0}" /qn /norestart' -f $msi
        $installer = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') -ArgumentList $arguments -Wait -PassThru
        switch ($installer.ExitCode) {
            0 { Write-Host "Installed Desk Switcheroo $tag. Open it from the Start menu." }
            3010 { Write-Host "Installed Desk Switcheroo $tag. Restart Windows to finish." }
            default { throw "Windows Installer failed with exit code $($installer.ExitCode)." }
        }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
