/* libcap.c — LD_PRELOAD interposer that records read()/write() payloads.
 *
 * Built freestanding for armv7 (no libc, raw syscalls only) so it can be
 * preloaded into bionic `mnld` inside Gemian's Android container:
 *
 *   clang --target=armv7-linux-gnueabi -shared -fPIC -nostdlib -O2 \
 *         -ffreestanding -fno-builtin -fno-stack-protector -fuse-ld=lld \
 *         -o libcap.so libcap.c
 *
 * Every call appends one line to /tmp/cap.log:
 *   W <fd> <len> <hex up to 2048>
 *   R <fd> <requested> <ret> <hex up to 2048>
 *   O <path> <flags> <fd>
 * The vendor `libmnl.so` calls `write@plt`, so symbol interposition sees the
 * exact bytes that go to /dev/stpgps — including the 106-byte boot header and
 * the 0xFE05 setup commands that only exist at run time.
 */

typedef unsigned long u32;
typedef long i32;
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
#define SYS_OPENAT	322
#define SYS_CLOSE	6

#define O_WRONLY	1
#define O_CREAT		0100
#define O_APPEND	02000

#define LOGPATH		"/data/misc/gps/cap.log"
#define MAXPAY		2048

static char line[4200];
static int outn;
static int logfd = -1;

static void putc_(char c)
{
	if (outn < (int)sizeof(line))
		line[outn++] = c;
}

static void puts_(const char *s)
{
	while (*s)
		putc_(*s++);
}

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
	if (v < 0) {
		putc_('-');
		v = -v;
	}
	do {
		t[n++] = (char)('0' + v % 10);
		v /= 10;
	} while (v);
	while (n)
		putc_(t[--n]);
}

static void raw_log(void)
{
	int off = 0;
	if (logfd < 0)
		logfd = sys_(SYS_OPEN, (i32)LOGPATH,
			     O_WRONLY | O_CREAT | O_APPEND, 0644, 0);
	if (logfd < 0)
		return;
	while (off < outn) {
		i32 n = sys_(SYS_WRITE, logfd, (i32)(line + off), outn - off, 0);
		if (n <= 0)
			break;
		off += n;
	}
	outn = 0;
}

static void hexdump(const u8 *p, i32 len)
{
	i32 i, lim = len > MAXPAY ? MAXPAY : len;
	for (i = 0; i < lim; i++)
		puthex(p[i], 2);
}

/* ---- interposed entry points ---- */

int write(int fd, const void *buf, unsigned long n)
{
	const u8 *p = (const u8 *)buf;
	if (n >= 8 && p) {
		puts_(p[0] == 0xaa && p[1] == 0xf0 ? "DSP W " : "W ");
		putdec(fd);
		putc_(' ');
		putdec((i32)n);
		putc_(' ');
		hexdump(p, (i32)n);
		putc_('\n');
		raw_log();
	}
	return (int)sys_(SYS_WRITE, fd, (i32)buf, (i32)n, 0);
}

int read(int fd, void *buf, unsigned long n)
{
	i32 r = sys_(SYS_READ, fd, (i32)buf, (i32)n, 0);
	if (r >= 8 && buf) {
		const u8 *p = (const u8 *)buf;
		puts_(p[0] == 0xaa && p[1] == 0xf0 ? "DSP R " : "R ");
		putdec(fd);
		putc_(' ');
		putdec((i32)n);
		putc_(' ');
		putdec(r);
		putc_(' ');
		hexdump(p, r);
		putc_('\n');
		raw_log();
	}
	return (int)r;
}

int open(const char *path, int flags, int mode)
{
	int fd = (int)sys_(SYS_OPEN, (i32)path, flags, mode, 0);
	if (path && path[0] == '/' && (path[1] == 'd' || path[1] == 's')) {
		puts_("O ");
		puts_(path);
		putc_(' ');
		putdec(fd);
		putc_('\n');
		raw_log();
	}
	return fd;
}

int openat(int dirfd, const char *path, int flags, int mode)
{
	int fd = (int)sys_(SYS_OPENAT, dirfd, (i32)path, flags, mode);
	if (path) {
		puts_("OA ");
		puts_(path);
		putc_(' ');
		putdec(fd);
		putc_('\n');
		raw_log();
	}
	return fd;
}
