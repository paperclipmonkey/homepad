#!/usr/bin/env python3
"""Sync an iCloud shared album (new-style photos.icloud.com/shared/album/<key> link) for HomePad's photo frame.

Reads `homepad_album_key` and `homepad_photos_dir` from /config/secrets.yaml.
For each photo in the album it downloads Apple's medium JPEG (~2048 px), crops it to the tablet's landscape
shape (1872x1404) around the faces it finds (homepad_faces.py; else the busiest part of the picture), fades the bottom into white paper, converts it to the
reMarkable's 16 greys with Floyd-Steinberg dithering and saves a 4-bit PNG in
/config/www/homepad/<photos_dir>/<id>.png, plus index.json. Photos removed from the album are deleted.
The folder name is random and kept in secrets because /local/ is served without a login.

Runs detached from shell_command (which has a 60 s limit) with a lock, so only one copy runs; it stops after
~10 min and picks up the rest next time. Output goes to /tmp/homepad_photos.log.
Prints a JSON summary.
"""
import io, json, os, re, sys, time, urllib.parse, urllib.request

from PIL import Image, ImageFilter, ImageOps, ImageStat

T0 = time.time()
BUDGET = float(os.environ.get("HOMEPAD_PHOTOS_BUDGET", "600"))
W, H = 1872, 1404              # landscape, device pixels
FADE_START, FADE_END = 0.66, 0.80  # fraction of height: photo → white paper (HomePad's info band sits below)
PW, PH = 1200, 1600            # portrait version for the iPad dashboard (colour JPEG)
P_FADE_START, P_FADE_END = 0.62, 0.74
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
CK = "https://ckdatabasews.icloud.com"
VERSION = 5  # bump when the processing changes, so existing photos are redone


def secret(name):
    with open("/config/secrets.yaml") as f:
        for line in f:
            m = re.match(r"\s*%s\s*:\s*['\"]?([^'\"#\s]+)" % re.escape(name), line)
            if m:
                return m.group(1)
    raise SystemExit(json.dumps({"error": f"{name} missing from secrets.yaml"}))


def post(url, body):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST", headers={
        "Content-Type": "text/plain", "Origin": "https://photos.icloud.com", "User-Agent": UA})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r)


def ck_url(base, path, key, token=None):
    q = {"remapEnums": "true", "getCurrentSyncToken": "true", "sharing_url_key": key}
    if token:
        q["publicAccessAuthToken"] = token
    scope = "shared" if token else "public"
    return f"{base}/database/1/com.apple.photos.cloud/production/{scope}/{path}?{urllib.parse.urlencode(q)}"


def album(key):
    res = post(ck_url(CK, "records/resolve", key), {"shortGUIDs": [{"value": key}]})["results"][0]
    acc, zone = res["anonymousPublicAccess"], res["zoneID"]
    url = ck_url(acc["databasePartition"], "changes/zone", key, acc["token"])
    records, sync = [], None
    while True:
        z = {"zoneID": zone, "resultsLimit": 200}
        if sync:
            z["syncToken"] = sync
        out = post(url, {"zones": [z]})["zones"][0]
        records += out.get("records", [])
        sync = out.get("syncToken")
        if not out.get("moreComing"):
            break
    masters = {r["recordName"]: r for r in records if r.get("recordType") == "CPLMaster" and not r.get("deleted")}
    photos = []
    for r in records:
        if r.get("recordType") != "CPLAsset" or r.get("deleted"):
            continue
        f = r.get("fields", {})
        val = lambda k: (f.get(k) or {}).get("value")
        if val("isHidden") or val("trashReason"):
            continue
        m = masters.get((val("masterRef") or {}).get("recordName"))
        mf = (m or {}).get("fields", {})
        if "movie" in str((mf.get("itemType") or {}).get("value", "")):
            continue
        res = val("resJPEGMedRes") or (mf.get("resJPEGMedRes") or {}).get("value")
        if not res or not res.get("downloadURL"):
            continue
        photos.append({
            "id": r["recordName"],
            "url": res["downloadURL"].replace("${f}", "photo.jpg"),
            "check": res.get("fileChecksum"),
            "fromMaster": not val("resJPEGMedRes"),
            "orientation": (mf.get("originalOrientation") or {}).get("value", 1),
            "taken": val("assetDate"),
            "added": val("addedDate"),
        })
    return photos


def face_crop(img, fs, ratio=None, fade_start=None):
    """Crop so the faces found (with room for hair and chin) sit above the fade; None if no faces.

    Tries the largest window and two zoomed-in ones. Each face counts by its area times how much of its head stays
    inside the crop and above the fade; heads cut off at the top count against. A little picture detail and
    centring break ties, and a small zoom is allowed when it loses nothing."""
    if not fs:
        return None
    ratio = ratio or W / H
    fullw, fullh = (round(img.height * ratio), img.height) if img.width / img.height > ratio else (img.width, round(img.width / ratio))
    clear = (fade_start or FADE_START) + 0.02
    heads = [(f[0] - 0.1 * f[2], f[1] - 0.45 * f[3], f[0] + 1.1 * f[2], f[1] + 1.15 * f[3], f[2] * f[3]) for f in fs]
    total = sum(h[4] for h in heads)
    fx = sum((h[0] + h[2]) / 2 * h[4] for h in heads) / total

    def overlap(a0, a1, b0, b1):
        return max(0.0, min(a1, b1) - max(a0, b0)) / (a1 - a0)

    best = None
    # zoom > 1 is wider than the photo (tall portraits): the sides become paper, faded into the picture
    for zoom, bonus in ((1.0, 0.0), (0.87, 0.02), (0.76, 0.035), (1.2, -0.06), (1.45, -0.12)):
        cw, ch = round(fullw * zoom), round(fullh * zoom)
        if ch > img.height:
            continue
        lo, hi = min(0, img.width - cw), max(0, img.width - cw)
        for x in range(lo, hi + 1, max(1, (hi - lo) // 24 or 1)):
            for y in range(0, img.height - ch + 1, max(1, (img.height - ch) // 32 or 1)):
                s = 0.0
                for x0, y0, x1, y1, a in heads:
                    hf = overlap(x0, x1, x, x + cw)
                    vf = overlap(y0, y1, y, y + ch * clear)
                    cut = overlap(y0, y1, -1e9, y)
                    s += a * hf * (vf - 1.5 * cut)
                s /= total
                if s > 0.97:
                    s += bonus
                s -= 0.1 * abs(fx - (x + cw / 2)) / cw
                if best is None or s > best[0]:
                    best = (s, x, y, cw, ch)
    _, x, y, cw, ch = best
    if x >= 0 and x + cw <= img.width:
        return img.crop((x, y, x + cw, y + ch))
    out = Image.new("RGB", (cw, ch), "white")
    part = img.crop((max(0, x), y, min(img.width, x + cw), y + ch))
    out.paste(part, (max(0, -x), 0))
    # fade the photo's left/right edges into the paper
    edge = max(1, round(cw * 0.07))
    m = Image.new("L", (cw, 1), 255)
    for i in range(part.width):
        d = min(i if x < 0 else 1e9, part.width - 1 - i if x + cw > img.width else 1e9)
        t = min(1.0, d / edge)
        m.putpixel((max(0, -x) + i, 0), round(255 * (1 - t * t * (3 - 2 * t))))
    return Image.composite(Image.new("RGB", (cw, ch), "white"), out, m.resize((cw, ch)))


def find_faces(img):
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import homepad_faces
        return homepad_faces.faces(img)
    except Exception:   # numpy missing or the cascade unreadable: fall back to the detail-based crop
        return []


def best_crop(img, ratio=None, fade=None):
    """Pick a W:H window whose top part (above the fade) holds the most detail.

    Tries the largest window and two slightly zoomed-in ones, sliding each across the picture; the score is the
    edge density in the part that stays visible above the fade, nudged towards the centre and against zooming."""
    small = img.copy()
    small.thumbnail((240, 240))
    edges = ImageOps.grayscale(small).filter(ImageFilter.FIND_EDGES)
    sw, sh = edges.size
    ratio = ratio or W / H
    fullw, fullh = (round(sh * ratio), sh) if sw / sh > ratio else (sw, round(sw / ratio))
    visible = sum(fade or (FADE_START, FADE_END)) / 2
    best = None
    for zoom, penalty in ((1.0, 1.0), (0.87, 0.93), (0.76, 0.86)):
        cw, ch = round(fullw * zoom), round(fullh * zoom)
        xs = range(0, sw - cw + 1, max(1, (sw - cw) // 16 or 1))
        ys = range(0, sh - ch + 1, max(1, (sh - ch) // 16 or 1))
        cx, cy = (sw - cw) / 2, (sh - ch) * 0.4
        span = max(sw, sh)
        for x in xs:
            for y in ys:
                s = ImageStat.Stat(edges.crop((x, y, x + cw, y + round(ch * visible)))).mean[0]
                s *= penalty * (1 - 0.6 * (abs(x - cx) + abs(y - cy)) / span)
                if best is None or s > best[0]:
                    best = (s, x, y, cw, ch)
    _, x, y, cw, ch = best
    k = img.width / sw
    return img.crop((round(x * k), round(y * k), round((x + cw) * k), round((y + ch) * k)))


ORIENT = {2: Image.Transpose.FLIP_LEFT_RIGHT, 3: Image.Transpose.ROTATE_180, 4: Image.Transpose.FLIP_TOP_BOTTOM,
          5: Image.Transpose.TRANSPOSE, 6: Image.Transpose.ROTATE_270, 7: Image.Transpose.TRANSVERSE,
          8: Image.Transpose.ROTATE_90}

_pal = Image.new("P", (1, 1))
_pal.putpalette(sum([[v, v, v] for v in (round(i * 255 / 15) for i in range(16))], []) + [0] * (240 * 3))

_masks = {}


def fade_mask(w=W, h=H, fs=FADE_START, fe=FADE_END):
    if (w, h, fs, fe) not in _masks:
        col = Image.new("L", (1, h))
        for y in range(h):
            t = min(max((y / h - fs) / (fe - fs), 0), 1)
            col.putpixel((0, y), round(255 * t * t * (3 - 2 * t)))
        _masks[(w, h, fs, fe)] = col.resize((w, h))
    return _masks[(w, h, fs, fe)]


def convert(data, p, cache=None):
    """Returns (tablet PNG, colour landscape JPEG, colour portrait JPEG). cache: check -> faces found before."""
    img = Image.open(io.BytesIO(data))
    had_exif = img.getexif().get(0x0112) not in (None, 1)
    img = ImageOps.exif_transpose(img)
    if p["fromMaster"] and not had_exif and p["orientation"] in ORIENT:
        img = img.transpose(ORIENT[p["orientation"]])
    img = img.convert("RGB")
    key = p.get("check")
    if cache is not None and key in cache:
        fs = [tuple(f) for f in cache[key]]
    else:
        fs = find_faces(img)
        if cache is not None and key:
            cache[key] = [list(f) for f in fs]
    src = img
    img = (face_crop(src, fs) or best_crop(src)).resize((W, H), Image.LANCZOS)
    port = (face_crop(src, fs, PW / PH, P_FADE_START) or best_crop(src, PW / PH, (P_FADE_START, P_FADE_END))).resize((PW, PH), Image.LANCZOS)
    port = Image.composite(Image.new("RGB", (PW, PH), "white"), port, fade_mask(PW, PH, P_FADE_START, P_FADE_END))
    g = ImageOps.autocontrast(ImageOps.grayscale(img), cutoff=0.5)
    g = g.filter(ImageFilter.UnsharpMask(radius=2, percent=60, threshold=2))
    g = Image.composite(Image.new("L", (W, H), 255), g, fade_mask())
    colour = Image.composite(Image.new("RGB", (W, H), "white"), img, fade_mask())
    return g.convert("RGB").quantize(palette=_pal, dither=Image.Dither.FLOYDSTEINBERG), colour, port


def main():
    import fcntl
    lock = open("/tmp/homepad_photos.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print(json.dumps({"skipped": "already running"}))
        return
    key = secret("homepad_album_key")
    outdir = os.path.join("/config/www/homepad", secret("homepad_photos_dir"))
    os.makedirs(outdir, exist_ok=True)
    idx_path = os.path.join(outdir, "index.json")
    try:
        old = {p["id"]: p for p in json.load(open(idx_path))["photos"]}
    except Exception:
        old = {}

    faces_path = os.path.join(outdir, "faces.json")
    try:
        faces = json.load(open(faces_path))
    except Exception:
        faces = {}
    photos = album(key)
    keep, made, errors = [], 0, []
    for p in sorted(photos, key=lambda p: p.get("added") or 0, reverse=True):
        fn = re.sub(r"[^A-Za-z0-9_-]", "_", p["id"]) + ".png"
        path = os.path.join(outdir, fn)
        prev = old.get(p["id"])
        if prev and prev.get("check") == p["check"] and prev.get("v") == VERSION and os.path.exists(path):
            keep.append(prev)
            continue
        if time.time() - T0 > BUDGET:
            if prev and os.path.exists(path):
                keep.append(prev)   # not redone yet: keep showing the old version
            continue
        try:
            req = urllib.request.Request(p["url"], headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=20) as r:
                data = r.read()
            png, jpg, jpgp = convert(data, p, faces)
            png.save(path + ".tmp", "PNG", bits=4)
            os.replace(path + ".tmp", path)
            jpg.save(path[:-4] + ".jpg.tmp", "JPEG", quality=82, optimize=True, progressive=True)
            os.replace(path[:-4] + ".jpg.tmp", path[:-4] + ".jpg")
            jpgp.save(path[:-4] + "-p.jpg.tmp", "JPEG", quality=82, optimize=True, progressive=True)
            os.replace(path[:-4] + "-p.jpg.tmp", path[:-4] + "-p.jpg")
            keep.append({"id": p["id"], "file": fn, "jpg": fn[:-4] + ".jpg", "jpgp": fn[:-4] + "-p.jpg", "check": p["check"], "v": VERSION, "taken": p["taken"], "added": p["added"]})
            made += 1
        except Exception as e:  # keep going; try again next run
            errors.append(f"{p['id'][:8]}: {e}")

    ids = {p["file"] for p in keep} | {p.get("jpg") for p in keep} | {p.get("jpgp") for p in keep}
    removed = 0
    for f in os.listdir(outdir):
        if (f.endswith(".png") or f.endswith(".jpg")) and f not in ids:
            os.remove(os.path.join(outdir, f))
            removed += 1
    checks = {p.get("check") for p in photos}
    json.dump({k: v for k, v in faces.items() if k in checks}, open(faces_path + ".tmp", "w"))
    os.replace(faces_path + ".tmp", faces_path)
    tmp = idx_path + ".tmp"
    json.dump({"updated": int(time.time()), "size": [W, H], "photos": keep}, open(tmp, "w"))
    os.replace(tmp, idx_path)
    print(json.dumps({"album": len(photos), "ready": len(keep), "new": made, "removed": removed,
                      "pending": len(photos) - len(keep), "errors": errors[:5], "seconds": round(time.time() - T0, 1)}))


if __name__ == "__main__":
    main()
