/* gemini-power-guard —— 按实测电池电压动态压低 CPU 上限（老化电芯的过流保护）。
 *
 * 为什么需要（2026-11-16，用户报"yay 编译时机器总是重启"）：
 * 这两台 Gemini 的 2018 年电芯内阻已经很大（~0.4 Ω）。满载时几个线程几秒内就能
 * 把 4.2 V 拉到 3.6 V 以下，PMIC 欠压直接断电——没有 panic、没有关机序列，
 * journalctl 里上一次启动就停在半路（这就是"编译时随机重启"）。
 *
 * 已有的两层保护都不够快/不够准：
 *   - mt6351-fuel-gauge + battery-headroom（内核模块）按**估算**的剩余电流压频，
 *     但它 30 s 才重算一次，而且 headroom 由内阻模型算出来，不反映真实压降；
 *   - gemini-config 的 cpu=eco 是**手动**的，用户编译时未必记得切。
 * 所以这里做第三层：**直接盯电压**，250 ms 一次，掉到阈值就立刻降一档 A72/A53
 * 频率，回升稳定后再一档一档放回去。响应时间与内核的估算模型无关。
 *
 * 关键设计（都是为了不和别的机制打架）：
 *   - 目标上限 = min(硬件最高, 档位值, 用户上限 base)。base 在"没被本程序压过"
 *     时跟着 sysfs 走，所以 `gemini-cpufreq eco` 会自然成为新的 base；
 *     battery-headroom 的 freq_qos 在内核里另外再压一层（qos 与本程序取较小）。
 *     结论：本程序只可能把上限压得**更低**，不会把别的机制设的上限抬上去。
 *   - 电压用最近 3 个采样的中位数（FGADC 偶发单点跳变），升档要连续 HOLD_MS
 *     稳定在更高档位（避免在阈值附近来回抖）。
 *   - 档位表放在 /etc/gemini/power-guard.conf，换电池/换电芯后直接改，不用重编。
 *   - 每 2 s 重扫 cpufreq policy：A72（policy8）是 gemini-a72-online 在开机几十
 *     秒后才 bring up 的，也可能在运行中被下线；只在启动时扫一次就永远压不到它。
 *
 * 用法：
 *   gemini-power-guard            常驻（service 用这个）
 *   gemini-power-guard --status   打印电压、各 policy 上限、当前档位表
 *   gemini-power-guard --once     采一次、算档位、应用一次（调试/自检）
 *   POWER_GUARD_VBAT_FILE=/tmp/v  用文件里的微伏数替代真实电压（自测用）
 *
 * 关掉：touch /etc/gemini/no-power-guard，或 systemctl disable --now gemini-power-guard
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VBAT	"/sys/class/power_supply/battery/voltage_now"
#define CUR	"/sys/class/power_supply/battery/current_now"
#define STATUS	"/sys/class/power_supply/battery/status"
#define CPUFREQ	"/sys/devices/system/cpu/cpufreq"
#define CONF	"/etc/gemini/power-guard.conf"

#define MAXPOL	8
#define MAXTIER	12
#define SAMPLES	3

#define GUARD_WAIT_SECS 180

struct policy {
	char path[PATH_MAX];
	unsigned long cpuinfo_min, cpuinfo_max;
	unsigned long base;	/* 用户/别处设的上限 */
	unsigned long wrote;	/* 上一次写进 sysfs 的值（避免每 250 ms 重复写） */
	int capped;		/* 是否正被本程序压着 */
	int big;		/* 1 = A72 簇 */
};

static struct policy pol[MAXPOL];
static int npol;
static struct tier {
	long vbat;
	unsigned long big, little;
} tiers[MAXTIER];
static int ntier;
static int sample_ms = 250;
static int hold_ms = 2000;
static long vfloor_min = 3000000;

static void logmsg(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	fputs("gemini-power-guard: ", stderr);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
}

static int read_long(const char *path, long *out)
{
	char buf[64];
	int fd, n;

	fd = open(path, O_RDONLY);
	if (fd < 0)
		return -1;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return -1;
	buf[n] = 0;
	*out = strtol(buf, NULL, 10);
	return 0;
}

static int write_ulong(const char *path, unsigned long v)
{
	char buf[32];
	int fd, n, len;

	len = snprintf(buf, sizeof(buf), "%lu\n", v);
	fd = open(path, O_WRONLY);
	if (fd < 0)
		return -1;
	n = write(fd, buf, len);
	close(fd);
	return n == len ? 0 : -1;
}

static long read_vbat(void)
{
	const char *fake = getenv("POWER_GUARD_VBAT_FILE");
	long v = 0;

	if (fake && *fake) {
		if (read_long(fake, &v) < 0)
			return -1;
		return v;
	}
	if (read_long(VBAT, &v) < 0)
		return -1;
	/* FGADC 掉线时上报满量程 5399835 µV，别把它当"电压很高" */
	if (v < vfloor_min || v > 5200000)
		return -1;
	return v;
}

static int cpu_list_has_8_or_9(const char *path)
{
	char buf[256] = "";
	const char *p;
	int fd, n;

	fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return 0;
	buf[n] = 0;
	for (p = buf; *p; p++) {
		if (!isdigit((unsigned char)*p))
			continue;
		if (strtol(p, (char **)&p, 10) >= 8)
			return 1;
		p--;
	}
	return 0;
}

/*
 * merge = 0：启动时全新建表。
 * merge = 1：重扫，同一个 policy 沿用原来的 base/capped（否则 A72 上下线一次
 *            就会把它刚被压下来的上限当成"用户上限"，再也升不回去）。
 *
 * 必须重扫：cpufreq-dt 的 policy8（A72）是 gemini-a72-online 在开机几十秒后
 * 才 bring up 的，而本服务更早启动；A72 也可能在运行中被下线（eco/热插拔）。
 * 只在启动时扫一次的话，编译真正吃电的那两个核永远不会被压。
 */
/* 与 gemini-cpufreq 的 median_opp 同一条规则：升序第 (n-1)/2+1 个 = eco 档的上限。
 * 用 scaling_available_frequencies（驱动给的 OPP 阶梯），只在内建里排序。 */
static unsigned long median_opp(const char *policy_dir)
{
	char path[PATH_MAX], buf[1024];
	unsigned long v[64];
	int fd, n, i, j, cnt = 0;
	const char *q;

	snprintf(path, sizeof(path), "%s/scaling_available_frequencies", policy_dir);
	fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return 0;
	buf[n] = 0;
	for (q = buf; *q && cnt < 64; q++) {
		if (!isdigit((unsigned char)*q))
			continue;
		v[cnt++] = strtoul(q, (char **)&q, 10);
		q--;
	}
	if (!cnt)
		return 0;
	for (i = 1; i < cnt; i++) {	/* 插入排序，cnt 很小 */
		unsigned long t = v[i];

		for (j = i - 1; j >= 0 && v[j] > t; j--)
			v[j + 1] = v[j];
		v[j + 1] = t;
	}
	return v[(cnt - 1) / 2];
}

/* state.conf 里 cpu=0 表示"全频段"，其它（1=eco）用中位档 */
static unsigned long user_ceiling(const char *policy_dir, unsigned long cimax)
{
	static int state = -1;
	char buf[64] = "";
	int fd, n;

	if (state < 0) {
		state = 0;
		fd = open("/etc/gemini-config/state.conf", O_RDONLY);
		if (fd >= 0) {
			n = read(fd, buf, sizeof(buf) - 1);
			close(fd);
			if (n > 0) {
				char *p;

				buf[n] = 0;
				p = strstr(buf, "cpu=");
				if (p && p[4] != '0')
					state = 1;
			}
		}
	}
	if (state == 0)
		return cimax;
	return median_opp(policy_dir) ? median_opp(policy_dir) : cimax;
}

static void scan_policies(int merge)
{
	DIR *d;
	struct dirent *de;
	struct policy old[MAXPOL];
	int nold = npol, n = 0, i;

	memcpy(old, pol, sizeof(old));

	d = opendir(CPUFREQ);
	if (!d)
		return;
	while ((de = readdir(d)) && n < MAXPOL) {
		struct policy *p = &pol[n];
		char tmp[PATH_MAX];
		long v;

		if (strncmp(de->d_name, "policy", 6) || !isdigit((unsigned char)de->d_name[6]))
			continue;
		snprintf(p->path, sizeof(p->path), "%s/%s", CPUFREQ, de->d_name);
		snprintf(tmp, sizeof(tmp), "%s/cpuinfo_min_freq", p->path);
		p->cpuinfo_min = read_long(tmp, &v) == 0 ? (unsigned long)v : 0;
		snprintf(tmp, sizeof(tmp), "%s/cpuinfo_max_freq", p->path);
		p->cpuinfo_max = read_long(tmp, &v) == 0 ? (unsigned long)v : 0;
		if (!p->cpuinfo_max)
			continue;
		snprintf(tmp, sizeof(tmp), "%s/affected_cpus", p->path);
		p->big = cpu_list_has_8_or_9(tmp);
		/*
		 * base = "用户想要的上限"，由 state.conf（full/eco）决定，
		 * **不能**取 scaling_max_freq：那是生效值，内核 freq_qos
		 * （battery-headroom）和 thermal cooling 都会压低它。
		 */
		p->base = user_ceiling(p->path, p->cpuinfo_max);
		p->capped = 0;
		snprintf(tmp, sizeof(tmp), "%s/scaling_max_freq", p->path);
		if (read_long(tmp, &v) == 0 && v > 0 && (unsigned long)v > p->base)
			p->base = (unsigned long)v;
		p->wrote = 0;
		for (i = 0; merge && i < nold; i++) {
			if (!strcmp(old[i].path, p->path)) {
				p->base = old[i].base;
				p->capped = old[i].capped;
				break;
			}
		}
		n++;
	}
	closedir(d);
	npol = n;
}

static void load_conf(void)
{
	FILE *f;
	char line[256];

	ntier = 0;
	f = fopen(CONF, "r");
	while (f && fgets(line, sizeof(line), f)) {
		char *p = line;
		long long v;
		unsigned long b, l;

		while (*p == ' ' || *p == '\t')
			p++;
		if (*p == '#' || *p == '\n' || !*p)
			continue;
		if (!strncasecmp(p, "SAMPLE_MS=", 10)) {
			sample_ms = atoi(p + 10);
			continue;
		}
		if (!strncasecmp(p, "HOLD_MS=", 8)) {
			hold_ms = atoi(p + 8);
			continue;
		}
		if (!strncasecmp(p, "V_FLOOR_MIN=", 12)) {
			vfloor_min = atol(p + 12);
			continue;
		}
		if (sscanf(p, "%lld:%lu:%lu", &v, &b, &l) == 3 && ntier < MAXTIER) {
			tiers[ntier].vbat = (long)v;
			tiers[ntier].big = b;
			tiers[ntier].little = l;
			ntier++;
		}
	}
	if (f)
		fclose(f);

	/* 必须"电压从高到低"排列，tier_for() 才是线性查找 */
	{
		int i, j;

		for (i = 1; i < ntier; i++) {
			struct tier t = tiers[i];

			for (j = i - 1; j >= 0 && tiers[j].vbat < t.vbat; j--)
				tiers[j + 1] = tiers[j];
			tiers[j + 1] = t;
		}
	}
	if (!ntier) {	/* 配置缺失时的保守默认，两台机器实测出来的 */
		tiers[0] = (struct tier){ 3960000, 2587000, 2002000 };
		tiers[1] = (struct tier){ 3880000, 1885000, 1800000 };
		tiers[2] = (struct tier){ 3800000, 1677000, 1547000 };
		tiers[3] = (struct tier){ 3740000, 1300000, 1300000 };
		tiers[4] = (struct tier){ 3660000, 1000000, 1000000 };
		tiers[5] = (struct tier){ 3600000, 676000, 800000 };
		ntier = 6;
	}
	if (sample_ms < 50)
		sample_ms = 50;
	if (hold_ms < sample_ms)
		hold_ms = sample_ms;
}

static int tier_for(long v)
{
	int i;

	for (i = 0; i < ntier; i++)
		if (v >= tiers[i].vbat)
			return i;
	return ntier - 1;
}

/* idx = 0 表示"不压"（回到用户上限） */
static void apply_tier(int idx)
{
	int i;

	if (idx >= ntier)
		idx = ntier - 1;
	for (i = 0; i < npol; i++) {
		struct policy *p = &pol[i];
		char tmp[PATH_MAX];
		long v;
		unsigned long want, cur;

		snprintf(tmp, sizeof(tmp), "%s/scaling_max_freq", p->path);
		if (read_long(tmp, &v) < 0)
			continue;
		cur = (unsigned long)v;

		if (idx == 0) {
			if (!p->capped) {
				/*
				 * 跟随"用户上限"= 未压时见过的**最大值**，不能直接取当前值：
				 * scaling_max_freq 是**生效值**，内核的 freq_qos
				 * （battery-headroom）和 thermal cooling 都会把它压低，
				 * 直接把瞬时值当上限的话，一次热降频就会把上限锁死在
				 * 338 MHz（2026-11-17 实测：重启服务后 base 变成 338000，
				 * 再也升不回去）。qos/thermal 只会降不会升，所以取最大值
				 * 最终会收敛到用户真正设的上限（full=2587 / eco=1677）。
				 */
				if (cur > p->base)
					p->base = cur;
				else if (cur < p->base) {
					/* 上一轮可能留下低上限（或内核 qos/thermal 把它
					 * 压下去过）：回到用户上限，内核自己会再夹。
					 * 生效值可能永远低于 base（qos 在压），所以记住
					 * 上次写过的值，避免每 250 ms 重复写同一个数。 */
					if (p->wrote != p->base &&
					    write_ulong(tmp, p->base) == 0)
						p->wrote = p->base;
				}
				continue;
			}
			if (p->wrote == p->base) {
				p->capped = 0;
				continue;
			}
			if (write_ulong(tmp, p->base) == 0) {
				p->wrote = p->base;
				p->capped = 0;
			}
			continue;
		}

		want = p->big ? tiers[idx].big : tiers[idx].little;
		if (want > p->base)
			want = p->base;		/* 不越过用户上限（eco 等） */
		if (want > p->cpuinfo_max)
			want = p->cpuinfo_max;
		if (want < p->cpuinfo_min)
			want = p->cpuinfo_min;
		if (want == cur) {
			p->capped = 1;
			continue;
		}
		if (want > cur && !p->capped)
			continue;		/* 现在已经被压得更低（qos/eco），别抬 */
		if (p->wrote == want) {
			p->capped = 1;
			continue;
		}
		if (write_ulong(tmp, want) == 0) {
			p->wrote = want;
			p->capped = 1;
		}
	}
}

static long median3(long a, long b, long c)
{
	if (a > b) {
		long t = a;

		a = b;
		b = t;
	}
	if (b > c)
		b = c;
	return a > b ? a : b;
}

static void status(void)
{
	long v = read_vbat(), c = 0;
	char st[32] = "";
	int i, fd, n;

	if (v > 0)
		printf("电压        : %ld mV\n", v / 1000);
	else
		printf("电压        : 读不到（FGADC 未就绪？）\n");
	if (read_long(CUR, &c) == 0)
		printf("电流        : %ld mA（负=放电）\n", c / 1000);
	fd = open(STATUS, O_RDONLY);
	if (fd >= 0) {
		n = read(fd, st, sizeof(st) - 1);
		close(fd);
		if (n > 0) {
			st[n] = 0;
			st[strcspn(st, "\n")] = 0;
			printf("状态        : %s\n", st);
		}
	}
	for (i = 0; i < npol; i++) {
		struct policy *p = &pol[i];
		char tmp[PATH_MAX];
		long cur = 0;

		snprintf(tmp, sizeof(tmp), "%s/scaling_max_freq", p->path);
		read_long(tmp, &cur);
		printf("%-11s : 上限 %ld kHz（硬件最高 %lu）%s\n", p->path + strlen(CPUFREQ) + 1,
		       cur, p->cpuinfo_max, p->capped ? " [本程序压过]" : "");
	}
	printf("档位表      : %d 档，采样 %d ms，升档需稳定 %d ms\n", ntier,
	       sample_ms, hold_ms);
	for (i = 0; i < ntier; i++)
		printf("  电压 ≥ %ld mV → A72 %lu MHz / A53 %lu MHz\n",
		       tiers[i].vbat / 1000, tiers[i].big / 1000,
		       tiers[i].little / 1000);
}

int main(int argc, char **argv)
{
	int i, last = -1, up = 0, rescan = 0;
	long hist[SAMPLES] = { 0 };
	int once = 0, show = 0;

	if (argc > 1) {
		if (!strcmp(argv[1], "--status") || !strcmp(argv[1], "-s"))
			show = 1;
		else if (!strcmp(argv[1], "--once"))
			once = 1;
		else {
			fprintf(stderr, "用法: gemini-power-guard [--status|--once]\n");
			return 2;
		}
	}

	load_conf();
	scan_policies(0);

	if (show) {
		status();
		return npol ? 0 : 1;
	}
	if (!npol) {
		/*
		 * 开机时 cpufreq-dt 还没绑定（cpufreq-dt-order.timer 会在多用户之后补），
		 * 以前直接 exit 1，于是单元 Restart=always/RestartSec=10 反复重启，
		 * 每次都往 journal 里写三条 FAILURE（2026-11-17 实测 4 次，
		 * `systemd-analyze blame` 里也显示成 10 s）。这里自己原地等，最多
		 * GUARD_WAIT_SECS 秒；等到了就正常跑，等不到才退出让 systemd 再来。
		 */
		int waited = 0;

		while (waited < GUARD_WAIT_SECS) {
			sleep(1);
			waited++;
			scan_policies(0);
			if (npol)
				break;
		}
		if (!npol) {
			logmsg("等了 %d 秒仍然找不到 cpufreq policy，交给 systemd 重试", waited);
			return 1;
		}
		logmsg("等了 %d 秒才出现 cpufreq policy（cpufreq-dt 晚绑定）", waited);
	}

	if (once) {
		long v = read_vbat();
		int t = v > 0 ? tier_for(v) : 0;

		if (v > 0)
			printf("电压 %ld mV → 档位 %d（A72 %lu MHz / A53 %lu MHz）\n",
			       v / 1000, t, tiers[t].big / 1000,
			       tiers[t].little / 1000);
		else
			printf("电压读不到，按不压处理\n");
		apply_tier(t);
		status();
		return 0;
	}

	for (i = 0; i < SAMPLES; i++) {
		hist[i] = read_vbat();
		if (hist[i] < 0)
			hist[i] = 0;
	}
	last = 0;
	apply_tier(0);
	logmsg("启动：%d 个 policy，%d 档，采样 %d ms", npol, ntier, sample_ms);

	for (;;) {
		long v, m;
		int t;
		struct timespec ts = { 0, (long)sample_ms * 1000000L };

		nanosleep(&ts, NULL);

		/* 每 2 s 重扫一次：A72 的 policy 可能刚上线（换档位后立刻压它） */
		if (++rescan * sample_ms >= 2000) {
			int had = npol;

			rescan = 0;
			scan_policies(1);
			if (npol != had)
				logmsg("policy 数量 %d → %d（A72 上/下线？）", had, npol);
			apply_tier(last);
			if (!npol)
				continue;
		}

		v = read_vbat();
		if (v > 0) {
			hist[0] = hist[1];
			hist[1] = hist[2];
			hist[2] = v;
		}
		m = median3(hist[0], hist[1], hist[2]);
		if (m <= 0)
			continue;

		t = tier_for(m);
		if (t > last) {			/* 掉压：立刻降档 */
			logmsg("电压 %ld mV → 降到档 %d（A72 %lu MHz / A53 %lu MHz）",
			       m / 1000, t, tiers[t].big / 1000,
			       tiers[t].little / 1000);
			apply_tier(t);
			last = t;
			up = 0;
			continue;
		}
		if (t < last) {			/* 回升：稳定 hold_ms 再升一档 */
			if (++up >= hold_ms / sample_ms) {
				int nt = last - 1;

				logmsg("电压 %ld mV → 升到档 %d（A72 %lu MHz / A53 %lu MHz）",
				       m / 1000, nt, tiers[nt].big / 1000,
				       tiers[nt].little / 1000);
				apply_tier(nt);
				last = nt;
				up = 0;
			}
			continue;
		}
		up = 0;
		if (last == 0)
			apply_tier(0);		/* 跟随用户可能刚改的上限 */
	}
	return 0;
}
