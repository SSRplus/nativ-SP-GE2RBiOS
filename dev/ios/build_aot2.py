#!/usr/bin/env python3
"""ATTACK ON TITAN 2 (PCSG01102) as an iOS app, from the player's own copy, on a Mac runner
(.github/workflows/aot2iOS.yml):

  build_aot2.py --firmware <folder with PSVUPDAT.PUP, PSP2UPDAT.PUP> --game <folder with app/PCSG01102 [patch/PCSG01102]>
                 --out <folder> [--data all|core|none] [--release <tag>] [--force]

Output: <out>/AOT2.ipa -- the host and the code recompiled from the copy, no game files -- and the data the app reads
from its Documents folder, as zips each under GitHub's release-asset limit:
  aot2-data-core.zip      launch.txt, the memory images, the system fonts, the manifests (changes with every build)
  aot2-data-gameNN.zip    the decrypted game files (the same from build to build: --data core skips them)
--release: each zip (and the IPA) uploaded to that draft release with gh, then deleted (a runner's disk is small)."""
import argparse
import glob
import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "pipeline"))
sys.path.insert(0, os.path.join(ROOT, "decrypt"))

TITLE = "PCSG01102"
VOLUME = 1500 * 1000 * 1000   # a zip's contents at most (a release asset must stay under 2 GiB)
PART = 700 * 1000 * 1000      # a bigger file travels in pieces of this size (ios_app.m joins them)
BUNDLE_ID = "com.nativ.aot2"


def say(s): print(s, flush=True)


def die(s):
    say(f"::error::{s}"); sys.exit(1)


def vita(*words, ok_codes=(0,), env=None):
    say(f"::group::vitarecomp {words[0]}")
    r = subprocess.run([sys.executable, os.path.join(ROOT, "pipeline", "vitarecomp.py"), *words], env=env)
    say("::endgroup::")
    if r.returncode not in ok_codes: die(f"vitarecomp {words[0]} failed ({r.returncode})")


def find_file(root, name):
    for d, _s, names in os.walk(root):
        for n in names:
            if n.lower() == name.lower(): return os.path.join(d, n)
    return None


def firmware(folder):
    main = find_file(folder, "PSVUPDAT.PUP"); fonts = find_file(folder, "PSP2UPDAT.PUP")
    if not main: die("firmware.zip has no PSVUPDAT.PUP")
    vita("firmware", main)
    # the system fonts (libpgf draws the game's text with them): the sa0 partition, usually in PSP2UPDAT.PUP
    from vitadecrypt import pup, fat16
    for f in (fonts, main):
        if not f: continue
        try:
            data = open(f, "rb").read()
            _info, records = pup.parse_pup(data)
            pup._PARTITIONS = ("sa0",)
            images = pup.assemble_partition_images(data, records)
            if "sa0" not in images: say(f"{os.path.basename(f)}: no sa0 partition"); continue
            out = os.path.join(os.path.dirname(f), "sa0_out")
            fat16.FAT16Image(images["sa0"]).extract_all(out)
            vita("fonts", out)
            return
        except Exception as e:   # (reported, and the next file tried)
            say(f"::warning::system fonts from {os.path.basename(f)}: {type(e).__name__}: {e}")
        finally:
            pup._PARTITIONS = ("os0", "vs0")
    say("::warning::no system fonts came out of the firmware files: text drawn with the console's fonts may be missing")


def game_folders(root):
    """{"game": folder, "update": folder} of TITLE under root, by each copy's param.sfo"""
    found = {}
    for d, sub, _n in os.walk(root):
        if not os.path.isfile(os.path.join(d, "sce_sys", "param.sfo")): continue
        sub[:] = []
        r = subprocess.run([sys.executable, os.path.join(ROOT, "pipeline", "packs.py"), "info", d], capture_output=True, text=True,
                           env=dict(os.environ, PYTHONPATH=os.path.join(ROOT, "decrypt")))
        w = r.stdout.split()
        if r.returncode or len(w) < 2 or w[1] != TITLE: say(f"skipped {os.path.relpath(d, root)}: {r.stdout.strip() or r.stderr.strip()}"); continue
        if w[0] in ("game", "update"): found[w[0]] = d
    return found


def add_game(root, library):
    found = game_folders(root)
    if "game" not in found: die(f"game.zip has no {TITLE} game folder (expected .../app/{TITLE}/sce_sys/param.sfo)")
    W = os.path.join(library, "decrypted", TITLE)
    lic = []
    if not os.path.isfile(os.path.join(found["game"], "sce_sys", "package", "work.bin")):
        wb = find_file(root, "work.bin")
        if not wb: die("no work.bin in game.zip")
        lic = ["--license", wb]
    # (--no-build: kept only -- that exit status is 1; what must exist is checked)
    vita("add", found["game"], "--no-build", *lic, ok_codes=(0, 1))
    if not os.path.isfile(os.path.join(W, "app0", "eboot.bin.elf")): die("the game did not decrypt (see the log above: work.bin must belong to this copy)")
    shutil.rmtree(found["game"], ignore_errors=True)
    if "update" in found:
        vita("add", found["update"], "--no-build", ok_codes=(0, 1))
        if not os.path.isdir(os.path.join(W, "patch0")): die("the update did not decrypt")
        shutil.rmtree(found["update"], ignore_errors=True)


def build_binary(v):
    g = v.Game(TITLE, "build")
    out = os.path.join(g.OUT, "ios", "AOT2")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    srcs = sorted(glob.glob(os.path.join(glob.escape(os.path.join(v.PACKS, g.PACK)), "*.c")))
    env = dict(os.environ, TARGET="ios", RECOMP_GAME_ADDRS=g.GAME_ADDRS, RECOMP_PACK_SOURCES=os.pathsep.join(srcs))
    env.pop("RECOMP_RUN_ENV", None)   # (the settings travel in the data's launch.txt)
    say("::group::compile for iOS")
    r = subprocess.run([sys.executable, os.path.join(ROOT, "runtime", "build.py"), os.path.join(g.OUT, g.BASE), out]
                       + [os.path.join(g.OUT, "mod_" + m) for m in g.ALL], env=env)
    say("::endgroup::")
    if r.returncode or not os.path.isfile(out): die("the iOS build failed")
    return g, out


def images_of(g):
    names = [g.BASE + ".img"] + [m + ".img" for m in g.ALL]
    for n in names:
        if not os.path.isfile(os.path.join(g.OUT, n)): die(f"{n} was not made")
    return names


def build_id(g, exe):
    h = hashlib.sha256()
    for f in [exe] + [os.path.join(g.OUT, n) for n in images_of(g)]:
        with open(f, "rb") as fh:
            for b in iter(lambda: fh.read(1 << 20), b""): h.update(b)
    return h.hexdigest()[:20]


def make_ipa(g, exe, bid, out, toolchain):
    work = os.path.join(out, "ipa"); app = os.path.join(work, "Payload", "AOT2.app")
    shutil.rmtree(work, ignore_errors=True); os.makedirs(app)
    shutil.copyfile(exe, os.path.join(app, "AOT2")); os.chmod(os.path.join(app, "AOT2"), 0o755)
    subprocess.run(["xcrun", "strip", "-S", os.path.join(app, "AOT2")], check=True)   # (debug info only: crash reports keep names)
    icons = []
    src = os.path.join(ROOT, "assets", "brand", "png", "icon-macos-512.png")
    if os.path.isfile(src):
        for name, px in (("Icon60@2x.png", 120), ("Icon60@3x.png", 180), ("Icon76@2x~ipad.png", 152)):
            if subprocess.run(["sips", "-z", str(px), str(px), src, "--out", os.path.join(app, name)], capture_output=True).returncode == 0: icons.append(name)
    land = ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"]
    info = {
        "CFBundleIdentifier": BUNDLE_ID, "CFBundleExecutable": "AOT2", "CFBundleName": "AOT2", "CFBundleDisplayName": "AOT2",
        "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0", "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": os.environ.get("GITHUB_RUN_NUMBER", "1"), "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "MinimumOSVersion": "15.0", "UIDeviceFamily": [1, 2], "LSRequiresIPhoneOS": True,
        "UIRequiredDeviceCapabilities": ["arm64", "metal"], "UILaunchScreen": {}, "UIRequiresFullScreen": True,
        "UIStatusBarHidden": True, "UISupportedInterfaceOrientations": land, "UISupportedInterfaceOrientations~ipad": land,
        "UIFileSharingEnabled": True, "LSSupportsOpeningDocumentsInPlace": True, "GCSupportsControllerUserInteraction": True,
        "NSCameraUsageDescription": "The game may use the camera.", "NSMicrophoneUsageDescription": "The game may use the microphone.",
        "NSMotionUsageDescription": "The game may use motion controls.", "NSLocalNetworkUsageDescription": "The game's local multiplayer.",
        "NativBuildID": bid, "NativDataPrefix": "aot2", "NativAppTitle": "ATTACK ON TITAN 2 — Nativ (PCSG01102)",
    }
    if icons: info["CFBundleIcons"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["Icon60", "Icon76"]}}
    with open(os.path.join(app, "Info.plist"), "wb") as f: plistlib.dump(info, f, fmt=plistlib.FMT_BINARY)
    with open(os.path.join(app, "PkgInfo"), "w") as f: f.write("APPL????")
    lic = os.path.join(app, "licenses"); os.makedirs(lic)
    for n in ("LICENSE", "THIRD_PARTY.md"): shutil.copyfile(os.path.join(ROOT, n), os.path.join(lic, n))
    for lib in ("SDL3", "spirv-cross", "ffmpeg"):
        d = os.path.join(toolchain, lib, "share", "licenses")
        if os.path.isdir(d): shutil.copytree(d, os.path.join(lic, lib), dirs_exist_ok=True)
    # ad-hoc signed with the entitlements the game needs: the 4 GB guest address space and the larger memory limit
    ent = os.path.join(ROOT, "runtime", "platform", "ios", "entitlements.plist")
    subprocess.run(["codesign", "-f", "-s", "-", "--entitlements", ent, "--generate-entitlement-der", app], check=True)
    ipa = os.path.join(out, "AOT2.ipa")
    if os.path.exists(ipa): os.remove(ipa)
    with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
        for d, _s, names in os.walk(work):
            for n in names:
                p = os.path.join(d, n); z.write(p, os.path.relpath(p, work))
    shutil.rmtree(work)
    return ipa


def launch_text(v, g):
    import apk
    env = [tuple(w.partition("=")[::2]) for w in g.RUN_ENV.split() if "=" in w]
    env += [(k, val) for k, val in v.play_fixed_env(g, "$FILES/shaders.txt") if k != "RECOMP_ICON"]
    if g.MODS: env.append(("RECOMP_MODULES", ",".join(f"$FILES/{m}.img" for m in g.MODS)))
    if g.LMODS: env.append(("RECOMP_LOAD_MODULES", ";".join(f"{g.LPATH[m]}=$FILES/{m}.img" for m in g.LMODS)))
    return apk.launch_text([f"$FILES/{g.BASE}.img", g.entry(), "100000000000"], env)


class Range:
    def __init__(self, src, off, size, name): self.src, self.off, self.size, self.name = src, off, size, name


def plan(files):
    """files: (path on disk, path in the data folder) -> (volumes of Ranges, manifest rows, split rows)"""
    ranges, manifest, split = [], [], []
    for src, rel in files:
        size = os.path.getsize(src); manifest.append(f"{size}\t{rel}")
        if size <= PART: ranges.append(Range(src, 0, size, rel)); continue
        n = (size + PART - 1) // PART; split.append(f"{rel}\t{n}\t{PART}")
        ranges += [Range(src, i * PART, min(PART, size - i * PART), f"{rel}.part{i:03d}") for i in range(n)]
    volumes, cur, used = [], [], 0
    for r in ranges:
        if cur and used + r.size > VOLUME: volumes.append(cur); cur, used = [], 0
        cur.append(r); used += r.size
    if cur: volumes.append(cur)
    return volumes, manifest, split


def write_zip(path, top, ranges, texts=()):
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED, allowZip64=True, compresslevel=1) as z:
        for name, text in texts: z.writestr(f"{top}/{name}", text)
        for r in ranges:
            with open(r.src, "rb") as f, z.open(f"{top}/{r.name}", "w", force_zip64=True) as o:
                f.seek(r.off); left = r.size
                while left:
                    b = f.read(min(left, 4 << 20))
                    if not b: die(f"short read: {r.src}")
                    o.write(b); left -= len(b)


def publish(path, tag):
    if os.path.getsize(path) >= 2 * 1024 ** 3: die(f"{os.path.basename(path)} is over the 2 GiB release asset limit")
    if not tag: return
    subprocess.run(["gh", "release", "upload", tag, path, "--clobber"], check=True)
    say(f"uploaded {os.path.basename(path)} ({os.path.getsize(path) / 1e6:.0f} MB) to the draft release {tag}")
    os.remove(path)


def export_data(v, g, bid, mode, out, tag):
    import apk
    app0 = v.export_app0(g)
    W = g.W
    if os.path.basename(app0) == "app0_patched":   # (its files are hard links: the originals' names go, nothing is copied)
        for n in ("app0", "patch0"): shutil.rmtree(os.path.join(W, n), ignore_errors=True)
    game = [(os.path.join(app0, rel), "fs/app0/" + rel) for rel, _s in apk.app0_files(app0)]
    core = [(os.path.join(g.OUT, n), n) for n in images_of(g)]
    shipped = os.path.join(v.PACKS, g.PACK, "shaders.txt")
    if os.path.isfile(shipped): core.append((shipped, "shaders.txt"))
    fonts = os.path.join(v.DUMP, "firmware", "sa0")
    for d, _s, names in os.walk(fonts):
        core += [(os.path.join(d, n), "fs/sa0/" + os.path.relpath(os.path.join(d, n), fonts)) for n in names]
    gvol, gman, split = plan(game)
    cvol, cman, csplit = plan(core)
    if csplit or len(cvol) != 1: die("the core data is unexpectedly large")
    texts = [("launch.txt", launch_text(v, g)), ("build_id.txt", bid + "\n"),
             ("manifest.tsv", "\n".join(cman + gman) + "\n"), ("split.tsv", "".join(s + "\n" for s in split))]
    p = os.path.join(out, "aot2-data-core.zip"); write_zip(p, "aot2-data-core", cvol[0], texts); publish(p, tag)
    if mode != "all": return
    left = {}
    for vol in gvol:
        for r in vol: left[r.src] = left.get(r.src, 0) + 1
    for i, vol in enumerate(gvol, 1):
        name = f"aot2-data-game{i:02d}"
        p = os.path.join(out, name + ".zip"); say(f"packing {name} ({i}/{len(gvol)})")
        write_zip(p, name, vol)
        if tag:   # (the runner's disk: a file whose every piece is packed goes)
            for r in vol:
                left[r.src] -= 1
                if not left[r.src]: os.remove(r.src)
        publish(p, tag)


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("--firmware", required=True); a.add_argument("--game", required=True); a.add_argument("--out", required=True)
    a.add_argument("--data", choices=("all", "core", "none"), default="all")
    a.add_argument("--release", default=""); a.add_argument("--force", action="store_true")
    o = a.parse_args()
    if not os.environ.get("ATIV_DUMP"): die("set ATIV_DUMP (the library folder, outside the repository)")
    if o.force: os.environ["FORCE"] = "1"
    toolchain = os.environ.get("ATIV_IOS_TOOLCHAIN") or os.path.expanduser("~/toolchains/ativ-ios")
    out = os.path.abspath(o.out); os.makedirs(out, exist_ok=True)
    firmware(os.path.abspath(o.firmware))
    shutil.rmtree(o.firmware, ignore_errors=True)
    add_game(os.path.abspath(o.game), os.environ["ATIV_DUMP"])
    shutil.rmtree(o.game, ignore_errors=True)
    for step in ("import", "analyze", "recompile"): vita(step, TITLE)
    import vitarecomp as v
    g, exe = build_binary(v)
    bid = build_id(g, exe)
    ipa = make_ipa(g, exe, bid, out, toolchain)
    say(f"IPA: {ipa} ({os.path.getsize(ipa) / 1e6:.0f} MB), build id {bid}")
    if o.release:
        subprocess.run(["gh", "release", "create", o.release, "--draft", "--title", o.release,
                        "--notes", f"AOT2 iOS build {bid}. Private: made from your own copy; do not share."], check=True)
        subprocess.run(["gh", "release", "upload", o.release, ipa], check=True)
    if o.data != "none": export_data(v, g, bid, o.data, out, o.release)


if __name__ == "__main__":
    main()
