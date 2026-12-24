# Run only on a fresh, disposable GitHub-hosted Windows runner.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $env:RUNNER_OS -cne 'Windows' -or -not $env:RUNNER_TEMP) {
  throw 'This fixture requires a disposable GitHub-hosted Windows runner.'
}

$root = Join-Path $env:RUNNER_TEMP ('desk upgrade fixture ' + [Guid]::NewGuid().ToString('N'))
$dest = Join-Path $root 'shared folder'
$app = Join-Path $dest 'DeskSwitcheroo.exe'
$uninstaller = Join-Path $dest 'Uninstall.exe'
$versionFile = Join-Path $dest 'VERSION'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Desk Switcheroo'
$mainLink = Join-Path $menu 'Desk Switcheroo.lnk'
$desktopLink = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Desk Switcheroo.lnk'
$registered = 'HKLM:\Software\WOW6432Node\DeskSwitcheroo'
$uninstallKey = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\DeskSwitcheroo'
if ((Test-Path $menu) -or (Test-Path $desktopLink) -or (Test-Path $registered) -or
    (Test-Path $uninstallKey) -or
    (Get-ItemProperty $runKey -Name DeskSwitcheroo -ErrorAction SilentlyContinue)) {
  throw 'Unexpected prior Desk Switcheroo state on the runner.'
}
New-Item -ItemType Directory -Path $dest -Force | Out-Null

function Get-Setup([string] $Version, [string] $Sha256) {
  $setupFile = Join-Path $root "setup-$Version.exe"
  $uri = "https://github.com/supermarsx/desk-switcheroo/releases/download/v$Version/DeskSwitcheroo_Setup.exe"
  Invoke-WebRequest -Uri $uri -OutFile $setupFile -TimeoutSec 60
  if ((Get-FileHash -LiteralPath $setupFile -Algorithm SHA256).Hash -ine $Sha256) {
    throw "Unexpected Setup EXE digest for v$Version"
  }
  return $setupFile
}

function Invoke-Setup([string] $SetupFile, [string] $Arguments, [string] $ExpectedVersion) {
  $setup = Start-Process -FilePath $SetupFile -ArgumentList $Arguments -Wait -PassThru
  if ($setup.ExitCode -ne 0) { throw "Setup failed: $($setup.ExitCode)" }
  if (!(Test-Path -LiteralPath $app) -or !(Test-Path -LiteralPath $uninstaller) -or
      ([IO.File]::ReadAllText($versionFile).Trim() -cne $ExpectedVersion)) {
    throw "v$ExpectedVersion did not install its payload in the fixture."
  }
  if ((Get-ItemPropertyValue $registered -Name InstallDir) -ine $dest -or
      (Get-ItemPropertyValue $uninstallKey -Name UninstallString).Trim('"') -ine $uninstaller) {
    throw 'The registered install or uninstall path escaped the fixture.'
  }
}

$oldSetup = Get-Setup '26.27' '473c23c2c331c29148928407b3986a1d6fc74835db95dd60365ac4bcce283eaf'
$newSetup = Get-Setup '26.28' '388caffabdfd7af43d6d15284127d1395598c45c002e573adc4548b9510cd84b'
Invoke-Setup $oldSetup "/S /D=$dest" '26.27'
$oldHash = (Get-FileHash -LiteralPath $uninstaller).Hash

$fonts = Join-Path $dest 'fonts'
New-Item -ItemType Directory -Path $fonts -Force | Out-Null
$sentinels = @{}
foreach ($relative in 'unrelated.txt', 'fonts\unrelated.txt', 'sample-user-settings.json') {
  $path = Join-Path $dest $relative
  [IO.File]::WriteAllText($path, "Preserve $relative")
  $sentinels[$path] = (Get-FileHash -LiteralPath $path).Hash
}
function Assert-Sentinels([string] $Stage) {
  foreach ($path in $sentinels.Keys) {
    if ((Get-FileHash -LiteralPath $path).Hash -cne $sentinels[$path]) {
      throw "$Stage changed a user file: $path"
    }
  }
}

$shell = New-Object -ComObject WScript.Shell
$redirected = @{ }
foreach ($path in @($mainLink, $desktopLink)) {
  if (!(Test-Path -LiteralPath $path)) { throw "Prior setup did not create $path" }
  $link = $shell.CreateShortcut($path)
  $link.TargetPath = $env:ComSpec
  $link.Arguments = '/d /c exit 0'
  $link.Save()
  $redirected[$path] = (Get-FileHash -LiteralPath $path).Hash
}
$newStartupTarget = Join-Path $root 'other copy\DeskSwitcheroo.exe'
Set-ItemProperty $runKey -Name DeskSwitcheroo -Value $newStartupTarget

# Use the registered location, as an ordinary silent upgrade would.
Invoke-Setup $newSetup '/S' '26.28'
if ((Get-FileHash -LiteralPath $uninstaller).Hash -ceq $oldHash) {
  throw 'The legacy uninstaller was not replaced. It must not be run.'
}
Assert-Sentinels 'Setup upgrade'
$changed = @()
foreach ($path in $redirected.Keys) {
  if (!(Test-Path -LiteralPath $path) -or (Get-FileHash -LiteralPath $path).Hash -cne $redirected[$path]) {
    $changed += [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($path)) + '/' + [IO.Path]::GetFileName($path)
  }
}
if ((Get-ItemPropertyValue $runKey -Name DeskSwitcheroo -ErrorAction SilentlyContinue) -cne $newStartupTarget) {
  $changed += 'Desk Switcheroo startup value'
}

# Never execute the original uninstaller, even for fixture cleanup.
$current = Start-Process -FilePath $uninstaller -ArgumentList '/S' -Wait -PassThru
if ($current.ExitCode -ne 0 -or (Test-Path -LiteralPath $app) -or (Test-Path -LiteralPath $versionFile)) {
  throw 'The replacement uninstaller did not remove the installed app.'
}
Assert-Sentinels 'Replacement uninstall'
Write-Host 'The upgrade replaced the old uninstaller. Both steps preserved all fixture files.'
if ($changed.Count) {
  Write-Warning "The published setup overwrote customized entries during upgrade: $($changed -join ', ')"
} else {
  Write-Host 'The published setup preserved the customized entries during upgrade.'
}
