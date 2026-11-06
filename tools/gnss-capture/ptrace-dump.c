/* ptrace-dump — attach to a 32-bit ARM process (all its threads) and log I/O.
 *
 *   ptrace-dump PID LOGFILE
 *
 * Freestanding armv7: no libc, raw syscalls only. Build with
 *
 *   clang --target=armv7-linux-gnueabi -nostdlib -static -O2 -ffreestanding \
 *         -fno-builtin -fno-stack-protector -fuse-ld=lld -Wl,-e,_start \
 *         -Wl,--build-id=none -o ptrace-dump ptrace-dump.c
 *
 * Why it exists: the vendor `mnld` builds its 106-byte DSP boot header at run
 * time inside `libmnl.so`, and nothing static in either binary references the
 * builder, so the only way to read the header (and the arguments of the eight
 * 0xFE05 setup commands) is to watch a real session.  stock Gemian runs mnld in
 * its Android LXC container; LXC processes are ordinary host processes, so
 * attaching from the Debian side with root is enough.
 *
 * mnld is multithreaded and the engine's brain is a thread created *after* the
 * start command, so the tracer attaches to every thread that exists and asks
 * for PTRACE_O_TRACECLONE so threads born later are traced as well.
 *
 * It never modifies the tracee: stops are resumed with the pending signal
 * passed through, and every read/write is only read with PEEKDATA.
 */

typedef unsigned long u32;
typedef long i32;
typedef unsigned char u8;

/* ---- raw syscalls (ARM EABI: number in r7, args in r0-r3, svc 0) ---- */

static inline i32 sys4(i32 n, i32 a, i32 b, i32 c, i32 d)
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

#define SYS_EXIT	1
#define SYS_READ	3
#define SYS_WRITE	4
#define SYS_OPEN	5
#define SYS_CLOSE	6
#define SYS_IOCTL	54
#define SYS_WAIT4	114
#define SYS_PTRACE	26
#define SYS_GETDENTS64	217
#define SYS_OPENAT	322

#define O_RDONLY	0
#define O_WRONLY	1
#define O_CREAT		0100
#define O_TRUNC		01000
#define O_DIRECTORY	040000

#define PT_PEEKDATA	2
#define PT_GETREGS	12
#define PT_ATTACH	16
#define PT_SYSCALL	24
#define PT_SETOPTIONS	0x4200
#define PT_GETEVENTMSG	0x4201

#define PTRACE_O_TRACECLONE	0x00000008

#define SIGTRAP		5
#define SIGSTOP		19
#define __WALL		0x40000000

#define MAXTHREAD	64
#define MAXPAY		2048

/* ---- tiny formatting ---- */

static char out[16384];
static int outn;

static void putc_(char c)
{
	if (outn < (int)sizeof(out) - 1)
		out[outn++] = c;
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

/* ---- child memory ---- */

static long peek(u32 addr, u32 *val)
{
	i32 r = sys4(SYS_PTRACE, PT_PEEKDATA, (i32)addr, 0, 0);
	*val = (u32)r;
	return r == -1 ? -1 : 0;
}

static void read_str(u32 addr, char *dst, int max)
{
	int i = 0;
	while (i < max - 1) {
		u32 w, sh;
		if (peek(addr + (u32)(i & ~3), &w) < 0)
			break;
		sh = (u32)(i & 3) * 8;
		if (!((w >> sh) & 0xff))
			break;
		dst[i] = (char)((w >> sh) & 0xff);
		i++;
	}
	dst[i] = 0;
}

static void dump_bytes(u32 addr, int len, int limit)
{
	int i;
	if (len > limit)
		len = limit;
	for (i = 0; i < len; i++) {
		u32 w;
		if (peek(addr + (u32)(i & ~3), &w) < 0) {
			puts_("??");
			i |= 3;
			continue;
		}
		puthex((w >> ((i & 3) * 8)) & 0xff, 2);
	}
}

/* ---- log ---- */

static i32 logfd;

static void flush(void)
{
	i32 off = 0;
	while (off < outn) {
		i32 n = sys4(SYS_WRITE, logfd, (i32)(out + off), outn - off, 0);
		if (n <= 0)
			break;
		off += n;
	}
	outn = 0;
}

struct regs {
	u32 r[18];
};

struct thread {
	i32 tid;
	int insys;
	i32 sn;
	u32 args[7];
};

static struct thread th[MAXTHREAD];
static int nth;

static struct thread *slot(i32 tid)
{
	int i;
	for (i = 0; i < nth; i++)
		if (th[i].tid == tid)
			return &th[i];
	if (nth >= MAXTHREAD)
		return 0;
	th[nth].tid = tid;
	th[nth].insys = 0;
	th[nth].sn = -1;
	nth++;
	return &th[nth - 1];
}

static long attach_one(i32 tid, int first)
{
	i32 r;
	long st;
	r = sys4(SYS_PTRACE, PT_ATTACH, tid, 0, 0);
	if (r < 0)
		return r;
	/* wait for the SIGSTOP the attach raises (per tid) */
	r = sys4(SYS_WAIT4, tid, (i32)&st, 0, 0);
	if (r < 0) {
		puts_("# attach-wait failed ");
		putdec(tid);
		putc_('\n');
		flush();
	} else {
		puts_("# attach-stop ");
		putdec(tid);
		putc_(' ');
		puthex((u32)st, 4);
		putc_('\n');
		flush();
	}
	r = sys4(SYS_PTRACE, PT_SETOPTIONS, tid, PTRACE_O_TRACECLONE, 0);
	if (r < 0) {
		puts_("# setoptions failed ");
		putdec((i32)r);
		putc_('\n');
		flush();
	}
	/* resume it; the main loop then waits for its syscall stops */
	r = sys4(SYS_PTRACE, PT_SYSCALL, tid, 0, 0);
	if (r < 0) {
		puts_("# first resume failed ");
		putdec((i32)r);
		putc_('\n');
		flush();
	}
	if (first) {
		puts_("# attached ");
		putdec(tid);
		putc_('\n');
		flush();
	}
	return 0;
}

/* attach every thread of `leader` that already exists */
static void attach_all(i32 leader)
{
	char path[64];
	char buf[2048];
	i32 fd, n, off;
	int i = 0, p = 0;

	/* /proc/<pid>/task */
	{
		const char *a = "/proc/";
		const char *b = "/task";
		char d[12];
		int m = 0, k;
		i32 v = leader;
		do {
			d[m++] = (char)('0' + v % 10);
			v /= 10;
		} while (v);
		while (*a)
			path[p++] = *a++;
		for (k = m - 1; k >= 0; k--)
			path[p++] = d[k];
		while (*b)
			path[p++] = *b++;
		path[p] = 0;
	}

	fd = sys4(SYS_OPEN, (i32)path, O_RDONLY | O_DIRECTORY, 0, 0);
	if (fd < 0)
		return;

	for (;;) {
		n = sys4(SYS_GETDENTS64, fd, (i32)buf, (i32)sizeof(buf), 0);
		if (n <= 0)
			break;
		off = 0;
		while (off < n) {
			u8 *e = (u8 *)(buf + off);
			u32 reclen = (u32)e[16] | ((u32)e[17] << 8);
			char *nm = (char *)(e + 19);
			if (nm[0] >= '0' && nm[0] <= '9') {
				i32 tid = 0;
				char *q = nm;
				while (*q >= '0' && *q <= '9')
					tid = tid * 10 + (*q++ - '0');
				slot(tid);
				attach_one(tid, i == 0);
				i++;
			}
			if (!reclen)
				break;
			off += (i32)reclen;
		}
	}
	sys4(SYS_CLOSE, fd, 0, 0, 0);
}

/* ---- main ---- */

void cstart(long *stack)
{
	i32 argc = (i32)stack[0];
	char **argv = (char **)&stack[1];
	i32 pid, status;
	struct thread *t;
	struct regs rg;
	char path[160];
	long r;

	if (argc < 3) {
		puts_("usage: ptrace-dump PID LOGFILE\n");
		flush();
		sys4(SYS_EXIT, 2, 0, 0, 0);
	}
	pid = 0;
	{
		char *p = argv[1];
		while (*p >= '0' && *p <= '9')
			pid = pid * 10 + (*p++ - '0');
	}

	logfd = sys4(SYS_OPEN, (i32)argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0644, 0);
	if (logfd < 0) {
		puts_("cannot open log\n");
		flush();
		sys4(SYS_EXIT, 2, 0, 0, 0);
	}

	puts_("# attach ");
	putdec(pid);
	putc_('\n');
	flush();

	attach_all(pid);

	for (;;) {
		int sig, sysstop, ev;
		i32 who;

		r = sys4(SYS_WAIT4, -1, (i32)&status, __WALL, 0);
		if (r < 0)
			break;
		who = (i32)r;
		puts_("# stop ");
		putdec(who);
		putc_(' ');
		puthex((u32)status, 4);
		putc_('\n');
		flush();
		if (((status & 0x7f) == 0) || ((status & 0x7f) == 0x7f))
			continue;		/* thread exited */

		sig = (status >> 8) & 0xff;
		ev = (status >> 16) & 0xff;
		sysstop = (sig == (SIGTRAP | 0x80));

		t = slot(who);

		if (sig == SIGTRAP && ev == 3 && t) {
			/* a new thread: add it and let both continue */
			i32 ntid = 0;
			sys4(SYS_PTRACE, PT_GETEVENTMSG, who, (i32)&ntid, 0);
			if (ntid > 0) {
				slot(ntid);
				sys4(SYS_PTRACE, PT_SETOPTIONS, ntid,
				     PTRACE_O_TRACECLONE, 0);
			}
			sys4(SYS_PTRACE, PT_SYSCALL, who, 0, 0);
			if (ntid > 0)
				sys4(SYS_PTRACE, PT_SYSCALL, ntid, 0, 0);
			continue;
		}

		if (sysstop && t) {
			if (sys4(SYS_PTRACE, PT_GETREGS, who, (i32)&rg, 0) == 0) {
				if (!t->insys) {
					t->insys = 1;
					t->sn = (i32)rg.r[7];
					t->args[0] = rg.r[0];
					t->args[1] = rg.r[1];
					t->args[2] = rg.r[2];
					t->args[3] = rg.r[3];
				} else {
					i32 ret = (i32)rg.r[0];
					t->insys = 0;
					if (t->sn == SYS_WRITE || t->sn == SYS_READ) {
						int len = (int)t->args[2];
						if (len >= 8 && t->args[1]) {
							puts_(t->sn == SYS_WRITE ? "W " : "R ");
							putdec(t->tid);
							putc_(' ');
							putdec((i32)t->args[0]);
							putc_(' ');
							putdec(len);
							putc_(' ');
							putdec(ret);
							putc_(' ');
							dump_bytes(t->args[1], len, MAXPAY);
							putc_('\n');
							flush();
						}
					} else if (t->sn == SYS_OPEN || t->sn == SYS_OPENAT) {
						u32 ptr = (t->sn == SYS_OPEN)
							? t->args[0] : t->args[1];
						read_str(ptr, path, (int)sizeof(path));
						puts_("O ");
						putdec(t->tid);
						putc_(' ');
						putdec(ret);
						putc_(' ');
						puts_(path);
						putc_('\n');
						flush();
					} else if (t->sn == SYS_IOCTL) {
						puts_("I ");
						putdec(t->tid);
						putc_(' ');
						putdec((i32)t->args[0]);
						putc_(' ');
						putdec((i32)t->args[1]);
						putc_(' ');
						putdec(ret);
						putc_('\n');
						flush();
					}
				}
			}
		}

		if (sysstop || sig == SIGTRAP || sig == SIGSTOP)
			sig = 0;
		r = sys4(SYS_PTRACE, PT_SYSCALL, who, 0, sig);
		if (r < 0) {
			puts_("# resume ");
			putdec(who);
			puts_(" failed ");
			putdec((i32)r);
			putc_('\n');
			flush();
		}
	}

	puts_("# done\n");
	flush();
	sys4(SYS_EXIT, 0, 0, 0, 0);
}

void _start(void) __asm__("_start");
void _start(void)
{
	__asm__ volatile("mov r0, sp\n\tb cstart");
}
