#!/usr/bin/env python3
"""Sync an iCloud shared album (new-style photos.icloud.com/shared/album/<key> link) for HomePad's photo frame.

Reads `homepad_album_key` and `homepad_photos_dir` from /config/secrets.yaml.
For each photo in the album it downloads Apple's medium JPEG (~2048 px), crops it to the tablet's landscape
shape (1872x1404) around the busiest part of the picture, fades the bottom into white paper, converts it to the
reMarkable's 16 greys with Floyd-Steinberg dithering and saves a 4-bit PNG in
/config/www/homepad/<photos_dir>/<id>.png, plus index.json. Photos removed from the album are deleted.
The folder name is random and kept in secrets because /local/ is served without a login.

Runs from shell_command (60 s limit), so it stops after ~45 s and picks up the rest next time.
Prints a JSON summary.
"""
import io, json, os, re, sys, time, urllib.parse, urllib.request

from PIL import Image, ImageFilter, ImageOps, ImageStat

T0 = time.time()
BUDGET = float(os.environ.get("HOMEPAD_PHOTOS_BUDGET", "45"))
W, H = 1872, 1404              # landscape, device pixels
FADE_START, FADE_END = 0.72, 0.87  # fraction of height: photo → white paper
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
CK = "https://ckdatabasews.icloud.com"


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


def best_crop(img):
    """Pick a W:H window whose top part (above the fade) holds the most detail.

    Tries the largest window and two slightly zoomed-in ones, sliding each across the picture; the score is the
    edge density in the part that stays visible above the fade, nudged towards the centre and against zooming."""
    small = img.copy()
    small.thumbnail((240, 240))
    edges = ImageOps.grayscale(small).filter(ImageFilter.FIND_EDGES)
    sw, sh = edges.size
    ratio = W / H
    fullw, fullh = (round(sh * ratio), sh) if sw / sh > ratio else (sw, round(sw / ratio))
    visible = (FADE_START + FADE_END) / 2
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

_mask = None


def fade_mask():
    global _mask
    if _mask is None:
        col = Image.new("L", (1, H))
        for y in range(H):
            t = min(max((y / H - FADE_START) / (FADE_END - FADE_START), 0), 1)
            col.putpixel((0, y), round(255 * t * t * (3 - 2 * t)))
        _mask = col.resize((W, H))
    return _mask


def convert(data, p):
    img = Image.open(io.BytesIO(data))
    had_exif = img.getexif().get(0x0112) not in (None, 1)
    img = ImageOps.exif_transpose(img)
    if p["fromMaster"] and not had_exif and p["orientation"] in ORIENT:
        img = img.transpose(ORIENT[p["orientation"]])
    img = best_crop(img.convert("RGB")).resize((W, H), Image.LANCZOS)
    g = ImageOps.autocontrast(ImageOps.grayscale(img), cutoff=0.5)
    g = g.filter(ImageFilter.UnsharpMask(radius=2, percent=60, threshold=2))
    g = Image.composite(Image.new("L", (W, H), 255), g, fade_mask())
    return g.convert("RGB").quantize(palette=_pal, dither=Image.Dither.FLOYDSTEINBERG)


def main():
    key = secret("homepad_album_key")
    outdir = os.path.join("/config/www/homepad", secret("homepad_photos_dir"))
    os.makedirs(outdir, exist_ok=True)
    idx_path = os.path.join(outdir, "index.json")
    try:
        old = {p["id"]: p for p in json.load(open(idx_path))["photos"]}
    except Exception:
        old = {}

    photos = album(key)
    keep, made, errors = [], 0, []
    for p in sorted(photos, key=lambda p: p.get("added") or 0, reverse=True):
        fn = re.sub(r"[^A-Za-z0-9_-]", "_", p["id"]) + ".png"
        path = os.path.join(outdir, fn)
        prev = old.get(p["id"])
        if prev and prev.get("check") == p["check"] and os.path.exists(path):
            keep.append(prev)
            continue
        if time.time() - T0 > BUDGET:
            continue
        try:
            req = urllib.request.Request(p["url"], headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=20) as r:
                data = r.read()
            convert(data, p).save(path + ".tmp", "PNG", bits=4)
            os.replace(path + ".tmp", path)
            keep.append({"id": p["id"], "file": fn, "check": p["check"], "taken": p["taken"], "added": p["added"]})
            made += 1
        except Exception as e:  # keep going; try again next run
            errors.append(f"{p['id'][:8]}: {e}")

    ids = {p["file"] for p in keep}
    removed = 0
    for f in os.listdir(outdir):
        if f.endswith(".png") and f not in ids:
            os.remove(os.path.join(outdir, f))
            removed += 1
    tmp = idx_path + ".tmp"
    json.dump({"updated": int(time.time()), "size": [W, H], "photos": keep}, open(tmp, "w"))
    os.replace(tmp, idx_path)
    print(json.dumps({"album": len(photos), "ready": len(keep), "new": made, "removed": removed,
                      "pending": len(photos) - len(keep), "errors": errors[:5], "seconds": round(time.time() - T0, 1)}))


if __name__ == "__main__":
    main()
