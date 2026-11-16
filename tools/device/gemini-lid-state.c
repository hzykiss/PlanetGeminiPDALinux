/* gemini-lid-state —— 打印盖子当前的真实状态（closed / open / unknown）。
 *
 * 为什么要有（原实现是 python，启动就要 ~103 ms 的解释器）：
 * `gemini-lid-power` 的"救生定时器"到点时会无条件点亮屏幕，如果那时盖子其实还
 * 合着，就等于把一台合着的机器点着（背光全开 + SoC 全速）。所以定时器到点要先问
 * 一句"盖子到底开没开"，这条路径是**延迟敏感**的，python 的启动开销纯属浪费。
 *
 * 值来自 SW_LID 的**当前状态**（EVIOCGSW ioctl），不是等事件，随时可问。
 * 退出码：0 = 已输出状态；3 = 找不到带 SW_LID 的设备（unknown）。
 *
 * 行为与原 python 版逐字节一致（包括输出格式与 GEMINI_LID_STATE_FAKE）：
 *   gemini-lid-state            → 'closed（/dev/input/event5）'
 *   gemini-lid-state -q/--quiet → 'closed'
 *   GEMINI_LID_STATE_FAKE=closed|open → 直接给出结论（没有真盖子时测逻辑用）
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>

#include <linux/input.h>

#ifndef SW_LID
#define SW_LID 0x00
#endif

#define SYS_INPUT "/sys/class/input"
#define DEV_INPUT "/dev/input"

/* capabilities/sw 里是"最高字在前、空格分隔"的十六进制位图，
 * 所以 SW_LID 落在**最后一个**字的最低位（64 位机器）。这里按通用公式取，
 * 低位字在前/后的差异都能覆盖。 */
static int dev_has_sw_lid(const char *evname)
{
	char path[PATH_MAX];
	char buf[256];
	unsigned long token[8];
	int n = 0;
	unsigned int word_bits = 8 * sizeof(unsigned long);
	unsigned int idx, shift;

	snprintf(path, sizeof(path), SYS_INPUT "/%s/device/capabilities/sw", evname);
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return 0;
	ssize_t r = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (r <= 0)
		return 0;
	buf[r] = '\0';

	for (char *p = strtok(buf, " \t\n"); p && n < (int)(sizeof(token) / sizeof(token[0]));
	     p = strtok(NULL, " \t\n")) {
		unsigned long v = strtoul(p, NULL, 16);
		token[n++] = v;
	}
	if (n == 0)
		return 0;

	/* 内核按"从高到低"打印，最后一个字是最低位那一段 */
	idx = SW_LID / word_bits;      /* 从低位算第几段 */
	shift = SW_LID % word_bits;
	if (idx >= (unsigned int)n)
		return 0;
	return (token[n - 1 - idx] >> shift) & 1UL;
}

static int print_state(const char *dev, int closed, int quiet)
{
	if (quiet)
		printf("%s\n", closed ? "closed" : "open");
	else
		printf("%s（%s）\n", closed ? "closed" : "open", dev);
	return 0;
}

int main(int argc, char **argv)
{
	int quiet = 0;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-q") || !strcmp(argv[i], "--quiet"))
			quiet = 1;
		else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			printf("用法: gemini-lid-state [-q|--quiet]\n"
			       "输出 closed / open / unknown（退出码 3 = 找不到 SW_LID 设备）\n");
			return 0;
		}
	}

	/* 测试用开关：没有真盖子可合的时候验证"定时器到点先看盖子"这条逻辑 */
	const char *fake = getenv("GEMINI_LID_STATE_FAKE");
	if (fake && (!strcmp(fake, "closed") || !strcmp(fake, "open")))
		return print_state("-", !strcmp(fake, "closed"), quiet);

	DIR *d = opendir(SYS_INPUT);
	if (!d) {
		printf("%s\n", quiet ? "unknown" : "unknown（找不到带 SW_LID 的设备）");
		return 3;
	}

	struct dirent *de;
	while ((de = readdir(d))) {
		char dev[PATH_MAX];
		unsigned long sw = 0;
		int fd;

		if (strncmp(de->d_name, "event", 5) != 0)
			continue;
		if (!dev_has_sw_lid(de->d_name))
			continue;

		snprintf(dev, sizeof(dev), DEV_INPUT "/%s", de->d_name);
		fd = open(dev, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0)
			continue;
		if (ioctl(fd, EVIOCGSW(sizeof(sw)), &sw) < 0) {
			close(fd);
			continue;
		}
		close(fd);
		closedir(d);
		return print_state(dev, !!(sw & (1UL << SW_LID)), quiet);
	}
	closedir(d);

	printf("%s\n", quiet ? "unknown" : "unknown（找不到带 SW_LID 的设备）");
	return 3;
}
