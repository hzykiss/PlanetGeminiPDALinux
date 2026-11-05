/*
 * dsp-sender —— 按原厂协议把 DSP 镜像喂给 MT6797 的 GPS 接收机
 *
 * 协议来源（2026-11-05 已在真机验证前两步）：
 *   - 帧：AA F0 | head(2) | ident(2) | 载荷 | check(2) | AA 0F
 *       head  = (len+4) | seq<<12   （小端 u16；载荷长 len）
 *       check = (sum(head 两字节) + sum(载荷)) & 0xffff
 *       载荷里的 0xAA / 0xDE 必须转义成 DE DF / DE E0（head/载荷/check 都转义）
 *   - boot 头：frame(0xfe08, <106 字节原厂模板>)  → 期待 ident 0xFE31
 *   - 镜像分片：frame(0xfe0c, seq_u16 + 1400 字节) → 每片期待 ident 0xFE32 且载荷前两字节 == seq
 *     **必须同步等 ACK**，STP 窗口有限，灌快了 write 返回 ENOSPC 且固件丢片。
 *   - 退出：frame(0xfe05, 04 00)
 *
 * 用法：
 *   dsp-sender /dev/gnss0 <libmnl.so> <镜像偏移> <镜像长度> [秒]
 *
 * 说明：镜像来自 stock libmnl.so 内嵌的 28 个 DSP 镜像之一，
 *       MT6797 的版本串是 MT6797_DSP_0064_0175（偏移 2525408 一带）。
 *       本程序不校验 sha256（我们还没拿到官方值），它靠"分片能收到 0xFE32"自证。
 *
 * 交叉编译（主机，静态，B 上无 python3/编译器）：
 *   clang --target=aarch64-linux-gnu --sysroot=out-gemini/rootfs -static \
 *         -O2 -o dsp-sender tools/gnss-minihost/dsp-sender.c
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define GFNS_START 0xa5
#define AA_START 0xaa
#define AA_END 0xf0
#define TRAILER 0x0f
#define FRAG 1400
#define MAXF 2100

static int g_fd = -1;

static void die(const char *m)
{
    fprintf(stderr, "dsp-sender: %s: %s\n", m, strerror(errno));
    exit(1);
}

/* 组帧：返回总长度。head/payload/check 三段的转义是逐段做的（与原厂一致）。 */
static size_t put_stuffed(uint8_t *out, const uint8_t *p, size_t n)
{
    size_t o = 0;
    for (size_t i = 0; i < n; i++) {
        if (p[i] == 0xde) { out[o++] = 0xde; out[o++] = 0xe0; }
        else if (p[i] == 0xaa) { out[o++] = 0xde; out[o++] = 0xdf; }
        else out[o++] = p[i];
    }
    return o;
}

static size_t build(uint8_t *out, unsigned ident, unsigned seq,
                    const uint8_t *pl, size_t len)
{
    uint8_t head[4], chk[2];
    size_t o = 0;
    unsigned sum = 0;

    head[0] = (uint8_t)((len + 4) & 0xff);
    head[1] = (uint8_t)((((len + 4) >> 8) & 0x0f) | ((seq & 0xf) << 4));
    head[2] = (uint8_t)(ident & 0xff);
    head[3] = (uint8_t)((ident >> 8) & 0xff);
    for (int i = 0; i < 4; i++) sum += head[i];
    for (size_t i = 0; i < len; i++) sum += pl[i];
    chk[0] = (uint8_t)(sum & 0xff);
    chk[1] = (uint8_t)((sum >> 8) & 0xff);

    out[o++] = AA_START;
    out[o++] = AA_END;
    o += put_stuffed(out + o, head, 4);
    o += put_stuffed(out + o, pl, len);
    o += put_stuffed(out + o, chk, 2);
    out[o++] = AA_START;
    out[o++] = TRAILER;
    return o;
}

/* 解析收到的流：找 AA F0 … AA 0F，去掉转义，返回 ident 与载荷。 */
static int parse_one(const uint8_t *b, size_t n, size_t *used,
                     unsigned *ident, const uint8_t **pl, size_t *len)
{
    size_t i = 0;
    while (i + 1 < n && !(b[i] == AA_START && b[i + 1] == AA_END)) i++;
    if (i + 1 >= n) { *used = i; return 0; }

    uint8_t raw[MAXF];
    size_t r = 0, j = i + 2;
    while (j < n && r < sizeof(raw)) {
        if (b[j] == 0xde && j + 1 < n) {
            if (b[j + 1] == 0xe0) raw[r++] = 0xde;
            else if (b[j + 1] == 0xdf) raw[r++] = 0xaa;
            else raw[r++] = b[j];
            j += 2;
            continue;
        }
        if (b[j] == AA_START && j + 1 < n && b[j + 1] == TRAILER) {
            /* r 个字节 = head(4) + payload + check(2) */
            if (r < 6) { *used = j + 2; return 0; }
            unsigned h = raw[0] | (raw[1] << 8);
            size_t plen = (h & 0xfff) - 4;
            *ident = raw[2] | (raw[3] << 8);
            if (plen > r - 6) plen = r - 6;
            *pl = raw + 4;          /* 注意：指向栈上 raw，调用方需立即用 */
            *len = plen;
            *used = j + 2;
            return 1;
        }
        raw[r++] = b[j++];
    }
    *used = j;
    return 0;
}

static int read_avail(uint8_t *buf, size_t cap, int ms)
{
    fd_set fds;
    struct timeval tv;
    FD_ZERO(&fds);
    FD_SET(g_fd, &fds);
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    int rc = select(g_fd + 1, &fds, NULL, NULL, &tv);
    if (rc <= 0) return 0;
    ssize_t n = read(g_fd, buf, cap);
    return n > 0 ? (int)n : 0;
}

/* 发一帧并等指定 ident（seq 非负时还要求载荷前两字节匹配），超时重试。 */
static int send_acked(unsigned ident, unsigned seq, const uint8_t *pl, size_t len,
                      unsigned want_ident, int want_seq, int retries)
{
    uint8_t frame[MAXF + 64], buf[4096];
    size_t flen = build(frame, ident, seq, pl, len);

    for (int t = 0; t <= retries; t++) {
        ssize_t w = write(g_fd, frame, flen);
        if (w != (ssize_t)flen)
            fprintf(stderr, "  write %zd/%zu: %s\n", w, flen, strerror(errno));

        for (int waited = 0; waited < 1500; waited += 50) {
            int n = read_avail(buf, sizeof(buf), 50);
            if (n <= 0) continue;
            size_t off = 0;
            while (off < (size_t)n) {
                size_t used = 0;
                unsigned rid = 0;
                const uint8_t *rp = NULL;
                size_t rl = 0;
                if (!parse_one(buf + off, n - off, &used, &rid, &rp, &rl)) break;
                off += used;
                if (rid != want_ident) continue;
                if (want_seq >= 0) {
                    if (rl < 2) continue;
                    if ((int)(rp[0] | (rp[1] << 8)) != want_seq) continue;
                }
                return 0;
            }
        }
        if (t < retries) fprintf(stderr, "  retry ident 0x%04x seq %u\n", ident, seq);
    }
    return -1;
}

int main(int argc, char **argv)
{
    if (argc < 5) {
        fprintf(stderr, "usage: %s /dev/gnss0 <libmnl.so> <image_off> <image_len> [seconds]\n",
                argv[0]);
        return 2;
    }
    const char *dev = argv[1];
    unsigned long off = strtoul(argv[3], NULL, 0);
    unsigned long ilen = strtoul(argv[4], NULL, 0);
    int seconds = argc > 5 ? atoi(argv[5]) : 30;

    /* 原厂 mnld 里 0xfe08 的 106 字节 boot 头模板 */
    static const uint8_t header[106] = {
        0x1a,0x00,0x00,0x00,0x00,0x00,0xc3,0x01,0xa5,0x02,0x00,0x00,0x00,0x00,0x5a,0x45,
        0x00,0x80,0x04,0x80,0x00,0x00,0x1a,0x00,0x00,0x00,0x00,0x00,0x05,0x00,0x96,0x00,
        0x6f,0x3c,0xaa,0x8b,0x6d,0x04,0x04,0x00,0xd2,0x00,0xb7,0x00,0x28,0x00,0x5d,0x4a,
        0x1e,0x00,0xc6,0x37,0x28,0x00,0x5d,0x4a,0x8e,0x65,0x00,0x00,0x01,0x00,0x28,0x00,
        0xff,0x00,0x80,0x00,0x47,0x00,0x64,0x00,0x50,0x00,0xd8,0x00,0x50,0x00,0xbb,0x00,
        0x03,0x00,0x3c,0x00,0x6f,0x00,0x89,0x00,0x88,0x00,0x02,0x00,0xfb,0x00,0x01,0x00,
        0x00,0x00,0x48,0x49,0x4a,0x4b,0x4c,0x4d,0x4e,0x4f,
    };

    uint8_t *img = malloc(ilen);
    if (!img) die("malloc");
    FILE *f = fopen(argv[2], "rb");
    if (!f) die(argv[2]);
    if (fseek(f, (long)off, SEEK_SET) != 0) die("fseek");
    if (fread(img, 1, ilen, f) != ilen) die("fread");
    fclose(f);

    g_fd = open(dev, O_RDWR);
    if (g_fd < 0) die(dev);

    printf("boot header ...\n");
    if (send_acked(0xfe08, 0, header, sizeof(header), 0xfe31, -1, 5) != 0) {
        fprintf(stderr, "no reply to the boot header\n");
        return 3;
    }
    printf("  acked (0xFE31)\n");

    int nfrag = (ilen + FRAG - 1) / FRAG;
    printf("image %lu bytes -> %d fragments\n", ilen, nfrag);
    for (int i = 0; i < nfrag; i++) {
        size_t part = ilen - (size_t)i * FRAG;
        if (part > FRAG) part = FRAG;
        uint8_t pl[FRAG + 2];
        pl[0] = (uint8_t)((i + 1) & 0xff);
        pl[1] = (uint8_t)(((i + 1) >> 8) & 0xff);
        memcpy(pl + 2, img + (size_t)i * FRAG, part);
        if (send_acked(0xfe0c, i + 1, pl, part + 2, 0xfe32, i + 1, 5) != 0) {
            fprintf(stderr, "fragment %d not acknowledged\n", i + 1);
            return 4;
        }
        if ((i + 1) % 8 == 0 || i + 1 == nfrag)
            printf("  %d/%d fragments acked\n", i + 1, nfrag);
    }

    /* 每秒组帧（run_second 的最小版本：时间字段先给 0，等 DSP 有反应再补真值） */
    uint8_t status[17] = {0};
    time_t now = time(NULL);
    printf("streaming for %d s ...\n", seconds);
    for (int t = 0; t < seconds; t++) {
        uint8_t f0[4] = {0, 0, (uint8_t)((now + t) & 0xff), (uint8_t)(((now + t) >> 8) & 0xff)};
        write(g_fd, (uint8_t[]){0}, 0);
        size_t l0 = build((uint8_t[256]){0}, 0xfe00, 0, f0, 4);
        uint8_t tmp[256];
        build(tmp, 0xfe00, 0, f0, 4);
        write(g_fd, tmp, l0);
        build(tmp, 0xfe01, 0, status, sizeof(status));
        write(g_fd, tmp, build(tmp, 0xfe01, 0, status, sizeof(status)));
        build(tmp, 0xfe1c, 0, NULL, 0);
        write(g_fd, tmp, build(tmp, 0xfe1c, 0, NULL, 0));
        uint8_t ka[2] = {0x29, 0x00};
        build(tmp, 0xfe05, 0, ka, 2);
        write(g_fd, tmp, build(tmp, 0xfe05, 0, ka, 2));

        int n = read_avail(tmp, sizeof(tmp), 700);
        if (n > 0) {
            size_t o = 0;
            while (o < (size_t)n) {
                size_t used = 0;
                unsigned rid = 0;
                const uint8_t *rp = NULL;
                size_t rl = 0;
                if (!parse_one(tmp + o, n - o, &used, &rid, &rp, &rl)) break;
                o += used;
                printf("  rx ident 0x%04x len %zu\n", rid, rl);
                if (rl) {
                    printf("    ");
                    for (size_t k = 0; k < rl && k < 32; k++) printf("%02x", rp[k]);
                    printf("\n");
                }
            }
        }
    }

    uint8_t stop[2] = {0x04, 0x00};
    uint8_t tmp[64];
    write(g_fd, tmp, build(tmp, 0xfe05, 0, stop, 2));
    close(g_fd);
    printf("done\n");
    return 0;
}
