// SPDX-License-Identifier: GPL-2.0-only
/*
 * gemini-lid-watch —— 监听 SW_LID（合盖开关），把合盖/开盖交给 gemini-lid-power。
 *
 * 2026-11-19 由 Python 版改写：常驻进程的 RSS 从 16 MB 降到 ~1.4 MB，
 * 行为逐条对齐（见下），因为原版踩过的坑都是真机上真出过的：
 *
 *  - 事件会丢（驱动重探、evdev 缓存、suspend），所以除了读事件，每 5 s 还用
 *    EVIOCGSW 主动读一次真实状态纠正（"开盖黑屏"的主因就是这条丢了事件）；
 *  - 打开设备时先用 EVIOCGSW 同步一次，否则 last 为空时丢了事件永远认为没变化；
 *  - SW_LID 设备全部消失（驱动异常）→ 恢复亮度；
 *  - SIGTERM/SIGINT → 有合盖状态就先恢复亮度再退出；
 *  - 启动对账：盖开着却有 /run/gemini-lid-power.state → 恢复；盖合着却没有状态
 *    （意外重启）→ 补做一次合盖；读不到开关状态时什么都不做。
 *
 * 真正的"到点必恢复"由 gemini-lid-power 里的 systemd 定时器兜底，不依赖本进程。
 */
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <syslog.h>
#include <unistd.h>

#define HANDLER "/usr/local/bin/gemini-lid-power"
#define STATEDIR "/run"
#define STATEFILE STATEDIR "/gemini-lid-power.state"
#define MAXDEVS 8

static volatile sig_atomic_t stopping;

static void logmsg(const char *fmt, ...)
{
	char buf[512];
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	syslog(LOG_INFO, "%s", buf);
	fprintf(stderr, "[lid-watch] %s\n", buf);
	fflush(stderr);
}

static int state_exists(void)
{
	struct stat st;

	return stat(STATEFILE, &st) == 0;
}

/* 同步调用 handler，等它跑完：合盖/开盖动作有先后顺序，不能并发。 */
static void call_handler(const char *state)
{
	pid_t pid;
	int status;

	logmsg("调用 handler: %s", state);
	pid = fork();
	if (pid < 0) {
		logmsg("fork 失败: %s", strerror(errno));
		return;
	}
	if (pid == 0) {
		execl(HANDLER, HANDLER, state, (char *)NULL);
		_exit(127);
	}
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
		;
}

/* 读一次开关状态：1=合着 0=开着 -1=读不到 */
static int lid_closed_now(const char *dev)
{
	int fd, ret = -1;
	unsigned char bits[(SW_MAX + 8) / 8];

	fd = open(dev, O_RDONLY | O_NONBLOCK);
	if (fd < 0)
		return -1;
	memset(bits, 0, sizeof(bits));
	if (ioctl(fd, EVIOCGSW(sizeof(bits)), bits) >= 0)
		ret = !!(bits[SW_LID / 8] & (1 << (SW_LID % 8)));
	close(fd);
	return ret;
}

/* 收集所有带 SW_LID 能力的 /dev/input/eventN */
static int lid_devices(char devs[][32], int max)
{
	glob_t g;
	size_t i;
	int n = 0;

	if (glob("/sys/class/input/event*/device/capabilities/sw", 0, NULL, &g))
		return 0;
	for (i = 0; i < g.gl_pathc && n < max; i++) {
		char buf[32] = "";
		unsigned long long mask = 0;
		FILE *f = fopen(g.gl_pathv[i], "r");
		char *slash;
		const char *name;

		if (!f)
			continue;
		if (!fgets(buf, sizeof(buf), f)) {
			fclose(f);
			continue;
		}
		fclose(f);
		mask = strtoull(buf, NULL, 16);
		if (!(mask & (1ULL << SW_LID)))
			continue;
		/* .../event*\/device/capabilities/sw → eventN */
		slash = strrchr(g.gl_pathv[i], '/');	/* sw */
		if (!slash)
			continue;
		*slash = '\0';
		slash = strrchr(g.gl_pathv[i], '/');	/* capabilities */
		if (!slash)
			continue;
		*slash = '\0';
		slash = strrchr(g.gl_pathv[i], '/');	/* device */
		if (!slash)
			continue;
		name = slash + 1;
		snprintf(devs[n], sizeof(devs[0]), "/dev/input/%s", name);
		n++;
	}
	globfree(&g);
	return n;
}

/* 综合所有设备的状态：1=合着 0=开着 -1=未知 */
static int lid_state(void)
{
	char devs[MAXDEVS][32];
	int n = lid_devices(devs, MAXDEVS), i, closed = 0, known = 0;

	for (i = 0; i < n; i++) {
		int s = lid_closed_now(devs[i]);

		if (s < 0)
			continue;
		known = 1;
		if (s)
			closed = 1;
	}
	if (!known)
		return -1;
	return closed;
}

static void reconcile(void)
{
	int closed = lid_state();

	if (state_exists()) {
		if (closed == 1) {
			logmsg("启动对账：盖仍是合着的，保持现状");
		} else if (closed == 0) {
			logmsg("启动对账：发现残留的合盖状态但盖是开的 → 恢复亮度");
			call_handler("opened");
		}
		return;
	}
	if (closed == 1) {
		logmsg("启动对账：盖是合着的但没有合盖状态（多半是意外重启）→ 补做合盖");
		call_handler("closed");
	}
}

static void on_signal(int sig)
{
	stopping = sig;
}

int main(void)
{
	char devs[MAXDEVS][32];
	struct pollfd pfd[MAXDEVS];
	int fddev[MAXDEVS];
	int slots[MAXDEVS];
	int last = -1, n = 0, i, watching = 0;

	openlog("gemini-lid-watch", LOG_PID, LOG_DAEMON);
	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	signal(SIGHUP, SIG_IGN);

	reconcile();

	for (i = 0; i < MAXDEVS; i++)
		fddev[i] = -1;

	n = lid_devices(devs, MAXDEVS);
	logmsg("启动，当前 SW_LID 设备: %d 个", n);

	for (;;) {
		char now_devs[MAXDEVS][32];
		int m, j;

		if (stopping)
			break;

		/* 每轮都重扫设备列表：驱动重探后会换 eventN */
		m = lid_devices(now_devs, MAXDEVS);
		if (m == 0 && watching) {
			logmsg("SW_LID 设备全部消失 → 恢复亮度");
			call_handler("opened");
			for (i = 0; i < MAXDEVS; i++) {
				if (fddev[i] >= 0)
					close(fddev[i]);
				fddev[i] = -1;
			}
			watching = 0;
			last = -1;
			sleep(3);
			continue;
		}

		for (i = 0; i < m; i++) {
			int already = 0, fd, slot = -1;

			for (j = 0; j < MAXDEVS; j++)
				if (fddev[j] >= 0 && !strcmp(devs[j], now_devs[i]))
					already = 1;
			if (already)
				continue;
			fd = open(now_devs[i], O_RDONLY | O_NONBLOCK);
			if (fd < 0) {
				logmsg("打开 %s 失败: %s", now_devs[i],
				       strerror(errno));
				continue;
			}
			for (j = 0; j < MAXDEVS; j++)
				if (fddev[j] < 0) {
					slot = j;
					break;
				}
			if (slot < 0) {
				close(fd);
				continue;
			}
			fddev[slot] = fd;
			memcpy(devs[slot], now_devs[i], sizeof(devs[slot]));
			watching = 1;
			logmsg("监听 %s", devs[slot]);
			/* 刚打开时同步一次真实状态，否则丢了事件会一直认为没变化 */
			if (last < 0) {
				int s = lid_state();

				if (s >= 0) {
					last = s;
					logmsg("同步开关状态: %s",
					       last ? "closed" : "opened");
				}
			}
		}

		n = 0;
		for (i = 0; i < MAXDEVS; i++) {
			if (fddev[i] < 0)
				continue;
			pfd[n].fd = fddev[i];
			pfd[n].events = POLLIN;
			pfd[n].revents = 0;
			slots[n] = i;
			n++;
		}
		if (n == 0) {
			sleep(2);
			continue;
		}

		i = poll(pfd, n, 5000);
		if (i < 0) {
			if (errno == EINTR)
				continue;
			sleep(1);
			continue;
		}
		if (i == 0) {
			/* 事件兜底：5 s 没事件就自己读真实状态（事件会丢） */
			int s = lid_state();

			if (s >= 0 && s != last) {
				logmsg("事件疑似丢失：实际状态 %s（上次 %s）→ 主动纠正",
				       s ? "closed" : "opened",
				       last < 0 ? "unknown" :
				       (last ? "closed" : "opened"));
				last = s;
				call_handler(s ? "closed" : "opened");
			}
			continue;
		}

		for (i = 0; i < n; i++) {
			struct input_event ev[64];
			ssize_t got;
			size_t k;

			if (!(pfd[i].revents & (POLLIN | POLLERR | POLLHUP)))
				continue;
			got = read(pfd[i].fd, ev, sizeof(ev));
			if (got <= 0) {
				if (got < 0 && (errno == EAGAIN || errno == EINTR))
					continue;
				logmsg("读事件失败: %s → 关闭该设备重新扫",
				       got < 0 ? strerror(errno) : "EOF");
				close(pfd[i].fd);
				fddev[slots[i]] = -1;
				continue;
			}
			for (k = 0; k < (size_t)got / sizeof(ev[0]); k++) {
				int s;

				if (ev[k].type != EV_SW || ev[k].code != SW_LID)
					continue;
				s = ev[k].value ? 1 : 0;
				if (s == last)
					continue;
				last = s;
				call_handler(s ? "closed" : "opened");
			}
		}
	}

	logmsg("收到信号 %d，恢复亮度后退出", (int)stopping);
	if (state_exists())
		call_handler("opened");
	closelog();
	return 0;
}
