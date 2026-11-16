/* gemini-input-activity —— 读 /dev/input/event* 判断有没有真实输入。
 *
 * 为什么要这个：这台机器的键盘被 keyd 用 EVIOCGRAB 抓走、触摸屏被
 * TouchpadEmulator 抓走，而 systemd-logind 的 IdleHint 在它们身上不会清零
 * （2026-11-15 实测：注入按键后 IdleHint 仍是 yes，gemini-idle-dim 于是在
 * 用户正在按键时把背光关掉，而且再也不恢复）。所以 idle-dim 不再看 logind，
 * 直接读 /dev/input/event*：物理键盘被 grab 了没关系，keyd 的 virtual keyboard、
 * TouchpadEmulator 的 virtual pointer 都会产生事件。
 *
 * 用法：
 *     gemini-input-activity [秒数]        等 N 秒；有输入 exit 0，超时 exit 1
 *     gemini-input-activity --watch FIFO  常驻；有输入时往 FIFO 写一个字节
 *                                        （最多 5 次/秒）
 * 退出码：
 *     0 = 这段时间内有输入（按键/移动/触摸）
 *     1 = 超时，没有任何输入
 *     2 = 参数错误 / FIFO 打不开
 *
 * 只统计 EV_KEY / EV_REL / EV_ABS；EV_SYN、EV_MSC 是内核记账，EV_SW（合盖开关）
 * 交给 gemini-lid-power，不算用户活动。
 *
 * 原实现是 python3（每次调用 103 ms 的解释器启动 + select 轮询），而 idle-dim 的
 * 判定路径是延迟/功耗敏感的常驻循环，所以换成 C：启动 <2 ms，稳态 0% CPU
 * （select 阻塞，只在真的有事件时醒）。
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/select.h>

#include <linux/input.h>

#ifndef EV_KEY
#define EV_SYN 0x00
#define EV_KEY 0x01
#define EV_REL 0x02
#define EV_ABS 0x03
#endif

#define DEV_INPUT "/dev/input"
#define MAX_DEV 64
#define DRAIN_EVENTS 64 /* 一次 read 最多吃多少个事件（同 python 版） */

struct dev {
	char path[PATH_MAX];
	int fd;
	int used;
};

static struct dev devs[MAX_DEV];

static double now_mono(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int dev_index(const char *path)
{
	for (int i = 0; i < MAX_DEV; i++)
		if (devs[i].used && !strcmp(devs[i].path, path))
			return i;
	return -1;
}

/* 每秒重扫一次：USB 键鼠、新的 virtual device 热插拔也能被发现 */
static void rescan(void)
{
	DIR *d;
	struct dirent *de;

	/* 先摘掉消失的设备 */
	for (int i = 0; i < MAX_DEV; i++) {
		if (!devs[i].used)
			continue;
		if (access(devs[i].path, F_OK) == 0)
			continue;
		close(devs[i].fd);
		devs[i].used = 0;
	}

	d = opendir(DEV_INPUT);
	if (!d)
		return;
	while ((de = readdir(d))) {
		char path[PATH_MAX];
		int fd, slot = -1;

		if (strncmp(de->d_name, "event", 5) != 0)
			continue;
		snprintf(path, sizeof(path), DEV_INPUT "/%s", de->d_name);
		if (dev_index(path) >= 0)
			continue;
		for (int i = 0; i < MAX_DEV; i++) {
			if (!devs[i].used) {
				slot = i;
				break;
			}
		}
		if (slot < 0)
			continue;
		fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0)
			continue;
		snprintf(devs[slot].path, sizeof(devs[slot].path), "%s", path);
		devs[slot].fd = fd;
		devs[slot].used = 1;
	}
	closedir(d);
}

/* 读走一个 fd 里的事件；有按键/移动/触摸返回 1 */
static int drain(int fd)
{
	struct input_event ev[DRAIN_EVENTS];
	ssize_t n = read(fd, ev, sizeof(ev));
	int cnt;

	if (n <= 0)
		return 0;
	cnt = (int)(n / (ssize_t)sizeof(ev[0]));
	for (int i = 0; i < cnt; i++) {
		if (ev[i].type == EV_KEY || ev[i].type == EV_REL ||
		    ev[i].type == EV_ABS)
			return 1;
	}
	return 0;
}

/* 等一轮（最多 timeout 秒）：返回 1 = 有活动，0 = 没有 */
static int wait_round(double timeout, int *any_ready)
{
	fd_set rfds;
	int maxfd = -1, ready;
	struct timeval tv;

	rescan();
	FD_ZERO(&rfds);
	for (int i = 0; i < MAX_DEV; i++) {
		if (!devs[i].used)
			continue;
		FD_SET(devs[i].fd, &rfds);
		if (devs[i].fd > maxfd)
			maxfd = devs[i].fd;
	}
	*any_ready = 0;
	if (maxfd < 0) {
		/* 一个输入设备都没有：睡一下再看，别忙等 */
		struct timespec ts = { (time_t)timeout, (long)((timeout - (time_t)timeout) * 1e9) };
		nanosleep(&ts, NULL);
		return 0;
	}
	tv.tv_sec = (time_t)timeout;
	tv.tv_usec = (suseconds_t)((timeout - (double)tv.tv_sec) * 1e6);
	ready = select(maxfd + 1, &rfds, NULL, NULL, &tv);
	if (ready <= 0)
		return 0;

	for (int i = 0; i < MAX_DEV; i++) {
		if (!devs[i].used || !FD_ISSET(devs[i].fd, &rfds))
			continue;
		*any_ready = 1;
		if (drain(devs[i].fd))
			return 1;
	}
	return 0;
}

static int wait_once(double timeout)
{
	double deadline = now_mono() + timeout;

	for (;;) {
		double remaining = deadline - now_mono();
		int ready;

		if (remaining <= 0)
			return 1;
		if (wait_round(remaining < 1.0 ? remaining : 1.0, &ready))
			return 0;
	}
}

/* 常驻：有输入就往 FIFO 写一个字节，最多 5 次/秒 */
static int watch(const char *fifo)
{
	int out = open(fifo, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	double last_write = 0.0;

	if (out < 0) {
		fprintf(stderr, "open %s: %s\n", fifo, strerror(errno));
		return 2;
	}
	for (;;) {
		int ready;

		if (wait_round(1.0, &ready)) {
			double now = now_mono();
			/* 鼠标连续移动时不要灌满管道；200 ms 一次足够唤醒 idle-dim */
			if (now - last_write >= 0.2) {
				ssize_t w = write(out, "x\n", 2);
				(void)w;
				last_write = now;
			}
		}
	}
}

int main(int argc, char **argv)
{
	if (argc >= 2 && !strcmp(argv[1], "--watch")) {
		if (argc != 3) {
			fprintf(stderr, "用法: gemini-input-activity --watch FIFO\n");
			return 2;
		}
		return watch(argv[2]);
	}

	double timeout = 15.0;
	if (argc > 1) {
		char *end = NULL;
		timeout = strtod(argv[1], &end);
		if (!end || *end != '\0' || timeout != timeout)
			return 2;
	}
	if (timeout <= 0)
		return 2;
	return wait_once(timeout);
}
