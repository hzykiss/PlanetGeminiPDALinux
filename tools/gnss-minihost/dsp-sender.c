/*
 * dsp-sender —— 按原厂协议把 DSP 镜像喂给 MT6797 的 GPS 接收机
 *
 * freestanding 版本：不依赖 libc，只用 arm64 裸系统调用。
 * 这样在主机上直接 `clang --target=aarch64-linux-gnu -nostdlib` 就能编出
 * 静态 aarch64 二进制，不用 arm64 容器（qemu 里 apk 会挂死）、也不用
 * rootfs 里的 glibc/libgcc。见同目录 build.sh。
 *
 * 协议（2026-11-05 已在真机 B 验证前两步）：
 *   - 帧：AA F0 | head(2) | ident(2) | 载荷 | check(2) | AA 0F
 *       head  = (len+4) | seq<<12     （小端 u16；len = 载荷长度）
 *       check = (sum(head) + sum(载荷)) & 0xffff，小端
 *       head/载荷/check 里的 0xAA / 0xDE 转义成 DE DF / DE E0
 *   - boot 头：frame(0xfe08, <106 字节模板>) → 期待 ident 0xFE31
 *   - 镜像分片：frame(0xfe0c, seq_u16 + ≤1400 字节) → 期待 0xFE32 且载荷前两字节 == seq
 *     **必须同步等 ACK**：STP 窗口有限，灌快了 write 返回 ENOSPC、固件丢片。
 *   - 退出：frame(0xfe05, 04 00)
 *
 * 用法：
 *   dsp-sender [选项] /dev/gnss0 <libmnl.so> <镜像偏移> <镜像长度> [秒]
 *
 * 选项：
 *   -s           镜像发完后进入每秒组帧（0xfe00/0xfe04/0xfe1c/0xfe05）
 *   -n           跳过 boot 头
 *   -q           不打印收到的载荷 hex
 *   -x           每个 read() 的原始字节全部 dump（排查用）
 *   -S           显示时按文档解扰（ror 3 + xor 0x59，用于 0xFE28..0xFE4B）
 *   -r N         每帧重试次数（默认 5）
 *   -f N         分片大小（默认 1400）
 *   -g N         分片之间的额外间隔毫秒（默认 0）
 *   -t N         最多发 N 片（0 = 全部）
 *   -c N         把 boot 头里两处 26（0x1a）改成 N（实验用）
 *   -H HEX       整个 boot 头载荷改成 HEX（实验用，优先于 -c）
 *   -e HEX       镜像载荷前两字节的「序号」换成固定值 HEX（实验用）
 *
 * 交叉编译：见 build.sh（主机 clang + lld，无需容器）
 */

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;
typedef long i64;
typedef __SIZE_TYPE__ size_t;
#define NULL ((void *)0)

/* ---- 裸系统调用（arm64） ------------------------------------------------- */
#define SYS_openat 56
#define SYS_close 57
#define SYS_read 63
#define SYS_write 64
#define SYS_ppoll 73
#define SYS_nanosleep 101
#define SYS_clock_gettime 113
#define SYS_exit_group 94

#define AT_FDCWD (-100)
#define O_RDWR 2

#define EINTR 4
#define ENOSPC 28
#define EAGAIN 11
#define EPOLLIN 1

static long sys5(long n, long a, long b, long c, long d, long e)
{
    register long x0 __asm__("x0") = a;
    register long x1 __asm__("x1") = b;
    register long x2 __asm__("x2") = c;
    register long x3 __asm__("x3") = d;
    register long x4 __asm__("x4") = e;
    register long x8 __asm__("x8") = n;
    __asm__ volatile("svc #0"
                     : "+r"(x0)
                     : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x8)
                     : "memory");
    return x0;
}
#define sys4(n, a, b, c, d) sys5(n, a, b, c, d, 0)
#define sys3(n, a, b, c) sys5(n, a, b, c, 0, 0)
#define sys2(n, a, b) sys5(n, a, b, 0, 0, 0)
#define sys1(n, a) sys5(n, a, 0, 0, 0, 0)

struct timespec {
    i64 sec;
    i64 nsec;
};
struct pollfd {
    int fd;
    short events;
    short revents;
};

/* ---- mem*：编译器可能生成这些调用 --------------------------------------- */
void *memset(void *d, int c, unsigned long n)
{
    u8 *p = d;
    while (n--)
        *p++ = (u8)c;
    return d;
}
void *memcpy(void *d, const void *s, unsigned long n)
{
    u8 *a = d;
    const u8 *b = s;
    while (n--)
        *a++ = *b++;
    return d;
}
void *memmove(void *d, const void *s, unsigned long n)
{
    u8 *a = d;
    const u8 *b = s;
    if (a < b) {
        while (n--)
            *a++ = *b++;
    } else {
        while (n--)
            a[n] = b[n];
    }
    return d;
}

/* ---- 输出（无 libc） ---------------------------------------------------- */
static char obuf[2048];
static int olen;

static void oflush(void)
{
    int off = 0;
    while (off < olen) {
        long w = sys3(SYS_write, 1, (long)(obuf + off), olen - off);
        if (w <= 0) {
            if (w == -EINTR)
                continue;
            break;
        }
        off += (int)w;
    }
    olen = 0;
}
static void oputc(char c)
{
    if (olen >= (int)sizeof(obuf) - 1)
        oflush();
    obuf[olen++] = c;
}
static void oputs(const char *s)
{
    while (*s)
        oputc(*s++);
}
static void oputu(u64 v)
{
    char t[24];
    int i = 0;
    if (!v) {
        oputc('0');
        return;
    }
    while (v) {
        t[i++] = (char)('0' + (int)(v % 10));
        v /= 10;
    }
    while (i)
        oputc(t[--i]);
}
static void oputhex(u64 v, int digits)
{
    static const char hx[] = "0123456789abcdef";
    for (int i = digits - 1; i >= 0; i--)
        oputc(hx[(v >> (i * 4)) & 0xf]);
}
static void oline(void)
{
    oputc('\n');
    oflush();
}

static void msleep(int ms)
{
    struct timespec ts;
    ts.sec = ms / 1000;
    ts.nsec = (i64)(ms % 1000) * 1000000;
    sys2(SYS_nanosleep, (long)&ts, 0);
}
static u64 now_ms(void)
{
    struct timespec ts;
    sys2(SYS_clock_gettime, 1 /* MONOTONIC */, (long)&ts);
    return (u64)ts.sec * 1000ull + (u64)(ts.nsec / 1000000);
}

/* ---- 帧 ----------------------------------------------------------------- */
#define AA_START 0xaa
#define AA_F0 0xf0
#define AA_TRAILER 0x0f
#define MAXPAY 2048
#define RXCAP 32768
#define FRAME_MAX (MAXPAY + 64)

static int g_fd = -1;
static int g_hexpay = 1;
static int g_raw = 0;
static int g_descramble = 0;
static int g_frag = 1400;
static int g_retries = 5;
static int g_gap_ms = 0;
static int g_maxfrag = 0;
static int g_stream = 0;
static int g_do_boot = 1;
static int g_head_count = -1;
static int g_seqfix = -1;
static int g_dbg = 0;
static int g_headseq = 0;
static int g_tick_setting = 0;
static int g_real_time = 0;
static int g_sweep = -1;
static int g_probe = 0;
static int g_cfgtest = 0;
static int g_idsweep = -1;
static int g_setup = 0;         /* -U：按文档顺序发 8 条 setup 命令 (0xfe05 + u16 cmd) */
static int g_cmd = -1;          /* -X NN：镜像发完后发一帧 0xfe05 [NN,00]，然后听 */       /* -Y：镜像发完后用厂商 49 字节启动配置试 0xfe05 */      /* -I N：空载荷扫 ident 0xfe00..0xfe00+N */         /* -P：镜像发完后再塞一片 0xfe0c，看下载态是否还在 */        /* -W N：镜像发完后扫 0xfe05 [code,00] code=0..N */     /* 0xfe01 里填真实 GPS 时间（minihost.run_second 算法） */  /* 每秒额外发一帧 0xfe08（载荷 = boot 头） */   /* 头里的 4 位序号：参考实现恒为 0 */
static u8 g_header[256];
static int g_header_len = 0;

static size_t put_stuffed(u8 *out, const u8 *p, size_t n)
{
    size_t o = 0;
    for (size_t i = 0; i < n; i++) {
        if (p[i] == 0xde) {
            out[o++] = 0xde;
            out[o++] = 0xe0;
        } else if (p[i] == 0xaa) {
            out[o++] = 0xde;
            out[o++] = 0xdf;
        } else
            out[o++] = p[i];
    }
    return o;
}

static size_t build(u8 *out, unsigned ident, unsigned seq, const u8 *pl, size_t len)
{
    u8 head[4], chk[2];
    size_t o = 0;
    u32 sum = 0;

    head[0] = (u8)((len + 4) & 0xff);
    head[1] = (u8)((((len + 4) >> 8) & 0x0f) | ((seq & 0xf) << 4));
    head[2] = (u8)(ident & 0xff);
    head[3] = (u8)((ident >> 8) & 0xff);
    for (int i = 0; i < 4; i++)
        sum += head[i];
    for (size_t i = 0; i < len; i++)
        sum += pl[i];
    chk[0] = (u8)(sum & 0xff);
    chk[1] = (u8)((sum >> 8) & 0xff);

    out[o++] = AA_START;
    out[o++] = AA_F0;
    o += put_stuffed(out + o, head, 4);
    o += put_stuffed(out + o, pl, len);
    o += put_stuffed(out + o, chk, 2);
    out[o++] = AA_START;
    out[o++] = AA_TRAILER;
    return o;
}

/* ---- 接收流：跨 read 保留半帧 ------------------------------------------ */
static u8 g_rx[RXCAP];
static size_t g_rxn;

typedef struct {
    unsigned ident;
    unsigned seq;
    size_t len;
    u8 payload[MAXPAY];
    int checksum_ok;
} rxframe;

static void rx_drop(size_t n)
{
    if (n >= g_rxn) {
        g_rxn = 0;
        return;
    }
    memmove(g_rx, g_rx + n, g_rxn - n);
    g_rxn -= n;
}

/* 成功取出一整帧返回 1（内容拷进 f），不够/异常返回 0。 */
static int rx_pop(rxframe *f)
{
    static u8 body[MAXPAY + 16];
    for (;;) {
        size_t i = 0;
        while (i + 1 < g_rxn && !(g_rx[i] == AA_START && g_rx[i + 1] == AA_F0))
            i++;
        if (i + 1 >= g_rxn) {
            if (g_rxn && g_rx[g_rxn - 1] == AA_START) {
                g_rx[0] = AA_START;
                g_rxn = 1;
            } else
                g_rxn = 0;
            return 0;
        }
        if (i)
            rx_drop(i);

        size_t blen = 0, j = 2;
        int incomplete = 0;
        while (j < g_rxn) {
            u8 c = g_rx[j];
            if (c == AA_START && j + 1 < g_rxn && g_rx[j + 1] == AA_TRAILER) {
                if (blen < 6) { /* 空/坏帧 */
                    rx_drop(j + 2);
                    return 0;
                }
                u32 h = body[0] | ((u32)body[1] << 8);
                size_t plen = h & 0xfff;
                if (plen < 4)
                    plen = 4;
                plen -= 4;
                if (plen > blen - 6)
                    plen = blen - 6;
                f->ident = body[2] | ((unsigned)body[3] << 8);
                f->seq = h >> 12;
                f->len = plen;
                memcpy(f->payload, body + 4, plen);
                u32 sum = 0;
                for (size_t k = 0; k < 4; k++)
                    sum += body[k];
                for (size_t k = 4; k < 4 + plen; k++)
                    sum += body[k];
                f->checksum_ok =
                    (sum & 0xffff) == (u32)(body[4 + plen] | ((u32)body[5 + plen] << 8));
                rx_drop(j + 2);
                return 1;
            }
            if (c == 0xde) {
                if (j + 1 >= g_rxn) { /* 转义还没收全 */
                    incomplete = 1;
                    break;
                }
                u8 n = g_rx[j + 1];
                body[blen++] = (n == 0xdf) ? 0xaa : (u8)0xde;
                j += 2;
            } else {
                body[blen++] = c;
                j++;
            }
            if (blen >= sizeof(body)) {
                rx_drop(j);
                return 0;
            }
        }
        (void)incomplete;
        return 0; /* 需要更多数据 */
    }
}

static int rx_fill(int ms)
{
    struct pollfd p;
    struct timespec ts;
    p.fd = g_fd;
    p.events = EPOLLIN;
    p.revents = 0;
    ts.sec = ms / 1000;
    ts.nsec = (i64)(ms % 1000) * 1000000;
    long r = sys4(SYS_ppoll, (long)&p, 1, (long)&ts, 0);
    if (g_dbg) {
        oputs("  dbg ppoll=");
        oputu((u64)(r < 0 ? -r : r));
        oputs(r < 0 ? " (err)" : "");
        oputs(" revents=");
        oputu((u64)(unsigned short)p.revents);
        oline();
    }
    if (r <= 0)
        return 0;
    if (g_rxn >= RXCAP)
        g_rxn = 0;
    long n = sys3(SYS_read, g_fd, (long)(g_rx + g_rxn), RXCAP - g_rxn);
    if (n <= 0)
        return 0;
    if (g_raw) {
        oputs("  raw ");
        for (long i = 0; i < n; i++)
            oputhex(g_rx[g_rxn + i], 2);
        oline();
    }
    g_rxn += (size_t)n;
    return (int)n;
}

static void dump_frame(const char *tag, const rxframe *f)
{
    oputs(tag);
    oputc(' ');
    oputhex(f->ident, 4);
    oputs(" seq=");
    oputu(f->seq);
    oputs(" len=");
    oputu(f->len);
    if (!f->checksum_ok)
        oputs(" BADSUM");
    if (g_hexpay && f->len) {
        oputc(' ');
        size_t max = f->len;
        if (max > 64)
            max = 64;
        for (size_t i = 0; i < max; i++) {
            u8 v = f->payload[i];
            if (g_descramble && f->ident >= 0xfe28 && f->ident <= 0xfe4b)
                v = (u8)((((v >> 3) | (v << 5)) & 0xff) ^ 0x59);
            oputhex(v, 2);
        }
        if (f->len > max)
            oputs("..");
    }
    oline();
}

static int tx_all(const u8 *p, size_t n)
{
    size_t sent = 0;
    u64 deadline = now_ms() + 2000;
    while (sent < n) {
        long w = sys3(SYS_write, g_fd, (long)(p + sent), n - sent);
        if (w > 0) {
            sent += (size_t)w;
            continue;
        }
        if (w == -ENOSPC || w == -EAGAIN) {
            if (now_ms() > deadline) {
                oputs("  tx: window stuck\n");
                oflush();
                return -1;
            }
            msleep(10);
            continue;
        }
        if (w == -EINTR)
            continue;
        oputs("  tx error ");
        oputu((u64)(-w));
        oline();
        return -1;
    }
    return 0;
}

/* 发一帧，等 want_ident（want_seq>=0 时还要求载荷前两字节 == want_seq）。 */
static int send_acked(unsigned ident, unsigned seq, const u8 *pl, size_t len,
                      unsigned want_ident, int want_seq)
{
    static u8 frame[FRAME_MAX];
    size_t flen = build(frame, ident, (unsigned)g_headseq, pl, len);

    for (int t = 0; t < g_retries; t++) {
        if (g_dbg) {
            oputs("  dbg tx ");
            oputu((u64)flen);
            oputs(" bytes: ");
            for (size_t z = 0; z < flen && z < 140; z++)
                oputhex(frame[z], 2);
            oline();
        }
        if (tx_all(frame, flen) != 0)
            return -1;
        u64 deadline = now_ms() + (u64)(200 * (1 << (t < 5 ? t : 5)));
        while (now_ms() < deadline) {
            rx_fill(20);
            rxframe f;
            while (rx_pop(&f)) {
                dump_frame("  rx", &f);
                if (f.ident != want_ident)
                    continue;
                if (want_seq >= 0) {
                    if (f.len < 2)
                        continue;
                    if ((int)(f.payload[0] | ((unsigned)f.payload[1] << 8)) != want_seq)
                        continue;
                }
                return 0;
            }
        }
        if (t + 1 < g_retries) {
            oputs("  retry ");
            oputhex(ident, 4);
            oputs(" seq ");
            oputu(seq);
            oputs(" (attempt ");
            oputu((u64)(t + 2));
            oputs(")");
            oline();
        }
    }
    return -1;
}

/* ---- 参数 --------------------------------------------------------------- */
static int hexval(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}
static int parse_hex(const char *s, u8 *out, int cap)
{
    int n = 0;
    while (s[0] && s[1]) {
        int a = hexval(s[0]), b = hexval(s[1]);
        if (a < 0 || b < 0)
            break;
        if (n >= cap)
            break;
        out[n++] = (u8)((a << 4) | b);
        s += 2;
    }
    return n;
}
static long parse_dec(const char *s)
{
    long v = 0;
    int neg = 0;
    if (*s == '-') {
        neg = 1;
        s++;
    }
    while (*s >= '0' && *s <= '9')
        v = v * 10 + (*s++ - '0');
    return neg ? -v : v;
}

static const u8 header_template[106] = {
    0x1a, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc3, 0x01, 0xa5, 0x02, 0x00, 0x00, 0x00, 0x00, 0x5a, 0x45,
    0x00, 0x80, 0x04, 0x80, 0x00, 0x00, 0x1a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x96, 0x00,
    0x6f, 0x3c, 0xaa, 0x8b, 0x6d, 0x04, 0x04, 0x00, 0xd2, 0x00, 0xb7, 0x00, 0x28, 0x00, 0x5d, 0x4a,
    0x1e, 0x00, 0xc6, 0x37, 0x28, 0x00, 0x5d, 0x4a, 0x8e, 0x65, 0x00, 0x00, 0x01, 0x00, 0x28, 0x00,
    0xff, 0x00, 0x80, 0x00, 0x47, 0x00, 0x64, 0x00, 0x50, 0x00, 0xd8, 0x00, 0x50, 0x00, 0xbb, 0x00,
    0x03, 0x00, 0x3c, 0x00, 0x6f, 0x00, 0x89, 0x00, 0x88, 0x00, 0x02, 0x00, 0xfb, 0x00, 0x01, 0x00,
    0x00, 0x00, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f,
};

static void usage(const char *argv0)
{
    oputs("usage: ");
    oputs(argv0);
    oputs(" [-s] [-n] [-q] [-x] [-S] [-r N] [-f N] [-g N] [-t N] [-c N] [-H HEX] [-e HEX]");
    oputs(" /dev/gnss0 <libmnl.so> <off> <len> [sec]");
    oline();
}

/* ---- main --------------------------------------------------------------- */
void _start_c(long *sp);
__asm__(".global _start\n"
        "_start:\n"
        "  mov x0, sp\n"
        "  bl _start_c\n"
        "  mov x8, #94\n"
        "  svc #0\n");

void _start_c(long *sp)
{
    int argc = (int)sp[0];
    char **argv = (char **)(sp + 1);

    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        const char *a = argv[i];
        const char *val = a[2] ? a + 2 : 0;   /* -r5 或 -r 5 都行 */
        char flag = a[1];
        if (!val && (flag == 'r' || flag == 'f' || flag == 'g' || flag == 't' ||
                     flag == 'c' || flag == 'H' || flag == 'e' || flag == 'j' || flag == 'W')) {
            if (i + 1 >= argc) {
                usage(argv[0]);
                sys1(SYS_exit_group, 2);
            }
            val = argv[++i];
        }
        if (flag == 's') {
            g_stream = 1;
        } else if (flag == 'n') {
            g_do_boot = 0;
        } else if (flag == 'q') {
            g_hexpay = 0;
        } else if (flag == 'x') {
            g_raw = 1;
        } else if (flag == 'U') {
            g_setup = 1;
        } else if (flag == 'X' && val) {
            g_cmd = (int)parse_dec(val);
        } else if (flag == 'Y') {
            g_cfgtest = 1;
        } else if (flag == 'I' && val) {
            g_idsweep = (int)parse_dec(val);
        } else if (flag == 'P') {
            g_probe = 1;
        } else if (flag == 'W' && val) {
            g_sweep = (int)parse_dec(val);
        } else if (flag == 'T') {
            g_real_time = 1;
        } else if (flag == 'y') {
            g_tick_setting = 1;
        } else if (flag == 'j' && val) {
            g_headseq = (int)parse_dec(val);
        } else if (flag == 'Z') {
            g_dbg = 1;
        } else if (flag == 'S') {
            g_descramble = 1;
        } else if (flag == 'r' && val) {
            g_retries = (int)parse_dec(val);
        } else if (flag == 'f' && val) {
            g_frag = (int)parse_dec(val);
        } else if (flag == 'g' && val) {
            g_gap_ms = (int)parse_dec(val);
        } else if (flag == 't' && val) {
            g_maxfrag = (int)parse_dec(val);
        } else if (flag == 'c' && val) {
            g_head_count = (int)parse_dec(val);
        } else if (flag == 'H' && val) {
            g_header_len = parse_hex(val, g_header, (int)sizeof(g_header));
        } else if (flag == 'e' && val) {
            g_seqfix = (int)parse_dec(val);
        } else {
            usage(argv[0]);
            sys1(SYS_exit_group, 2);
        }
        i++;
    }
    if (argc - i < 4) {
        usage(argv[0]);
        sys1(SYS_exit_group, 2);
    }
    const char *dev = argv[i];
    const char *lib = argv[i + 1];
    unsigned long off = (unsigned long)parse_dec(argv[i + 2]);
    unsigned long ilen = (unsigned long)parse_dec(argv[i + 3]);
    int seconds = (argc - i > 4) ? (int)parse_dec(argv[i + 4]) : 30;

    if (g_frag < 16 || g_frag > MAXPAY - 2)
        g_frag = 1400;
    if (g_header_len <= 0) {
        memcpy(g_header, header_template, sizeof(header_template));
        g_header_len = 106;
    }
    if (g_head_count >= 0) {
        g_header[0] = (u8)(g_head_count & 0xff);
        g_header[1] = (u8)((g_head_count >> 8) & 0xff);
        g_header[22] = g_header[0];
        g_header[23] = g_header[1];
    }

    /* 读镜像（不用 mmap：open + lseek + read 全走系统调用） */
    long lf = sys4(SYS_openat, AT_FDCWD, (long)lib, O_RDWR, 0);
    if (lf < 0) {
        oputs("cannot open image file\n");
        oline();
        sys1(SYS_exit_group, 1);
    }
    sys3(62 /* lseek */, lf, (long)off, 0);
    static u8 img[1024 * 1024];
    if (ilen > sizeof(img)) {
        oputs("image too big\n");
        oline();
        sys1(SYS_exit_group, 1);
    }
    size_t got = 0;
    while (got < ilen) {
        long n = sys3(SYS_read, lf, (long)(img + got), (long)(ilen - got));
        if (n <= 0)
            break;
        got += (size_t)n;
    }
    sys1(SYS_close, lf);
    if (got != ilen) {
        oputs("short image read\n");
        oline();
        sys1(SYS_exit_group, 1);
    }

    g_fd = (int)sys4(SYS_openat, AT_FDCWD, (long)dev, O_RDWR, 0);
    if (g_fd < 0) {
        oputs("cannot open ");
        oputs(dev);
        oline();
        sys1(SYS_exit_group, 1);
    }
    oputs("opened ");
    oputs(dev);
    oputs(", image ");
    oputu(ilen);
    oputs(" bytes @ ");
    oputu(off);
    oline();

    /* 排空上电后的 STP 控制帧 */
    u64 drain = now_ms() + 500;
    while (now_ms() < drain) {
        rx_fill(50);
        rxframe f;
        while (rx_pop(&f))
            dump_frame("  rx", &f);
    }

    if (g_do_boot) {
        oputs("boot header ...");
        oline();
        if (send_acked(0xfe08, 0, g_header, (size_t)g_header_len, 0xfe31, -1) != 0) {
            oputs("no reply to the boot header");
            oline();
            sys1(SYS_exit_group, 3);
        }
        oputs("  boot header acked (0xfe31)");
        oline();
    }

    int nfrag = (int)((ilen + (unsigned long)g_frag - 1) / (unsigned long)g_frag);
    if (g_maxfrag > 0 && g_maxfrag < nfrag)
        nfrag = g_maxfrag;
    oputs("image -> ");
    oputu((u64)nfrag);
    oputs(" fragments of ");
    oputu((u64)g_frag);
    oputs(" bytes");
    oline();

    for (int k = 0; k < nfrag; k++) {
        size_t part = ilen - (size_t)k * (size_t)g_frag;
        if (part > (size_t)g_frag)
            part = (size_t)g_frag;
        static u8 pl[MAXPAY];
        unsigned seq = (unsigned)(k + 1);
        pl[0] = (u8)(seq & 0xff);
        pl[1] = (u8)((seq >> 8) & 0xff);
        if (g_seqfix >= 0) {
            pl[0] = (u8)(g_seqfix & 0xff);
            pl[1] = (u8)((g_seqfix >> 8) & 0xff);
        }
        memcpy(pl + 2, img + (size_t)k * (size_t)g_frag, part);
        if (send_acked(0xfe0c, seq & 0xf, pl, part + 2, 0xfe32, (int)seq) != 0) {
            oputs("fragment ");
            oputu(seq);
            oputs("/");
            oputu((u64)nfrag);
            oputs(" not acknowledged");
            oline();
            sys1(SYS_exit_group, 4);
        }
        if ((k + 1) % 8 == 0 || k + 1 == nfrag) {
            oputs("  ");
            oputu((u64)(k + 1));
            oputs("/");
            oputu((u64)nfrag);
            oputs(" fragments acked");
            oline();
        }
        if (g_gap_ms > 0)
            msleep(g_gap_ms);
    }

    if (g_probe) {
        static u8 pp[MAXPAY];
        unsigned seq = (unsigned)(nfrag + 1);
        pp[0] = (u8)(seq & 0xff);
        pp[1] = (u8)((seq >> 8) & 0xff);
        memcpy(pp + 2, img, (size_t)g_frag);
        oputs("probe extra fragment ");
        oputu(seq);
        oline();
        int rc = send_acked(0xfe0c, seq & 0xf, pp, (size_t)g_frag + 2, 0xfe32, (int)seq);
        oputs(rc == 0 ? "probe: download state still active" : "probe: no ack, download closed");
        oline();
    }

    if (g_setup) {
        static const u16 cmds[8] = { 0x32, 0x0a, 0x32, 0x36, 0x2a, 0x34, 0x0f, 0x15 };
        static u8 sb[FRAME_MAX];
        for (int i = 0; i < 8; i++) {
            u8 pl[2];
            pl[0] = (u8)(cmds[i] & 0xff);
            pl[1] = (u8)(cmds[i] >> 8);
            tx_all(sb, build(sb, 0xfe05, 0, pl, 2));
            msleep(20);
        }
        oputs("setup commands sent");
        oline();
        u64 until = now_ms() + 1200;
        while (now_ms() < until) {
            rx_fill(50);
            rxframe f;
            while (rx_pop(&f))
                dump_frame("  rx", &f);
        }
    }

    if (g_cmd >= 0) {
        static u8 cb2[FRAME_MAX];
        u8 pl[2];
        pl[0] = (u8)(g_cmd & 0xff);
        pl[1] = (u8)((g_cmd >> 8) & 0xff);
        tx_all(cb2, build(cb2, 0xfe05, 0, pl, 2));
        oputs("  cmd 0xfe05 ");
        oputhex((u64)g_cmd, 4);
        oline();
    }

    if (g_cfgtest) {
        /* 厂商 mnld 给 0x6797 的 49 字节启动配置（见 ixoo patch 0439） */
        static const u8 cfg49[49] = {
            0x01,0x00,0x00,0x02,0x00,0x64,0x00,0x00,0xff,0xd0,0x07,
            0x00,0x65,0x8c,0x01,0x00,0xc2,0x01,0x00,0xe8,0x03,0x00,
            0x00,0x00,0xf0,0x00,0x00,0x80,0x97,0x67,0xff,0xff,0x02,
            0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,
            0x00,0x00,0x00,0x00,0x00
        };
        static u8 cb[FRAME_MAX];
        static u8 pl[200];
        for (int variant = 0; variant < 6; variant++) {
            size_t n = 0;
            int pre = -1;
            if (variant == 0) { n = 49; }
            else if (variant == 1) { pre = 0x01; n = 49; }
            else if (variant == 2) { pre = 0x0c; n = 49; }
            else if (variant == 3) { pre = 0x1c; n = 49; }
            else if (variant == 4) { pre = 0x0c; n = 0; }
            else { pre = 0x1c; n = 0; }
            size_t o = 0;
            if (pre >= 0) { pl[o++] = (u8)pre; pl[o++] = 0; }
            for (size_t z = 0; z < n; z++)
                pl[o++] = cfg49[z];
            tx_all(cb, build(cb, 0xfe05, 0, pl, o));
            oputs("  cfgvariant ");
            oputu((u64)variant);
            oputs(" len=");
            oputu((u64)o);
            oline();
            u64 until = now_ms() + 900;
            while (now_ms() < until) {
                rx_fill(50);
                rxframe f;
                while (rx_pop(&f))
                    dump_frame("  rx", &f);
            }
        }
        oputs("cfgtest done");
        oline();
    }

    if (g_idsweep >= 0) {
        static u8 sw2[FRAME_MAX];
        for (int d = 0; d <= g_idsweep; d++) {
            unsigned id = 0xfe00u + (unsigned)d;
            tx_all(sw2, build(sw2, id, 0, 0, 0));
            oputs("  idsweep ");
            oputhex((u64)id, 4);
            oline();
            u64 until = now_ms() + 200;
            while (now_ms() < until) {
                rx_fill(30);
                rxframe f;
                while (rx_pop(&f))
                    dump_frame("  rx", &f);
            }
        }
        oputs("idsweep done");
        oline();
    }

    if (g_sweep >= 0) {
        static u8 sw[FRAME_MAX];
        for (int code = 0; code <= g_sweep; code++) {
            u8 pl[2];
            pl[0] = (u8)code;
            pl[1] = 0;
            tx_all(sw, build(sw, 0xfe05, 0, pl, 2));
            oputs("  sweep 0xfe05 ");
            oputhex((u64)code, 2);
            oline();
            u64 until = now_ms() + 150;
            while (now_ms() < until) {
                rx_fill(30);
                rxframe f;
                while (rx_pop(&f))
                    dump_frame("  rx", &f);
            }
        }
        oputs("sweep done");
        oline();
    }

    oputs("listening after image load ...");
    oline();
    u64 listen_until = now_ms() + (u64)((g_stream ? 1 : seconds) * 1000);
    while (now_ms() < listen_until) {
        rx_fill(100);
        rxframe f;
        while (rx_pop(&f))
            dump_frame("  rx", &f);
    }

    if (g_stream) {
        oputs("streaming ");
        oputu((u64)seconds);
        oputs(" s ...");
        oline();
        static u8 tmp[FRAME_MAX];
        u64 start = now_ms(), next = start;
        u64 millis = 0;
        int first = 1;
        while (now_ms() - start < (u64)seconds * 1000ull) {
            u64 t = now_ms();
            if (t >= next) {
                u8 f0[4] = {0, 0, (u8)(millis & 0xff), (u8)((millis >> 8) & 0xff)};
                tx_all(tmp, build(tmp, 0xfe00, 0, f0, 4));
                u8 status[17];
                for (int z = 0; z < 17; z++)
                    status[z] = 0;
                if (g_real_time) {
                    struct timespec rt;
                    sys2(SYS_clock_gettime, 0 /* REALTIME */, (long)&rt);
                    long now = (long)rt.sec - 315964800L + 18;
                    long units = (long)((now % 604800L) / 1.5);
                    status[11] = (u8)((units >> 16) & 0xff);
                    status[12] = (u8)((units >> 24) & 0xff);
                    status[13] = (u8)(units & 0xff);
                    status[14] = (u8)((units >> 8) & 0xff);
                }
                tx_all(tmp, build(tmp, 0xfe01, 0, status, 17));
                if (first) {
                    static u8 ones[28];
                    for (int z = 0; z < 28; z++)
                        ones[z] = 0xff;
                    tx_all(tmp, build(tmp, 0xfe04, 0, ones, 28));
                    first = 0;
                }
                if (g_tick_setting) {
                    u8 st10[10];
                    for (int z = 0; z < 10; z++) st10[z] = 0;
                    tx_all(tmp, build(tmp, 0xfe08, 0, st10, 10));
                }
                tx_all(tmp, build(tmp, 0xfe1c, 0, 0, 0));
                static const u8 s29[2] = {0x29, 0x00};
                tx_all(tmp, build(tmp, 0xfe05, 0, s29, 2));
                millis += 1000;
                next += 1000;
            }
            u64 wait = next - now_ms();
            if (wait > 200)
                wait = 200;
            if (wait < 10)
                wait = 10;
            rx_fill((int)wait);
            rxframe f;
            while (rx_pop(&f))
                dump_frame("  rx", &f);
        }
    }

    static u8 tmp2[FRAME_MAX];
    static const u8 stop[2] = {0x04, 0x00};
    tx_all(tmp2, build(tmp2, 0xfe05, 0, stop, 2));
    oputs("stop sent");
    oline();
    sys1(SYS_close, g_fd);
    oputs("done");
    oline();
    sys1(SYS_exit_group, 0);
}
