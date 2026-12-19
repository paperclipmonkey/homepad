// inkpad — native-speed ink for AppLoad apps on the reMarkable 2.
//
// An app "arms" a screen rectangle by writing  "x y w h"  to /tmp/inkpad/region
// (screen pixels, portrait). While armed, this extension reads the pen straight from
// the Wacom digitizer, draws ink directly into xochitl's framebuffer and pushes it to the
// display with EPFramebuffer::swapBuffers(rect, Pen) — the same fast path notebooks use.
// Finished strokes are appended to /tmp/inkpad/strokes ("x,y,p x,y,p ...\n") for the app
// to pick up and keep. Writing "off" (or deleting the file) disarms it. Fingers are ignored.
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <dlfcn.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <stdint.h>
#include <math.h>
#include <linux/input.h>
#include <stddef.h>
#include "../xovi.h"

#define PEN_DEV "/dev/input/event1"
#define DIR_    "/tmp/inkpad"
#define REGION  DIR_ "/region"
#define STROKES DIR_ "/strokes"
#define LOGF    DIR_ "/log"

static unsigned char *fb = NULL;     // framebuffer pixels
static int fbW, fbH, fbBpl, fbFmt;   // fmt: 7 = RGB16, 4 = RGB32
static FILE *logf_ = NULL;
#define LOG(...) do { if (logf_) { fprintf(logf_, __VA_ARGS__); fflush(logf_); } } while (0)

// ---- grab the framebuffer when xochitl creates its screen-sized QImage (as framebuffer-spy does)
void override$_ZN6QImageC1EPhiiiNS_6FormatEPFvPvES2_(void *that, void *data, int x, int y, int bpl, int f, void *a, void *b) {
    if (!fb && x == 1404 && y == 1872 && ((bpl == 2808 && f == 7) || (bpl == 5616 && f == 4))) {
        fb = data; fbW = x; fbH = y; fbBpl = bpl; fbFmt = f;
        LOG("framebuffer %p %dx%d bpl=%d fmt=%d\n", data, x, y, bpl, f);
    }
    $_ZN6QImageC1EPhiiiNS_6FormatEPFvPvES2_(that, data, x, y, bpl, f, a, b);
}

// ---- EPFramebuffer — statically linked into xochitl on 3.29 (no symbols), found by pattern ----
// xochitl 3.29.0.153: EPFramebuffer::instance() @ 0x8114e0, swapBuffers(QRect, EPScreenMode, flags) @ 0x8102c8
typedef struct { int x1, y1, x2, y2; } QRect;
typedef void *(*instance_t)(void);
typedef void (*swap_t)(void *self, QRect r, int mode, int flags);
static instance_t epInstance; static swap_t epSwap; static int epState = 0;   // 0 untried, 1 ok, -1 unusable
static uintptr_t xochitlBase(void) {        // start of the xochitl mapping at file offset 0
    FILE *f = fopen("/proc/self/maps", "r"); char line[512]; uintptr_t b = 0;
    while (f && fgets(line, sizeof line, f)) {
        if (strstr(line, "/usr/bin/xochitl")) { unsigned long lo, off; char perm[8];
            if (sscanf(line, "%lx-%*lx %7s %lx", &lo, perm, &off) == 3 && off == 0) { b = lo; break; } }
    }
    if (f) fclose(f); return b;
}
static bool loadEP(void) {
    if (epState) return epState > 0;
    uintptr_t base = xochitlBase(); if (!base) { epState = -1; LOG("no xochitl mapping\n"); return false; }
    const unsigned int *sw = (const unsigned int *)(base + 0x8102c8), *in = (const unsigned int *)(base + 0x8114e0);
    // make sure this is the build we analysed before calling into it
    if (sw[0] == 0xe24dd010 && sw[1] == 0xe92d43f0 && sw[2] == 0xe24dd054 && in[0] == 0xe92d4ff0 && in[1] == 0xe24ddfa1) {
        epSwap = (swap_t)(base + 0x8102c8); epInstance = (instance_t)(base + 0x8114e0); epState = 1;
    } else epState = -1;
    LOG("xochitl base %p: EPFramebuffer %s\n", (void *) base, epState > 0 ? "found" : "NOT found (different firmware?) - ink disabled");
    return epState > 0;
}
static int penMode = 0;   // EPScreenMode::Pen (override with a number in /tmp/inkpad/mode)
static int penFlags = 0;  // what xochitl itself passes for pen updates (override in /tmp/inkpad/flags)
static int minGapMs = 20; // at most ~50 refreshes a second
static int widthPct = 100; // pen thickness, percent
static int readInt(const char *path, int dflt) { FILE *f = fopen(path, "r"); int v = dflt; if (f) { char b[12] = {0}; if (fread(b, 1, 11, f) > 0) v = (int) strtol(b, NULL, 10); fclose(f); } return v; }
static void readMode(void) { penMode = readInt(DIR_ "/mode", 0); penFlags = readInt(DIR_ "/flags", 0); minGapMs = readInt(DIR_ "/gap", 20); widthPct = readInt(DIR_ "/width", 100); LOG("mode %d flags %d gap %dms width %d%%\n", penMode, penFlags, minGapMs, widthPct); }

static void readMode(void);
static void snapshot(void);
static int readInt(const char *path, int dflt);
// ---- region armed by the app ----
static unsigned int *bg = NULL; static int bgX, bgY, bgW, bgH;   // what was under the region when armed
static int rx, ry, rw, rh; static bool armed = false; static long long regionMtime = -1; static struct timespec lastCheck;
static void checkRegion(void) {
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    if ((now.tv_sec - lastCheck.tv_sec) * 1000 + (now.tv_nsec - lastCheck.tv_nsec) / 1000000 < 150) return;
    lastCheck = now;
    struct stat st;
    static time_t setM = 0; time_t m = 0; const char *fs[4] = { DIR_ "/mode", DIR_ "/flags", DIR_ "/gap", DIR_ "/width" };
    for (int i = 0; i < 4; i++) if (stat(fs[i], &st) == 0 && st.st_mtime > m) m = st.st_mtime;
    if (m != setM) { setM = m; readMode(); }
    if (stat(REGION, &st) != 0) { if (armed) LOG("disarmed (no file)\n"); armed = false; regionMtime = -1; return; }
    long long mt = (long long) st.st_mtim.tv_sec * 1000000000LL + st.st_mtim.tv_nsec;   // ns: re-arms can come quickly
    // apps re-write the region every ~2 s while their writing area is showing; if that stops, disarm
    struct timespec wall; clock_gettime(CLOCK_REALTIME, &wall);
    if (wall.tv_sec - st.st_mtim.tv_sec > 4) { if (armed) LOG("disarmed (app stopped checking in)\n"); armed = false; return; }
    if (mt == regionMtime && armed) return;
    bool rewritten = mt != regionMtime;
    regionMtime = mt;
    FILE *f = fopen(REGION, "r"); if (!f) return;
    char buf[96] = {0}; size_t n = fread(buf, 1, sizeof buf - 1, f); buf[n] = 0;
    char *p = buf, *e; long v[4]; int got = 0;
    for (; got < 4; got++) { v[got] = strtol(p, &e, 10); if (e == p) break; p = e; }
    int a = v[0], b = v[1], c = v[2], d = v[3];
    if (got == 4 && c > 0 && d > 0) {
        bool moved = !armed || a != rx || b != ry || c != rw || d != rh;
        rx = a; ry = b; rw = c; rh = d;
        if (moved || !bg) snapshot();       // the app's blank page is what's under us now
        (void) rewritten;
        if (!armed) LOG("armed %d %d %d %d\n", rx, ry, rw, rh);
        armed = true;
    } else { if (armed) LOG("disarmed\n"); armed = false; }
    fclose(f);
}

// ---- drawing ----
static int dx1, dy1, dx2, dy2; static bool dirty = false;
static bool erasing = false;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static void snapshot(void) {
    if (!fb || fbFmt != 4) return;
    free(bg); bgX = rx; bgY = ry; bgW = rw; bgH = rh;
    bg = malloc((size_t) bgW * bgH * 4);
    for (int y = 0; y < bgH; y++) memcpy(bg + (size_t) y * bgW, fb + (size_t)(bgY + y) * fbBpl + bgX * 4, (size_t) bgW * 4);
    LOG("snapshot %dx%d\n", bgW, bgH);
}
static inline unsigned int bgAt(int x, int y) {
    if (bg && x >= bgX && y >= bgY && x < bgX + bgW && y < bgY + bgH) return bg[(size_t)(y - bgY) * bgW + (x - bgX)];
    return 0xFFFFFFFF;
}
static inline void plot(int x, int y) {
    if (x < rx || y < ry || x >= rx + rw || y >= ry + rh || x < 0 || y < 0 || x >= fbW || y >= fbH) return;
    if (fbFmt == 7) ((unsigned short *)(fb + y * fbBpl))[x] = erasing ? 0xFFFF : 0x0000;
    else ((unsigned int *)(fb + y * fbBpl))[x] = erasing ? bgAt(x, y) : 0xFF000000;
}
static void dot(int cx, int cy, int r) {
    for (int y = -r; y <= r; y++) for (int x = -r; x <= r; x++) if (x * x + y * y <= r * r + r) plot(cx + x, cy + y);
    if (!dirty) { dx1 = cx - r; dy1 = cy - r; dx2 = cx + r; dy2 = cy + r; dirty = true; }
    else { if (cx - r < dx1) dx1 = cx - r; if (cy - r < dy1) dy1 = cy - r; if (cx + r > dx2) dx2 = cx + r; if (cy + r > dy2) dy2 = cy + r; }
}
static void curve(float ax, float ay, float cx, float cy, float bx, float by, float r0, float r1) {
    float len = fabsf(cx - ax) + fabsf(cy - ay) + fabsf(bx - cx) + fabsf(by - cy);
    int n = (int)(len / 1.5f) + 1;
    for (int i = 0; i <= n; i++) {
        float t = (float) i / n, u = 1 - t;
        float x = u * u * ax + 2 * u * t * cx + t * t * bx, y = u * u * ay + 2 * u * t * cy + t * t * by;
        dot((int)(x + 0.5f), (int)(y + 0.5f), (int)(r0 + (r1 - r0) * t + 0.5f));
    }
}
static void line(int x0, int y0, int x1, int y1, int r) {
    int n = abs(x1 - x0) > abs(y1 - y0) ? abs(x1 - x0) : abs(y1 - y0);
    if (n == 0) { dot(x0, y0, r); return; }
    for (int i = 0; i <= n; i++) dot(x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n, r);
}
static struct timespec lastSwap; static int swapsThisStroke = 0;
static void flush(bool force) {
    if (!dirty) return;
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    long ms = (now.tv_sec - lastSwap.tv_sec) * 1000 + (now.tv_nsec - lastSwap.tv_nsec) / 1000000;
    if (!force && ms < minGapMs) return;      // batch: keep growing the dirty rect until it's time
    lastSwap = now;
    if (loadEP()) {
        void *inst = epInstance();
        QRect r = { dx1, dy1, dx2, dy2 };
        if (inst) { epSwap(inst, r, penMode, penFlags); swapsThisStroke++; }
        static int n = 0; if (n++ < 3) LOG("swap %d,%d-%d,%d mode %d inst %p\n", r.x1, r.y1, r.x2, r.y2, penMode, inst);
    }
    dirty = false;
}

static void clearRegion(void) {
    if (!armed || !fb || fbFmt != 4) return;
    for (int y = 0; y < rh; y++) for (int x = 0; x < rw; x++)
        ((unsigned int *)(fb + (size_t)(ry + y) * fbBpl))[rx + x] = bgAt(rx + x, ry + y);
    if (loadEP()) { void *inst = epInstance(); QRect r = { rx, ry, rx + rw - 1, ry + rh - 1 };
        if (inst) epSwap(inst, r, readInt(DIR_ "/clearmode", 3), 0); }
    LOG("cleared\n");
}
static void fastSwap(QRect r, int mode, int flags) {
    if (loadEP()) { void *inst = epInstance(); if (inst) epSwap(inst, r, mode, flags); }
}
#include "fast.inc"
// control thread: notices arming/clearing even when the pen isn't moving
static void *ctlThread(void *_) {
    struct timespec t = { 0, 100 * 1000000L };
    for (;;) {
        nanosleep(&t, NULL);
        pthread_mutex_lock(&lock);
        checkRegion();
        if (access(DIR_ "/clear", F_OK) == 0) { unlink(DIR_ "/clear"); clearRegion(); }
        pthread_mutex_unlock(&lock);
    }
    return NULL;
}
// ---- strokes out ----
static char *stroke = NULL; static size_t sLen = 0, sCap = 0;
static void sAppend(const char *s) {
    size_t n = strlen(s);
    if (sLen + n + 1 > sCap) { sCap = (sLen + n + 1) * 2; stroke = realloc(stroke, sCap); }
    memcpy(stroke + sLen, s, n + 1); sLen += n;
}
static void endStroke(void) {
    if (sLen == 0) return;
    FILE *f = fopen(STROKES, "a");
    if (f) { fputs(stroke, f); fputc('\n', f); fclose(f); }
    sLen = 0; if (stroke) stroke[0] = 0;
}

// ---- pen thread ----
static void *penThread(void *_) {
    int fd = open(PEN_DEV, O_RDONLY);
    if (fd < 0) { LOG("can't open " PEN_DEV "\n"); return NULL; }
    struct input_absinfo ax, ay, ap;
    ioctl(fd, EVIOCGABS(ABS_X), &ax); ioctl(fd, EVIOCGABS(ABS_Y), &ay); ioctl(fd, EVIOCGABS(ABS_PRESSURE), &ap);
    LOG("pen ranges x 0..%d  y 0..%d  pressure 0..%d\n", ax.maximum, ay.maximum, ap.maximum);
    sleep(3); loadEP();                    // resolve xochitl's functions now, not during the first stroke
    int rawX = 0, rawY = 0, pres = 0; bool touching = false, rubber = false, wasDown = false;
    float px[3], py[3], pr[3]; int np = 0;     // last points, for the smoothing curve
    struct input_event ev;
    while (read(fd, &ev, sizeof ev) == sizeof ev) {
        if (ev.type == EV_ABS) {
            if (ev.code == ABS_X) rawX = ev.value; else if (ev.code == ABS_Y) rawY = ev.value; else if (ev.code == ABS_PRESSURE) pres = ev.value;
        } else if (ev.type == EV_KEY) {
            if (ev.code == BTN_TOUCH) touching = ev.value; else if (ev.code == BTN_TOOL_RUBBER) rubber = ev.value;
        } else if (ev.type == EV_SYN && ev.code == SYN_REPORT) {
            pthread_mutex_lock(&lock);
            checkRegion();
            // the digitizer is rotated relative to the portrait screen
            float sx = (float) rawY * fbW / (ay.maximum ? ay.maximum : 15725);
            float sy = (float) (ax.maximum - rawX) * fbH / (ax.maximum ? ax.maximum : 20967);
            bool inside = armed && fb && sx >= rx && sy >= ry && sx < rx + rw && sy < ry + rh;
            bool down = touching && inside;
            if (down) {
                if (!wasDown) { erasing = rubber; np = 0; }
                float r = erasing ? 14.0f : (0.8f + 2.6f * pres / (ap.maximum ? ap.maximum : 4095)) * widthPct / 100.0f;
                if (np == 3) { px[0] = px[1]; py[0] = py[1]; pr[0] = pr[1]; px[1] = px[2]; py[1] = py[2]; pr[1] = pr[2]; np = 2; }
                px[np] = sx; py[np] = sy; pr[np] = r; np++;
                if (np == 1) dot((int) sx, (int) sy, (int)(r + 0.5f));
                else if (np == 2) line((int) px[0], (int) py[0], (int) ((px[0] + px[1]) / 2), (int) ((py[0] + py[1]) / 2), (int)(r + 0.5f));
                else curve((px[0] + px[1]) / 2, (py[0] + py[1]) / 2, px[1], py[1], (px[1] + px[2]) / 2, (py[1] + py[2]) / 2, (pr[0] + pr[1]) / 2, (pr[1] + pr[2]) / 2);
                char buf[48]; snprintf(buf, sizeof buf, "%s%s%d,%d,%d", sLen ? " " : "", (sLen == 0 && erasing) ? "E " : "", (int) sx, (int) sy, pres); sAppend(buf);
                flush(false);
            } else if (wasDown) {
                if (np >= 2) line((int) ((px[np - 2] + px[np - 1]) / 2), (int) ((py[np - 2] + py[np - 1]) / 2), (int) px[np - 1], (int) py[np - 1], (int)(pr[np - 1] + 0.5f));
                flush(true); endStroke(); LOG("stroke: %d refreshes%s\n", swapsThisStroke, erasing ? " (eraser)" : ""); swapsThisStroke = 0; np = 0; erasing = false;
            }
            wasDown = down;
            pthread_mutex_unlock(&lock);
        }
    }
    LOG("pen read ended\n");
    return NULL;
}

static int isXochitl(void) {        // xovi is preloaded into helper processes too; only run inside xochitl itself
    char p[128]; ssize_t n = readlink("/proc/self/exe", p, sizeof p - 1);
    if (n <= 0) return 0; p[n] = 0; return strcmp(p, "/usr/bin/xochitl") == 0;
}
void _xovi_construct(void) {
    if (!isXochitl()) return;
    mkdir(DIR_, 0777);
    unlink(REGION); unlink(DIR_ "/clear");     // never start armed from a previous session
    logf_ = fopen(LOGF, "a");
    LOG("inkpad starting\n");
    pthread_t t, c, f; pthread_create(&t, NULL, penThread, NULL); pthread_create(&c, NULL, ctlThread, NULL);
    pthread_create(&f, NULL, fastThread, NULL);
}
