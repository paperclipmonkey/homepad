// ---- fast surface: native programs push greyscale frames, we blit + refresh them in a chosen mode ----
// The producer opens /tmp/inkpad/fast (created here at start-up, fixed size, never mmapped by us — we use
// pread so a misbehaving producer can't crash xochitl) and writes pixels (1404x1872, 1 byte each, 0 = black)
// after a 64-byte header. It sets the dirty rect + mode, bumps seq, and waits until ack == seq.
#define FAST_PATH DIR_ "/fast"
#define FAST_HDR 64
typedef struct {
    char magic[4];             // "RMFS"
    uint32_t version;          // 1
    uint32_t seq;              // producer: frame number
    uint32_t ack;              // us: last frame shown
    int32_t x, y, w, h;        // dirty rect (screen pixels, portrait)
    int32_t mode;              // EPScreenMode: 0 Pen, 1 Mono, 2 Animation, 3 Content
    int32_t flags;
    uint32_t heartbeat;        // producer: unix time, refreshed at least every 2 s
    uint32_t lastUs;           // us: how long the last blit + swap call took
    uint32_t frames;           // us: frames shown since start
    uint32_t pad[3];
} FastHdr;
static unsigned char *fastRows = NULL;
static void fastSwap(QRect r, int mode, int flags);
static void *fastThread(void *_) {
    (void) _;
    int fd = open(FAST_PATH, O_RDWR | O_CREAT, 0666);
    if (fd < 0) { LOG("fast: can't create " FAST_PATH "\n"); return NULL; }
    fchmod(fd, 0666);
    if (ftruncate(fd, FAST_HDR + 1404 * 1872) != 0) { LOG("fast: ftruncate failed\n"); close(fd); return NULL; }
    FastHdr z; memset(&z, 0, sizeof z); memcpy(z.magic, "RMFS", 4); z.version = 1;
    if (pwrite(fd, &z, sizeof z, 0) != (ssize_t) sizeof z) LOG("fast: header write failed\n");
    fastRows = malloc((size_t) 1404 * 1872);
    uint32_t frames = 0; double totalMs = 0; int idleLog = 0;
    struct timespec nap = { 0, 2 * 1000000L };
    for (;;) {
        nanosleep(&nap, NULL);
        FastHdr h;
        if (pread(fd, &h, sizeof h, 0) != (ssize_t) sizeof h || memcmp(h.magic, "RMFS", 4) != 0 || h.seq == h.ack) continue;
        struct timespec wall; clock_gettime(CLOCK_REALTIME, &wall);
        if ((uint32_t) wall.tv_sec - h.heartbeat > 3) continue;                 // producer gone quiet
        if (!fb || fbFmt != 4 || !fastRows) continue;
        int x = h.x, y = h.y, w = h.w, hh = h.h;
        if (x < 0) { w += x; x = 0; } if (y < 0) { hh += y; y = 0; }
        if (x + w > fbW) w = fbW - x; if (y + hh > fbH) hh = fbH - y;
        int mode = h.mode >= 0 && h.mode <= 3 ? h.mode : 2;
        struct timespec t0; clock_gettime(CLOCK_MONOTONIC, &t0);
        if (w > 0 && hh > 0) {
            size_t want = (size_t) hh * 1404;
            if (pread(fd, fastRows, want, FAST_HDR + (off_t) y * 1404) == (ssize_t) want) {
                pthread_mutex_lock(&lock);
                for (int j = 0; j < hh; j++) {
                    const unsigned char *s = fastRows + (size_t) j * 1404 + x;
                    unsigned int *d = (unsigned int *)(fb + (size_t)(y + j) * fbBpl) + x;
                    for (int i = 0; i < w; i++) { unsigned int g = s[i]; d[i] = 0xFF000000u | g << 16 | g << 8 | g; }
                }
                fastSwap((QRect) { x, y, x + w - 1, y + hh - 1 }, mode, h.flags);
                pthread_mutex_unlock(&lock);
            }
        }
        struct timespec t1; clock_gettime(CLOCK_MONOTONIC, &t1);
        double ms = (t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
        frames++; totalMs += ms;
        uint32_t tail[3] = { h.seq, 0, 0 };              // write ack, then the stats
        uint32_t stats[2] = { (uint32_t)(ms * 1000), frames };
        pwrite(fd, stats, sizeof stats, offsetof(FastHdr, lastUs));
        pwrite(fd, tail, sizeof(uint32_t), offsetof(FastHdr, ack));
        if (++idleLog >= 300) { LOG("fast: %u frames, avg %.1f ms per blit+swap\n", frames, totalMs / frames); idleLog = 0; }
    }
    return NULL;
}
