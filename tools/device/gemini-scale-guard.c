// SPDX-License-Identifier: GPL-2.0-only
/*
 * gemini-scale-guard —— KDE 显示缩放的引导环熔断器 + 运行时看门狗。
 *
 * 历史：这块板子设分数缩放（1.25 / 1.5）曾经让 KWin 编译出一个 Mesa Midgard
 * (Mali-T880) 无法分配寄存器的场景着色器，panfrost 刷 "js fault ... INSTR_INVALID_ENC"
 * 和 "Gave up allocating registers"，KWin 90% CPU 黑屏；坏值存在 kwinoutputconfig.json
 * 里，每次开机都复发（只能冷启动救）。2026-11-03 用 Mesa 26.2.6 / kwin 6.8.2 复测
 * 1.25/1.5/1.75/2 都正常，所以分数缩放重新允许 —— 但不能保证下次 Mesa 更新不把它带
 * 回来，而"口袋里黑屏"很贵。所以这个守卫只对真实证据反应：
 *
 *   --start  在 ~/.zprofile 里、startplasma-wayland 之前跑。
 *            若配置里的缩放等于 *pending*（上次会话没确认过）且存在已知良好值，
 *            就在 KWin 起来之前改回已知良好值。
 *   --watch  startplasma 之后在后台跑。
 *            60 s 没有 panfrost 报错 → 记当前值为已知良好；之后出现报错且当前是
 *            分数缩放 → 实时回退（kscreen-doctor + 直接改配置）。
 *
 * 状态在 ~/.config/gemini-scale.state（"good=1.25 pending=1.5"）。
 * 退出码永远是 0：绝不能因为它坏了而起不来会话。
 *
 * 2026-11-19 由 Python 版改写（常驻 20.6 MB → ~1.2 MB）。JSON 处理刻意做成
 * "只替换 scale 的数值跨度"，其余字节原样保留：KWin 的配置键是排序过的，
 * 同一个输出对象里 "scale" 一定跟在 "connectorName" 之后、下一个对象之前。
 */
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define LOGPATH "/tmp/gemini-scale-guard.log"
#define CONNECTOR "DSI-1"
#define WATCH_PERIOD 15

static char cfgpath[512];
static char statepath[512];

static void logmsg(const char *fmt, ...)
{
	char msg[512];
	char ts[16];
	time_t now = time(NULL);
	struct tm lt;
	va_list ap;
	FILE *f;

	va_start(ap, fmt);
	vsnprintf(msg, sizeof(msg), fmt, ap);
	va_end(ap);
	localtime_r(&now, &lt);
	snprintf(ts, sizeof(ts), "%02d:%02d:%02d", lt.tm_hour, lt.tm_min,
		 lt.tm_sec);
	f = fopen(LOGPATH, "a");
	if (f) {
		fprintf(f, "%s %s\n", ts, msg);
		fclose(f);
	}
}

static char *read_file(const char *path, size_t *len)
{
	FILE *f = fopen(path, "r");
	char *buf;
	long size;

	if (!f)
		return NULL;
	if (fseek(f, 0, SEEK_END) || (size = ftell(f)) < 0 ||
	    fseek(f, 0, SEEK_SET)) {
		fclose(f);
		return NULL;
	}
	buf = malloc((size_t)size + 1);
	if (!buf) {
		fclose(f);
		return NULL;
	}
	if (fread(buf, 1, (size_t)size, f) != (size_t)size) {
		free(buf);
		fclose(f);
		return NULL;
	}
	buf[size] = '\0';
	if (len)
		*len = (size_t)size;
	fclose(f);
	return buf;
}

/*
 * 在文本里定位 CONNECTOR 那个输出对象的 "scale" 数值跨度。
 * 成功返回 0 并给出 [start, end) 与解析值。
 */
static int find_scale(const char *text, size_t *start, size_t *end,
		      double *value)
{
	const char *p = text;

	while ((p = strstr(p, "\"connectorName\""))) {
		const char *quote = strchr(p, '"');	/* 键的开引号 */
		const char *val;
		const char *scale, *nextobj, *np;

		/* 找 "connectorName" 之后的值字符串 */
		val = strchr(p + 15, ':');
		if (!val)
			return -1;
		val = strchr(val, '"');
		if (!val)
			return -1;
		val++;
		if (strncmp(val, CONNECTOR, strlen(CONNECTOR))) {
			p = quote + 1;
			continue;
		}
		/* 同一个对象内的 "scale"：在下一个 "connectorName" 之前 */
		scale = strstr(val, "\"scale\"");
		nextobj = strstr(val, "\"connectorName\"");
		if (!scale || (nextobj && nextobj < scale))
			return -1;
		np = strchr(scale, ':');
		if (!np)
			return -1;
		np++;
		while (*np && isspace((unsigned char)*np))
			np++;
		{
			char *endp = NULL;
			double v = strtod(np, &endp);

			if (!endp || endp == np)
				return -1;
			*start = (size_t)(np - text);
			*end = (size_t)(endp - text);
			*value = v;
		}
		return 0;
	}
	return -1;
}

/* 返回配置里该输出的 scale；没有/读不到返回 -1 */
static double current_scale(void)
{
	size_t len = 0, start, end;
	double v;
	char *text = read_file(cfgpath, &len);

	if (!text)
		return -1.0;
	if (find_scale(text, &start, &end, &v)) {
		free(text);
		return -1.0;
	}
	free(text);
	return v;
}

/* 用新值替换 scale 的数值跨度，其余字节原样保留 */
static int set_scale(double value)
{
	size_t len = 0, start, end;
	char num[32], *text;
	double current;
	FILE *f;
	int fd, n;

	text = read_file(cfgpath, &len);
	if (!text)
		return 0;
	/* 注意：find_scale 会回填当前值，别让它覆盖要写的新值 */
	if (find_scale(text, &start, &end, &current)) {
		free(text);
		return 0;
	}
	n = snprintf(num, sizeof(num), "%g", value);

	{
		char tmp[600];
		struct stat st;
		int have = stat(cfgpath, &st) == 0;

		snprintf(tmp, sizeof(tmp), "%s.tmp", cfgpath);
		fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
		if (fd < 0) {
			free(text);
			return 0;
		}
		f = fdopen(fd, "w");
		if (!f) {
			close(fd);
			unlink(tmp);
			free(text);
			return 0;
		}
		if (fwrite(text, 1, start, f) != start ||
		    fwrite(num, 1, (size_t)n, f) != (size_t)n ||
		    fwrite(text + end, 1, len - end, f) != len - end) {
			fclose(f);
			unlink(tmp);
			free(text);
			return 0;
		}
		fflush(f);
		if (have)
			(void)chmod(tmp, st.st_mode & 07777);
		fclose(f);
		if (rename(tmp, cfgpath)) {
			unlink(tmp);
			free(text);
			return 0;
		}
	}
	free(text);
	return 1;
}

/* 状态文件读写 */
static void read_state(double *good, double *pending, int *hasgood,
		       int *haspending)
{
	FILE *f = fopen(statepath, "r");
	char line[128];

	*hasgood = *haspending = 0;
	if (!f)
		return;
	while (fgets(line, sizeof(line), f)) {
		double v;

		if (sscanf(line, "good=%lf", &v) == 1) {
			*good = v;
			*hasgood = 1;
		} else if (sscanf(line, "pending=%lf", &v) == 1) {
			*pending = v;
			*haspending = 1;
		}
	}
	fclose(f);
}

static void write_state(double good, int hasgood, double pending)
{
	FILE *f = fopen(statepath, "w");

	if (!f)
		return;
	if (hasgood)
		fprintf(f, "good=%g\n", good);
	fprintf(f, "pending=%g\n", pending);
	fclose(f);
}

/* 跑一个命令（fork/exec，不经 shell），返回它的退出码；失败返回 -1 */
static int run_cmd(char *const argv[])
{
	pid_t pid;
	int status;

	pid = fork();
	if (pid < 0)
		return -1;
	if (pid == 0) {
		execvp(argv[0], argv);
		_exit(127);
	}
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
		;
	if (!WIFEXITED(status))
		return -1;
	return WEXITSTATUS(status);
}

/* 会话环境里跑 kscreen-doctor（Wayland 需要 XDG_RUNTIME_DIR/WAYLAND_DISPLAY） */
static int kscreen(const char *arg)
{
	char rt[64], wd[64] = "wayland-1", dbus[96];
	char *argv[3];
	DIR *d;

	snprintf(rt, sizeof(rt), "/run/user/%d", (int)getuid());
	snprintf(dbus, sizeof(dbus), "unix:path=%s/bus", rt);

	d = opendir(rt);
	if (d) {
		struct dirent *de;

		while ((de = readdir(d))) {
			if (!strncmp(de->d_name, "wayland-", 8) &&
			    !strstr(de->d_name, ".lock")) {
				snprintf(wd, sizeof(wd), "%.63s", de->d_name);
				break;
			}
		}
		closedir(d);
	}

	setenv("XDG_RUNTIME_DIR", rt, 1);
	setenv("WAYLAND_DISPLAY", wd, 1);
	setenv("DBUS_SESSION_BUS_ADDRESS", dbus, 1);
	setenv("QT_QPA_PLATFORM", "wayland", 1);

	argv[0] = "kscreen-doctor";
	argv[1] = (char *)arg;
	argv[2] = NULL;
	return run_cmd(argv);
}

/* 统计 dmesg 里 panfrost 故障行数 */
static int fault_count(void)
{
	FILE *p = popen("dmesg 2>/dev/null", "r");
	char line[512];
	int n = 0;

	if (!p)
		return 0;
	while (fgets(line, sizeof(line), p)) {
		if (strstr(line, "js fault") ||
		    strstr(line, "Gave up allocating registers") ||
		    strstr(line, "INSTR_INVALID_ENC"))
			n++;
	}
	pclose(p);
	return n;
}

static double kwin_cpu(void)
{
	FILE *p = popen("ps -o %cpu= -C kwin_wayland 2>/dev/null", "r");
	char buf[256];
	double best = 0.0;

	if (!p)
		return 0.0;
	while (fgets(buf, sizeof(buf), p)) {
		double v = atof(buf);

		if (v > best)
			best = v;
	}
	pclose(p);
	return best;
}

static void do_start(void)
{
	double value = current_scale(), good = 0.0, pending = 0.0;
	int hasgood = 0, haspending = 0;

	if (value < 0.0)
		return;
	read_state(&good, &pending, &hasgood, &haspending);
	if (hasgood && haspending && value == pending && value != good) {
		logmsg("%g was pending and never confirmed: revert to %g", value,
		       good);
		if (set_scale(good))
			value = good;
	}
	write_state(good, hasgood, value);
}

static void do_watch(void)
{
	int confirmed = 0, base = fault_count();

	for (;;) {
		double value;
		int f;

		sleep(WATCH_PERIOD);
		value = current_scale();
		if (value < 0.0)
			continue;
		f = fault_count();
		if (!confirmed && f <= base) {
			write_state(value, 1, value);
			confirmed = 1;
			logmsg("scale %g confirmed good", value);
		}
		if (f > base) {
			double rounded = (double)(long)(value + 0.5);
			int fractional = value - rounded > 0.01 ||
					 rounded - value > 0.01;

			if (!fractional) {
				base = f;
				continue;
			}
			if (rounded < 1.0)
				rounded = 1.0;
			logmsg("panfrost fault with scale %g -> revert to %g",
			       value, rounded);
			{
				char arg[64];
				int rc;

				snprintf(arg, sizeof(arg), "output.%s.scale.%g",
					 CONNECTOR, rounded);
				rc = kscreen(arg);
				set_scale(rounded);
				write_state(rounded, 1, rounded);
				if (rc != 0) {
					double cpu = kwin_cpu();

					if (cpu > 80.0) {
						char *argv[3] = { "systemctl",
								  "reboot", NULL };

						logmsg("KWin looks stuck (cpu %.1f), rebooting",
						       cpu);
						if (fork() == 0) {
							execvp(argv[0], argv);
							_exit(127);
						}
					}
				}
			}
			base = f;
			confirmed = 1;
		}
	}
}

int main(int argc, char **argv)
{
	const char *home = getenv("HOME");
	int i;

	if (!home || !*home)
		home = "/root";
	snprintf(cfgpath, sizeof(cfgpath), "%s/.config/kwinoutputconfig.json",
		 home);
	snprintf(statepath, sizeof(statepath), "%s/.config/gemini-scale.state",
		 home);

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--start")) {
			do_start();
			return 0;
		}
		if (!strcmp(argv[i], "--watch")) {
			do_watch();
			return 0;
		}
	}
	fprintf(stderr,
		"用法：gemini-scale-guard --start | --watch\n"
		"  --start  startplasma-wayland 之前跑：上次没确认的分数缩放回退到已知良好值\n"
		"  --watch  startplasma 之后跑：60 s 无报错记为良好，之后有报错就实时回退\n");
	return 0;
}
