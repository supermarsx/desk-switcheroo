$ErrorActionPreference = 'Stop'

$dest = Join-Path $env:RUNNER_TEMP 'desk uninstall fixture'
$fonts = Join-Path $dest 'fonts'
New-Item -ItemType Directory -Force $fonts | Out-Null
$sentinels = @((Join-Path $dest 'unrelated.txt'), (Join-Path $fonts 'unrelated.txt'))
foreach ($path in $sentinels) { [IO.File]::WriteAllText($path, 'keep me') }
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Get-ItemProperty $runKey -Name DeskSwitcheroo -ErrorAction SilentlyContinue) {
  throw 'Unexpected existing Desk Switcheroo startup entry'
}
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Desk Switcheroo'
$redirected = Join-Path $menu 'Desk Switcheroo.lnk'
$owned = Join-Path $menu 'Uninstall.lnk'
if ((Test-Path -LiteralPath $redirected) -or (Test-Path -LiteralPath $owned)) {
  throw 'Unexpected existing Desk Switcheroo shortcut'
}
$portable = Join-Path $env:RUNNER_TEMP 'other copy\DeskSwitcheroo.exe'
try {
  $setup = Start-Process -FilePath (Resolve-Path build/DeskSwitcheroo_Setup.exe) -ArgumentList "/S /D=$dest" -Wait -PassThru
  if ($setup.ExitCode -ne 0 -or !(Test-Path (Join-Path $dest 'DeskSwitcheroo.exe'))) { throw 'Setup failed' }
  New-Item -Path $runKey -Force | Out-Null
  Set-ItemProperty $runKey -Name DeskSwitcheroo -Value $portable
  $shell = New-Object -ComObject WScript.Shell
  foreach ($link in @($owned,$redirected)) {
    if (!(Test-Path -LiteralPath $link)) { throw "Missing installed shortcut: $link" }
  }
  $s = $shell.CreateShortcut($redirected)
  $s.TargetPath = $env:ComSpec
  $s.Save()
  $linkHash = (Get-FileHash -LiteralPath $redirected).Hash
  $uninstall = Start-Process -FilePath (Join-Path $dest 'Uninstall.exe') -ArgumentList '/S' -Wait -PassThru
  if ($uninstall.ExitCode -ne 0) { throw "Uninstall failed: $($uninstall.ExitCode)" }
  if (Test-Path -LiteralPath $owned) { throw 'Owned shortcut was not removed' }
  if ((Get-FileHash -LiteralPath $redirected -ErrorAction Stop).Hash -ne $linkHash) { throw 'Redirected shortcut changed' }
  foreach ($path in $sentinels) {
    if ([IO.File]::ReadAllText($path) -cne 'keep me') { throw "User file was changed: $path" }
  }
  foreach ($file in 'DeskSwitcheroo.exe', 'VirtualDesktopAccessor.dll', 'VERSION') {
    if (Test-Path -LiteralPath (Join-Path $dest $file)) { throw "Owned file was not removed: $file" }
  }
  if ((Get-ItemPropertyValue $runKey -Name DeskSwitcheroo) -cne $portable) { throw 'Portable startup target was changed' }
} finally {
  Remove-Item -LiteralPath $redirected -ErrorAction SilentlyContinue
  Remove-ItemProperty $runKey -Name DeskSwitcheroo -ErrorAction SilentlyContinue
}
