"""Prepares what goes to noraz.ro/ncommander and to the GitHub release.

make_site.py <build> <date> <folder with the three packages>
  out/files/    packages with the version in their name
  out/site/     the page and version.json
  out/github/   version.json for the release (plain file names)
"""
import hashlib, json, os, shutil, sys

build, date, src = int(sys.argv[1]), sys.argv[2], sys.argv[3]
version = f"0.1.{build}"
# "win", not "windows": versions up to 195 must not find it (see updater.dart).
kinds = {"win": ("Ncommander-windows.zip", f"Ncommander-{version}-portabil.zip"),
         "installer": ("Ncommander-setup.exe", f"Ncommander-{version}-setup.exe"),
         "android": ("Ncommander-android.apk", f"Ncommander-{version}.apk")}
for d in ("files", "github"):
    os.makedirs(f"out/{d}", exist_ok=True)
shutil.copytree("site", "out/site", dirs_exist_ok=True)


def info(path, name):
    b = open(path, "rb").read()
    return {"file": name, "size": len(b), "sha256": hashlib.sha256(b).hexdigest()}


site = {"version": version, "build": build, "date": date}
hub = dict(site)
for k, (plain, named) in kinds.items():
    p = os.path.join(src, plain)
    shutil.copy(p, f"out/files/{named}")
    site[k] = info(p, f"files/{named}")
    hub[k] = info(p, plain)
for where, data in (("site", site), ("github", hub)):
    with open(f"out/{where}/version.json", "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)

page = open("out/site/index.html", encoding="utf-8").read()
d = date.split("-")
for k, v in {"VERSION": version, "DATE": f"{d[2]}.{d[1]}.{d[0]}",
             "SETUP": kinds["installer"][1], "ZIP": kinds["win"][1], "APK": kinds["android"][1],
             "SETUP_MB": str(round(site["installer"]["size"] / 1e6)), "ZIP_MB": str(round(site["win"]["size"] / 1e6)),
             "APK_MB": str(round(site["android"]["size"] / 1e6))}.items():
    page = page.replace("{{" + k + "}}", v)
assert "{{" not in page, "placeholder left in the page"
open("out/site/index.html", "w", encoding="utf-8").write(page)
print(json.dumps(site, indent=2))
