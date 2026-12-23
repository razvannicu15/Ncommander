# After publishing: the previous version is installed, finds the new one
# online by itself and becomes it at the next start.
param([string]$Setup, [int]$Build, [string]$Out)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
function Shot($name) {
  New-Item -ItemType Directory -Force $Out | Out-Null
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $m = New-Object System.Drawing.Bitmap $b.Width, $b.Height
  $g = [System.Drawing.Graphics]::FromImage($m); $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
  $m.Save((Join-Path (Resolve-Path $Out) "$name.png")); $g.Dispose(); $m.Dispose()
}
$dir = 'C:\nc_online'
Start-Process $Setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=$dir" -Wait
$old = (Get-Item "$dir\Ncommander.exe").VersionInfo.ProductVersion
Write-Host "installed: $old, published: 0.1.$Build"
Start-Process "$dir\Ncommander.exe"
$ok = $false
for ($i = 0; $i -lt 120; $i++) { if (Test-Path "$dir\update\ready.json") { $ok = $true; break }; Start-Sleep -Seconds 1 }
Shot 'win_20_update'
if (-not $ok) { Write-Host '::error::the new version was not downloaded'; Get-ChildItem $dir -Recurse -Depth 1 | Select-Object FullName; exit 1 }
Write-Host "downloaded after $i s: $(Get-Content "$dir\update\ready.json")"
Get-Process Ncommander | Stop-Process -Force
Start-Sleep -Seconds 2
Start-Process "$dir\Ncommander.exe"
Start-Sleep -Seconds 12
$new = (Get-Item "$dir\Ncommander.exe").VersionInfo.ProductVersion
$run = Get-Process Ncommander -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq "$dir\Ncommander.exe" }
Shot 'win_21_updated'
Write-Host "now: $new, running: $([bool]$run)"
Get-Process Ncommander -ErrorAction SilentlyContinue | Stop-Process -Force
if ($new -notlike "0.1.$Build*" -or -not $run) { Write-Host '::error::the update did not go in'; exit 1 }
Write-Host 'OK    the old version updated itself from the internet'
exit 0
