# Reproduces an update the way a person does it: the "Restart" button, or
# impatient double clicks. Prints what happens every second.
param([string]$Setup, [string]$Mode, [string]$Out, [int]$Build = 0)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public class U {
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern void mouse_event(uint f, uint x, uint y, uint d, UIntPtr e);
  public static void Click(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(60); mouse_event(2,0,0,0,UIntPtr.Zero); System.Threading.Thread.Sleep(40); mouse_event(4,0,0,0,UIntPtr.Zero); System.Threading.Thread.Sleep(60); }
}
"@
New-Item -ItemType Directory -Force $Out | Out-Null
function Shot($name) {
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $m = New-Object System.Drawing.Bitmap $b.Width, $b.Height
  $g = [System.Drawing.Graphics]::FromImage($m); $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
  $m.Save((Join-Path (Resolve-Path $Out) "lab_${Mode}_$name.png")); $g.Dispose(); $m.Dispose()
}
$dir = 'C:\nc_lab'
Start-Process $Setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=$dir" -Wait
function State($t) {
  $p = Get-CimInstance Win32_Process -Filter "Name='Ncommander.exe'" | ForEach-Object { $h = (Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue).MainWindowHandle; "[$($_.ProcessId) win=$h $($_.CommandLine -replace 'C:\\\\?nc_lab','~')]" }
  $v = if (Test-Path "$dir\Ncommander.exe") { (Get-Item "$dir\Ncommander.exe").VersionInfo.ProductVersion } else { 'MISSING' }
  $u = (Get-ChildItem "$dir\update" -ErrorAction SilentlyContinue | ForEach-Object Name) -join ','
  Write-Host ("{0,3}s exe={1} so={2} dll={3} update=({4}) {5}" -f $t, $v, (Test-Path "$dir\data\app.so"), (Test-Path "$dir\flutter_windows.dll"), $u, ($p -join ' '))
}
$old = (Get-Item "$dir\Ncommander.exe").VersionInfo.ProductVersion
Write-Host "=== $Mode, installed $old"
if ($Build -and [int]($old -replace '^0\.1\.(\d+).*', '$1') -lt 196) { Write-Host 'OK    versions before 196 stay as they are (weaker update)'; exit 0 }
Start-Process "$dir\Ncommander.exe"
Start-Sleep -Seconds 1
$h = (Get-Process Ncommander).MainWindowHandle
for ($i = 0; $i -lt 100 -and -not (Test-Path "$dir\update\ready.json"); $i++) {
  if ($i -eq 2) { [U]::ShowWindow((Get-Process Ncommander | Select-Object -First 1).MainWindowHandle, 3) | Out-Null }
  Start-Sleep -Milliseconds 500
}
Start-Sleep -Milliseconds 900
Shot 'ready'
State 0
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
if ($Mode -eq 'quickclose') {
  Get-Process Ncommander | ForEach-Object { $_.CloseMainWindow() | Out-Null }; Start-Sleep -Seconds 1
  Start-Process "$dir\Ncommander.exe"
} else {
  foreach ($y in 22, 30, 38, 46, 54, 62) {
    if (@(Get-CimInstance Win32_Process -Filter "Name='Ncommander.exe'" | Where-Object CommandLine -match 'apply').Count) { break }
    [U]::Click($wa.Left + $wa.Width / 2 + 180, $wa.Bottom - $y)
    Start-Sleep -Milliseconds 350
  }
}
Shot 'clicked'
for ($t = 1; $t -le 45; $t++) {
  if ($Mode -like 'impatient*' -and $t -in 2, 3, 4, 6, 9) { if (Test-Path "$dir\Ncommander.exe") { try { Start-Process "$dir\Ncommander.exe" } catch { Write-Host "start failed: $_" } } else { Write-Host 'nothing to start' } }
  State $t
  Start-Sleep -Milliseconds 850
}
Shot 'end'
Get-Process Ncommander -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 1
Start-Process "$dir\Ncommander.exe" -ErrorAction Continue
Start-Sleep -Seconds 8
State 99
Shot 'again'
Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='Application Error','Windows Error Reporting'} -MaxEvents 4 -ErrorAction SilentlyContinue | Where-Object Message -match 'Ncommander' | ForEach-Object { Write-Host ($_.Message -replace "`r?`n",' ').Substring(0,400) }
if (Test-Path "$dir\update.log") { Get-Content "$dir\update.log" | ForEach-Object { Write-Host "  log $_" } }
if ($Build) {
  $new = (Get-Item "$dir\Ncommander.exe").VersionInfo.ProductVersion
  $win = @(Get-Process Ncommander -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }).Count
  if ($new -notlike "0.1.$Build*" -or -not $win) { Write-Host "::error::$Mode`: $old became $new, windows: $win"; exit 1 }
  Write-Host "OK    $Mode`: $old updated itself to $new"
}
exit 0
