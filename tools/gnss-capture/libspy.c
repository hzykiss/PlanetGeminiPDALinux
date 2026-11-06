/* libspy.c — LD_PRELOAD shim that turns /dev/stpgps into our own socket.
 *
 * Purpose: capture what the *real* vendor host (mnld + libmnl) sends to the
 * GNSS device, without hardware and without a kernel.  A pty cannot be used
 * because mnld checks TCGETS: a tty makes it take the serial/NMEA branch and
 * never speak the AA F0 protocol.  So instead we connect() a unix socket and
 * hand that fd to mnld in place of the device node.
 *
 * Build (freestanding armv7, no libc):
 *   clang --target=armv7-linux-gnueabi -shared -fPIC -nostdlib -O2 \
 *         -ffreestanding -fno-builtin -fno-stack-protector -fuse-ld=lld \
 *         -o libspy.so libspy.c
 *
 * Interposed: open/openat (redirect /dev/stpgps), read/write (log the exact
 * bytes), ioctl (pass through so ENOTTY looks like the real char device).
 */

typedef long i32;
typedef unsigned long u32;
typedef unsigned char u8;

static inline i32 sys_(i32 n, i32 a, i32 b, i32 c, i32 d)
{
	register i32 r7 __asm__("r7") = n;
	register i32 r0 __asm__("r0") = a;
	register i32 r1 __asm__("r1") = b;
	register i32 r2 __asm__("r2") = c;
	register i32 r3 __asm__("r3") = d;
	__asm__ volatile("svc 0" : "+r"(r0)
			 : "r"(r7), "r"(r1), "r"(r2), "r"(r3) : "memory");
	return r0;
}

#define SYS_READ	3
#define SYS_WRITE	4
#define SYS_OPEN	5
#define SYS_CLOSE	6
#define SYS_IOCTL	54
#define SYS_SOCKET	281
#define SYS_CONNECT	283
#define SYS_OPENAT	322

#define AF_UNIX		1
#define SOCK_STREAM	1
#define O_WRONLY	1
#define O_CREAT		0100
#define O_APPEND	02000

/* bionic 的 errno 由 __errno() 返回，拦 syscall 之后必须自己写回，
 * 否则调用方看到的是旧 errno（mnld 的 socket 循环会因此卡住）。 */
extern int *__errno(void);

#define LOGPATH		"/tmp/spy.log"
#define SOCKPATH	"/tmp/dsp.sock"
#define MAXPAY		4096

/* 带 errno 的 syscall 包装 */
static i32 sysx_(i32 n, i32 a, i32 b, i32 c, i32 d)
{
	i32 r = sys_(n, a, b, c, d);
	if (r < 0 && r > -4096) *__errno() = (int)-r;
	return r;
}

static char line[8400];
static int outn;
static int logfd = -1;
static int dspfd = -1;

static void putc_(char c) { if (outn < (int)sizeof(line)) line[outn++] = c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }

static void puthex(u32 v, int digits)
{
	static const char h[] = "0123456789abcdef";
	int i;
	for (i = digits - 1; i >= 0; i--)
		putc_(h[(v >> (i * 4)) & 0xf]);
}

static void putdec(i32 v)
{
	char t[12];
	int n = 0;
	if (v < 0) { putc_('-'); v = -v; }
	do { t[n++] = (char)('0' + v % 10); v /= 10; } while (v);
	while (n) putc_(t[--n]);
}

static void flush_log(void)
{
	int off = 0;
	if (logfd < 0)
		logfd = (int)sys_(SYS_OPEN, (i32)LOGPATH, O_WRONLY | O_CREAT | O_APPEND, 0644, 0);
	if (logfd < 0) { outn = 0; return; }
	while (off < outn) {
		i32 n = sys_(SYS_WRITE, logfd, (i32)(line + off), outn - off, 0);
		if (n <= 0) break;
		off += n;
	}
	outn = 0;
}

static void hexdump(const u8 *p, i32 len)
{
	i32 i, lim = len > MAXPAY ? MAXPAY : len;
	for (i = 0; i < lim; i++) puthex(p[i], 2);
}

static int str_has(const char *s, const char *sub)
{
	int i, j;
	if (!s || !sub) return 0;
	for (i = 0; s[i]; i++) {
		for (j = 0; sub[j] && s[i + j] == sub[j]; j++) ;
		if (!sub[j]) return 1;
	}
	return 0;
}

/* 连上假 DSP：AF_UNIX / SOCK_STREAM / SOCKPATH */
static int dsp_connect(void)
{
	int fd = (int)sys_(SYS_SOCKET, AF_UNIX, SOCK_STREAM, 0, 0);
	struct { unsigned short fam; char path[108]; } sa;
	int i, len;
	if (fd < 0) return -1;
	sa.fam = AF_UNIX;
	for (i = 0; i < (int)sizeof(sa.path); i++) sa.path[i] = 0;
	for (i = 0; SOCKPATH[i] && i < 107; i++) sa.path[i] = SOCKPATH[i];
	len = 2 + i + 1;
	if (sysx_(SYS_CONNECT, fd, (i32)&sa, len, 0) < 0) {
		sys_(SYS_CLOSE, fd, 0, 0, 0);
		return -1;
	}
	dspfd = fd;
	return fd;
}

/* 加载标记：证明 bionic 真的把这个 preload 装进来了 */
static void spy_init(void)
{
	puts_("SPY LOADED pid="); putdec((i32)sys_(20 /*getpid*/, 0, 0, 0, 0)); putc_('\n'); flush_log();
}
__attribute__((section(".init_array"))) static void (*spy_init_ptr)(void) = spy_init;

int open(const char *path, int flags, int mode)
{
	if (str_has(path, "stpgps")) {
		int fd = dsp_connect();
		puts_("OPEN stpgps -> "); putdec(fd); putc_('\n'); flush_log();
		if (fd >= 0) return fd;
	}
	return (int)sysx_(SYS_OPEN, (i32)path, flags, mode, 0);
}

int openat(int dirfd, const char *path, int flags, int mode)
{
	if (str_has(path, "stpgps")) {
		int fd = dsp_connect();
		puts_("OPENAT stpgps -> "); putdec(fd); putc_('\n'); flush_log();
		if (fd >= 0) return fd;
	}
	return (int)sysx_(SYS_OPENAT, dirfd, (i32)path, flags, mode);
}

/* bionic 的 fortified 变体：mnld 实际导入 __open_2 / __read_chk / __write_chk，
 * 只拦 open/read/write 是拦不到的。 */
int __open_2(const char *path, int flags)
{
	if (str_has(path, "stpgps")) {
		int fd = dsp_connect();
		puts_("__open_2 stpgps -> "); putdec(fd); putc_('\n'); flush_log();
		if (fd >= 0) return fd;
	}
	return (int)sysx_(SYS_OPEN, (i32)path, flags, 0, 0);
}

int __openat_2(int dirfd, const char *path, int flags)
{
	if (str_has(path, "stpgps")) {
		int fd = dsp_connect();
		puts_("__openat_2 stpgps -> "); putdec(fd); putc_('\n'); flush_log();
		if (fd >= 0) return fd;
	}
	return (int)sysx_(SYS_OPENAT, dirfd, (i32)path, flags, 0);
}

int write(int fd, const void *buf, unsigned long n)
{
	const u8 *p = (const u8 *)buf;
	if (fd >= 0 && fd == dspfd && p) {
		puts_("W "); putdec(fd); putc_(' '); putdec((i32)n); putc_(' ');
		hexdump(p, (i32)n); putc_('\n'); flush_log();
	}
	return (int)sysx_(SYS_WRITE, fd, (i32)buf, (i32)n, 0);
}

int read(int fd, void *buf, unsigned long n)
{
	i32 r = sysx_(SYS_READ, fd, (i32)buf, (i32)n, 0);
	if (fd >= 0 && fd == dspfd && r > 0 && buf) {
		puts_("R "); putdec(fd); putc_(' '); putdec((i32)n); putc_(' ');
		putdec(r); putc_(' ');
		hexdump((const u8 *)buf, r); putc_('\n'); flush_log();
	}
	return (int)r;
}
