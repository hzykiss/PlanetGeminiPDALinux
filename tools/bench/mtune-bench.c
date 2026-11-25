// mtune-bench -- 量 -march=armv8-a+crc+crypto 与 -mtune=cortex-a72 在这颗 SoC 上的实际效果
//
// 四个热点，对应我们真正在跑的东西：
//   crc   : 网络/存储校验（wlan 收包、ext4 metadata），armv8+crc 有硬件指令
//   memcpy: 摄像头/VDEC 去瓦片、QML 拷贝
//   imac  : SAD / 音频 DSP 这类整数乘加
//   fmac  : 音频混音、浮点
//
// 故意 **不用 libc**（镜像里没有 gcc/crtbegin，交叉环境又只装了 clang）：
// 只依赖两个 syscall（clock_gettime / write / exit）和自己拼的静态数组，
// 这样 -nostdlib -static 就能出 3 个可直接跑的 aarch64 二进制。
//
// 编译（宿主，三种变体）：
//   clang --target=aarch64-linux-gnu -O2 -nostdlib -static -Wl,-e,_start \
//         -march=armv8-a[crc+crypto][ -mtune=cortex-a72] -o bench-x mtune-bench.c
#define _GNU_SOURCE
#include <stdint.h>
typedef __SIZE_TYPE__ size_t;

#define SYS_write 64
#define SYS_exit 93
#define SYS_clock_gettime 113

static long sc3(long n, long a, long b, long c) {
	register long x8 __asm__("x8") = n;
	register long x0 __asm__("x0") = a;
	register long x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;
	__asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
	return x0;
}

static void out(const char *s, unsigned long n) { sc3(SYS_write, 1, (long)s, (long)n); }
static void outs(const char *s) { unsigned long n = 0; while (s[n]) n++; out(s, n); }
static void outu(unsigned long v) {
	char b[24]; int i = 24;
	do { b[--i] = (char)('0' + v % 10); v /= 10; } while (v);
	out(b + i, (unsigned long)(24 - i));
}
static void out2(unsigned long v) { // 两位小数
	outu(v / 100); out(".", 1); unsigned long f = v % 100;
	if (f < 10) out("0", 1);
	outu(f);
}

static uint64_t ns(void) {
	long ts[2]; // tv_sec, tv_nsec
	sc3(SYS_clock_gettime, 1 /* CLOCK_MONOTONIC */, (long)ts, 0);
	return (uint64_t)ts[0] * 1000000000ull + (uint64_t)ts[1];
}

#define N (4u << 20)
static unsigned char buf[N], dst[N];

#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
static uint32_t crc_round(const unsigned char *p, size_t n) {
	uint32_t c = 0;
	for (size_t i = 0; i + 4 <= n; i += 4) c = __crc32cw(c, *(const uint32_t *)(p + i));
	return c;
}
#else
static uint32_t crc_round(const unsigned char *p, size_t n) {
	uint32_t c = 0;
	for (size_t i = 0; i < n; i++) c = (c << 1) ^ p[i];
	return c;
}
#endif

void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);

static volatile uint64_t sink;
static uint32_t cacc;

static void report(const char *name, uint64_t t, int with_rate) {
	// t 是 ns；打印 ms（两位小数）+ 可选 MB/s
	unsigned long ms100 = (unsigned long)(t / 10000ull); // ns → 0.01 ms
	outs(name);
	out2(ms100);
	outs(" ms");
	if (with_rate) {
		// MB/s ×100 = N * 1e11 / t(ns) / 1e9 … 直接：MB/s = N*1000/t(ns)，取 ×100 精度
		unsigned long mbs100 = (unsigned long)((uint64_t)N * 100000ull / (t ? t : 1));
		outs("   ");
		out2(mbs100);
		outs(" MB/s");
	}
	outs("\n");
}

static void bench(int rounds) {
	uint64_t bc = ~0ull, bp = ~0ull, bi = ~0ull, bf = ~0ull;
	for (int r = 0; r < rounds; r++) {
		uint64_t t = ns();
		cacc ^= crc_round(buf, N);
		t = ns() - t; if (t < bc) bc = t;

		t = ns();
		{	// 用 64 位字拷贝，避免不同变体链接到不同的 libc memcpy
			uint64_t *d = (uint64_t *)dst;
			const uint64_t *s2 = (const uint64_t *)buf;
			for (unsigned i = 0; i < N / 8; i++) d[i] = s2[i];
			// 必须"读回来"：dst 是文件内静态数组，否则 -O2 会把整段 store 当死代码删掉
			sink += d[N / 8 / 2] + d[N / 8 - 1];
		}
		t = ns() - t; if (t < bp) bp = t;

		t = ns();
		uint32_t acc = 0;
		for (unsigned i = 0; i < N; i += 8) {
			int d = (int)buf[i] - (int)buf[i + 4];
			acc += (uint32_t)(d < 0 ? -d : d);
			acc += (uint32_t)(unsigned)d >> 3;
		}
		sink += acc;
		t = ns() - t; if (t < bi) bi = t;

		t = ns();
		double f = 0;
		for (unsigned i = 0; i < N; i += 4)
			f += (double)buf[i] * 0.5 + (double)buf[i + 1] * 0.25 -
			     (double)buf[i + 2] * 0.125 + (double)buf[i + 3] * 0.0625;
		sink += (uint64_t)(f < 0 ? -f : f);
		t = ns() - t; if (t < bf) bf = t;
	}
	report("crc    ", bc, 1);
	report("memcpy ", bp, 1);
	report("imac   ", bi, 0);
	report("fmac   ", bf, 0);
}

// memcpy/memset 由编译器调用，在 -nostdlib 下要自己提供
void *memcpy(void *d, const void *s, size_t n) {
	unsigned char *a = d; const unsigned char *b = s;
	for (size_t i = 0; i < n; i++) a[i] = b[i];
	return d;
}
void *memset(void *d, int c, size_t n) {
	unsigned char *a = d;
	for (size_t i = 0; i < n; i++) a[i] = (unsigned char)c;
	return d;
}

void _start(void) {
	for (unsigned i = 0; i < N; i++) buf[i] = (unsigned char)(i * 31u);
	bench(3);
	sc3(SYS_exit, (long)(sink & 1) | (long)(cacc & 0), 0, 0);
	__builtin_unreachable();
}
