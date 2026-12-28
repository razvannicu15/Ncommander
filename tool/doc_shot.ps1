# Documents as the program shows them on real Windows (thumbnails and F3),
# for visual review.
param([string]$Exe, [string]$Out)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class S {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint type);
  static void Put(byte vk, bool up) { keybd_event(vk, (byte)MapVirtualKey(vk, 0), up ? 2u : 0u, UIntPtr.Zero); System.Threading.Thread.Sleep(40); }
  public static void Keys(params byte[] k) { foreach (var x in k) Put(x, false); for (int i = k.Length - 1; i >= 0; i--) Put(k[i], true); }
}
"@
[S]::SetProcessDPIAware() | Out-Null
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Out = (Resolve-Path $Out).Path
try { Set-DisplayResolution -Width 1440 -Height 900 -Force -ErrorAction Stop } catch { Write-Host "resolution: $_" }
Start-Sleep -Seconds 3

$py = @'
import os, sys, datetime, math, io, random
from PIL import Image
b = r'C:\Documente'; os.makedirs(b, exist_ok=True); f = lambda n: os.path.join(b, n); photo = sys.argv[1]
from docx import Document
from docx.shared import Cm, Pt, RGBColor
d = Document(); d.sections[0].header.paragraphs[0].text = 'Pensiunea\tOferta 2027'
d.add_heading('Oferta pentru sezonul 2027', 0)
p = d.add_paragraph('Prezentăm '); p.add_run('tarifele și condițiile').bold = True; p.add_run(' pentru sezonul următor. Prețurile includ micul dejun, parcarea și accesul la grădină.')
d.add_picture(photo, width=Cm(12)); d.add_heading('Tarife', 1)
t = d.add_table(rows=1, cols=3); t.style = 'Light Grid Accent 1'
for c, s in zip(t.rows[0].cells, ('Cameră', 'Weekend', 'În timpul săptămânii')): c.text = s
for r in (('Dublă', '320 lei', '260 lei'), ('Triplă', '410 lei', '340 lei'), ('Apartament', '560 lei', '470 lei')):
    for c, s in zip(t.add_row().cells, r): c.text = s
for k in range(4):
    d.add_heading('Condiții %d' % (k + 1), 1)
    for _ in range(4): d.add_paragraph('Rezervarea se confirmă cu un avans de 30%. Anularea este gratuită cu cel puțin șapte zile înainte de sosire, iar avansul se returnează integral în contul din care a fost plătit.')
d.save(f('Oferta 2027.docx'))
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill
from openpyxl.chart import BarChart, Reference
w = Workbook(); s = w.active; s.title = 'Venituri'; s.append(['Luna', 'Venit', 'Cheltuieli', 'Rest'])
for m, a, c in zip('Ianuarie Februarie Martie Aprilie Mai Iunie Iulie August'.split(), (5200, 5100, 5450, 5900, 7600, 9800, 12400, 13100), (4100, 3875, 4630, 3990, 4210, 5200, 6100, 6300)): s.append([m, a, c, a - c])
for c in s[1]: c.font = Font(bold=True, color='FFFFFF'); c.fill = PatternFill('solid', fgColor='2F6FD6')
for r in s.iter_rows(min_row=2, min_col=2, max_col=4):
    for c in r: c.number_format = '#,##0.00 "lei"'
for c, x in zip('ABCD', (14, 16, 16, 16)): s.column_dimensions[c].width = x
g = BarChart(); g.title = 'Venituri pe luni'; g.add_data(Reference(s, min_col=2, max_col=3, min_row=1, max_row=9), titles_from_data=True); g.set_categories(Reference(s, min_col=1, min_row=2, max_row=9)); g.width = 16; g.height = 9; s.add_chart(g, 'F2')
q = w.create_sheet('Camere'); q.append(['Cameră', 'Locuri'])
for i in range(1, 60): q.append(['Camera %d' % i, 2 + i % 3])
w.save(f('Buget.xlsx'))
import xlwt
o = xlwt.Workbook(); h = o.add_sheet('Clienti'); st = xlwt.easyxf('font: bold on; pattern: pattern solid, fore_colour light_green')
for c, x in enumerate(('Nume', 'Oraș', 'Nopți')): h.write(0, c, x, st)
for i in range(1, 40): h.write(i, 0, 'Client %d' % i); h.write(i, 1, ('Cluj', 'Turda', 'Dej')[i % 3]); h.write(i, 2, i % 6 + 1)
o.save(f('Clienti vechi.xls'))
from pptx import Presentation
from pptx.util import Inches
pr = Presentation(); pr.slide_width = Inches(13.333); pr.slide_height = Inches(7.5)
a = pr.slides.add_slide(pr.slide_layouts[0]); a.shapes.title.text = 'Planul pentru 2027'; a.placeholders[1].text = 'Pensiune, grădină, site nou'
z = pr.slides.add_slide(pr.slide_layouts[6]); z.shapes.add_picture(photo, 0, 0, width=pr.slide_width)
z = pr.slides.add_slide(pr.slide_layouts[1]); z.shapes.title.text = 'Pași'; z.placeholders[1].text = 'Renovare\nFotografii noi\nRezervări online'
pr.save(f('Prezentare.pptx'))
open(f('Nota.rtf'), 'w').write(r'{\rtf1\ansi{\fonttbl{\f0 Calibri;}}\f0\fs36\b Nota de receptie\b0\par\fs24 Marfa a fost primita complet.\par}')
open(f('Sigla.eps'), 'w').write('%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 400 260\n0.1 0.35 0.6 setrgbcolor 20 20 360 220 rectfill 1 0.8 0.3 setrgbcolor 130 130 70 0 360 arc fill 1 setgray /Helvetica-Bold findfont 40 scalefont setfont 215 115 moveto (norAz) show showpage\n')
'@
$py | Out-File -Encoding utf8 (Join-Path $env:TEMP "docs.py")
python -m pip install -q python-docx python-pptx openpyxl xlwt pillow 2>$null
python (Join-Path $env:TEMP "docs.py") (Resolve-Path "$PSScriptRoot\demo\Canazei.jpg").Path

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
$j.left = @{ tabs = @(@{ path = 'C:/Documente' }); active = 0; view = 'grid' }
$j.right = @{ tabs = @(@{ path = 'C:/Documente' }); active = 0; view = 'table' }
$j.activePanel = 0
$j | ConvertTo-Json -Depth 9 | Out-File -Encoding utf8NoBOM $f
$p = Run
$sh = New-Object -ComObject WScript.Shell
$sh.SendKeys("{HOME}{RIGHT}")
Start-Sleep -Seconds 4
Shot "doc_1_grid"
# In name order: Buget, Clienti vechi, Nota, Oferta, Prezentare, Sigla.
$sh.SendKeys("{F3}"); Start-Sleep -Seconds 3; Shot "doc_2_xlsx"
$sh.SendKeys("{RIGHT}"); Start-Sleep -Seconds 2; Shot "doc_3_xls"
$sh.SendKeys("{RIGHT}"); Start-Sleep -Seconds 2; Shot "doc_4_rtf"
$sh.SendKeys("{RIGHT}"); Start-Sleep -Seconds 2; Shot "doc_5_docx"
$sh.SendKeys("{PGDN}"); Start-Sleep -Seconds 1; $sh.SendKeys("{+}{+}{+}"); Start-Sleep -Seconds 2; Shot "doc_6_docx_zoom"
$sh.SendKeys("{RIGHT}"); Start-Sleep -Seconds 2; Shot "doc_7_pptx"
$sh.SendKeys("{RIGHT}"); Start-Sleep -Seconds 2; Shot "doc_8_eps"
$sh.SendKeys("{ESC}"); Start-Sleep -Seconds 1
$sh.SendKeys("{HOME}{RIGHT}{RIGHT}{RIGHT}{RIGHT}"); Start-Sleep -Seconds 1; [S]::Keys(0x11, 0x51); Start-Sleep -Seconds 3; Shot "doc_9_preview"
Stop-Process -Id $p.Id -Force
