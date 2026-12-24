# The pictures for noraz.ro/ncommander: the released program on real Windows,
# with real photos (tool/demo) and a small project folder.
param([string]$Exe, [string]$Out)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class S {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
"@
[S]::SetProcessDPIAware() | Out-Null
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Out = (Resolve-Path $Out).Path
try { Set-DisplayResolution -Width 1440 -Height 900 -Force -ErrorAction Stop } catch { Write-Host "resolution: $_" }
Start-Sleep -Seconds 3

$py = @'
import os, sys, shutil, glob, random, datetime, zipfile
src = sys.argv[1]
random.seed(4)
def at(p, d):
    t = datetime.datetime(*d).timestamp(); os.utime(p, (t, t))
os.makedirs(r'C:\Poze\2026', exist_ok=True)
for i, f in enumerate(sorted(glob.glob(os.path.join(src, '*.jpg')))):
    p = os.path.join(r'C:\Poze\2026', os.path.basename(f)); shutil.copy(f, p); at(p, (2026, 9, 3 + i, 9 + i, 7 * i % 60))
b = r'C:\Proiecte\pensiune'
for i, d in enumerate(['css', 'fonturi', 'galerie', 'inc', 'js', 'limbi']):
    os.makedirs(os.path.join(b, d), exist_ok=True)
def put(n, kb, d):
    p = os.path.join(b, n)
    with open(p, 'wb') as f: f.write(os.urandom(int(kb * 1024)))
    at(p, d)
for n, kb, d in [
    ('admin.php', 14.2, (2026, 12, 18, 21, 40)), ('camere.php', 9.7, (2026, 12, 20, 18, 5)), ('contact.php', 5.1, (2026, 11, 29, 10, 22)),
    ('favicon.ico', 4.2, (2026, 10, 11, 12, 0)), ('galerie.php', 7.8, (2026, 12, 20, 18, 31)), ('index.php', 12.4, (2026, 12, 21, 9, 14)),
    ('meniu iarna.pdf', 842, (2026, 12, 2, 16, 45)), ('oferta 2027.docx', 118, (2026, 12, 15, 11, 3)), ('preturi.xlsx', 36.5, (2026, 12, 15, 11, 20)),
    ('prezentare.mp4', 48200, (2026, 9, 27, 20, 10)), ('rezervari.csv', 61.3, (2026, 12, 22, 8, 30)), ('robots.txt', 0.2, (2026, 10, 11, 12, 1)),
    ('site-2026-12-20.zip', 15360, (2026, 12, 20, 19, 0)), ('style.css', 22.9, (2026, 12, 19, 23, 12))]: put(n, kb, d)
for i, d in enumerate(['css', 'fonturi', 'galerie', 'inc', 'js', 'limbi']): at(os.path.join(b, d), (2026, 12, 8 + 2 * i, 10 + i, 13 + 6 * i))
'@
$py | Out-File -Encoding utf8 (Join-Path $env:TEMP "demo.py")
python (Join-Path $env:TEMP "demo.py") (Resolve-Path "$PSScriptRoot\demo").Path

function Run {
  $p = Start-Process -FilePath $Exe -PassThru
  Start-Sleep -Seconds 9
  $p.Refresh()
  [S]::ShowWindow($p.MainWindowHandle, 3) | Out-Null
  [S]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
  Start-Sleep -Seconds 3
  $p
}
function Shot($name) {
  $a = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $bmp = New-Object System.Drawing.Bitmap $a.Width, $a.Height
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($a.Location, [System.Drawing.Point]::Empty, $a.Size)
  $bmp.Save((Join-Path $Out "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  $g.Dispose(); $bmp.Dispose()
  Write-Host "$name $($a.Width)x$($a.Height)"
}

# The first start writes the settings file; the panels are then set in it.
$p = Run
Stop-Process -Id $p.Id -Force
Start-Sleep -Seconds 2
$f = Join-Path (Split-Path $Exe) "Ncommander.json"
$j = Get-Content $f -Raw | ConvertFrom-Json -AsHashtable
$j.settings.lang = 'ro'; $j.settings.theme = 'light'; $j.settings.update = $false
$j.left = @{ tabs = @(@{ path = 'C:/Poze/2026' }); active = 0; view = 'grid' }
$j.right = @{ tabs = @(@{ path = 'C:/Proiecte/pensiune' }); active = 0; view = 'table' }
$j.activePanel = 0
$j | ConvertTo-Json -Depth 9 | Out-File -Encoding utf8NoBOM $f
$p = Run
$sh = New-Object -ComObject WScript.Shell
$sh.SendKeys("{HOME}{RIGHT}")
Start-Sleep -Seconds 4
Shot "site_panouri"
$sh.SendKeys("{F3}")
Start-Sleep -Seconds 4
Shot "site_vizualizare"
Stop-Process -Id $p.Id -Force
