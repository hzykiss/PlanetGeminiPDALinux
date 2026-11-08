// SPDX-License-Identifier: GPL-2.0-only
/*
 * gemini-fm-audio —— Gemini（MT6797 + MT6631）FM 的"音频桥"
 *
 * 为什么需要它：这块板子的 FM 音频不走 ALSA 的普通播放路径。tuner 的音频出
 * CONSYS 内部 I2S，进 AFE 的第二路 I2S 输入，再由 "Hostless_FM" 这个没有 DMA
 * 的前级送进编解码器；而且要先把 ADDA 的下行输入从 DL1 切到 I2S0_CH1/CH2。
 * 这两件事任何通用 FM 软件都不会做，所以用它一次搞定，然后就可以用现成的
 * fmtools（fm / fmscan）或者别的 V4L2 收音机程序调台、调音量。
 *
 * 它还有一个作用：一直持有 /dev/radio0。这颗驱动的上电/下电是按"是不是最后
 * 一个打开者"决定的，所以只要它开着，`fm 91.4` 这种一次性调台程序执行完退出
 * 也不会让 tuner 断电。
 *
 * 用法：
 *   gemini-fm-audio on [频率MHz]   起桥（默认 91.4 MHz），后台驻留
 *   gemini-fm-audio off            停桥，交还混音路由
 *   gemini-fm-audio status         看是否在跑、当前频率/信号/立体声
 *   --mono / --volume N(0-15，默认 15=不衰减) / --foreground
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <linux/videodev2.h>
#include <sound/asound.h>

#define RADIO_DEV	"/dev/radio0"
#define SELF		"/usr/local/bin/gemini-fm-audio"
#define PID_FILE	"/run/gemini-fm-audio.pid"
#define AUDIO_HELPER	"/usr/local/bin/gemini-audio"
#define AMIXER		"/usr/bin/amixer"

static int radio = -1, cap_fd = -1, play_fd = -1;
static volatile sig_atomic_t stop;

static struct snd_mask *mask(struct snd_pcm_hw_params *p, int n)
{
	return &p->masks[n - SNDRV_PCM_HW_PARAM_FIRST_MASK];
}

static struct snd_interval *interval(struct snd_pcm_hw_params *p, int n)
{
	return &p->intervals[n - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
}

static void set_mask(struct snd_pcm_hw_params *p, int n, unsigned int bit)
{
	struct snd_mask *m = mask(p, n);

	memset(m, 0, sizeof(*m));
	m->bits[bit >> 5] |= 1U << (bit & 31);
}

static void set_int(struct snd_pcm_hw_params *p, int n, unsigned int v)
{
	struct snd_interval *i = interval(p, n);

	i->min = v;
	i->max = v;
	i->integer = 1;
}

static int find_device(int *card, int *dev)
{
	char line[256];
	FILE *f = fopen("/proc/asound/pcm", "r");
	int found = 0;

	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f))
		if (strstr(line, "Hostless_FM") && sscanf(line, "%d-%d", card, dev) == 2) {
			found = 1;
			break;
		}
	fclose(f);
	return found ? 0 : -1;
}

static int pcm_open(int card, int dev, char dir)
{
	struct snd_pcm_hw_params hw;
	struct snd_pcm_sw_params sw;
	char path[64];
	int fd, n;

	snprintf(path, sizeof(path), "/dev/snd/pcmC%dD%d%c", card, dev, dir);
	fd = open(path, (dir == 'p' ? O_WRONLY : O_RDONLY) | O_NONBLOCK);
	if (fd < 0)
		return -1;
	memset(&hw, 0, sizeof(hw));
	for (n = SNDRV_PCM_HW_PARAM_FIRST_MASK; n <= SNDRV_PCM_HW_PARAM_LAST_MASK; n++)
		memset(mask(&hw, n), 0xff, sizeof(struct snd_mask));
	for (n = SNDRV_PCM_HW_PARAM_FIRST_INTERVAL; n <= SNDRV_PCM_HW_PARAM_LAST_INTERVAL; n++) {
		interval(&hw, n)->min = 0;
		interval(&hw, n)->max = UINT_MAX;
	}
	hw.rmask = ~0U;
	set_mask(&hw, SNDRV_PCM_HW_PARAM_ACCESS, SNDRV_PCM_ACCESS_RW_INTERLEAVED);
	set_mask(&hw, SNDRV_PCM_HW_PARAM_FORMAT, SNDRV_PCM_FORMAT_S16_LE);
	set_mask(&hw, SNDRV_PCM_HW_PARAM_SUBFORMAT, SNDRV_PCM_SUBFORMAT_STD);
	set_int(&hw, SNDRV_PCM_HW_PARAM_CHANNELS, 2);
	set_int(&hw, SNDRV_PCM_HW_PARAM_RATE, 48000);
	set_int(&hw, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, 1024);
	set_int(&hw, SNDRV_PCM_HW_PARAM_PERIODS, 4);
	if (ioctl(fd, SNDRV_PCM_IOCTL_HW_PARAMS, &hw)) {
		close(fd);
		return -1;
	}
	memset(&sw, 0, sizeof(sw));
	sw.period_step = 1;
	sw.avail_min = 1;
	sw.start_threshold = 1;
	/* 永远不因"没有数据"停下：声音是硬件自己搬的。 */
	sw.stop_threshold = LONG_MAX;
	ioctl(fd, SNDRV_PCM_IOCTL_SW_PARAMS, &sw);
	if (ioctl(fd, SNDRV_PCM_IOCTL_PREPARE) || ioctl(fd, SNDRV_PCM_IOCTL_START)) {
		close(fd);
		return -1;
	}
	return fd;
}

/* 输出端：auto（插耳机就走耳机）/ speaker / headphone */
static const char *out_mode = "auto";

static void apply_route(const char *mode)
{
	char cmd[256];
	const char *ch[2] = { "ADDA_DL_CH1 I2S0_CH1", "ADDA_DL_CH2 I2S0_CH2" };
	int i;

	/* 先让正常的扬声器/耳机通路就位（功放/耳机音量、DL1），再把 ADDA
	 * 的输入选到 CONSYS I2S；两条都要，少一条就没声。 */
	snprintf(cmd, sizeof(cmd), "%s %s >/dev/null 2>&1", AUDIO_HELPER, mode);
	if (system(cmd))
		;
	for (i = 0; i < 2; i++) {
		snprintf(cmd, sizeof(cmd), "%s -c 0 cset name='%s' 1 >/dev/null 2>&1", AMIXER, ch[i]);
		if (system(cmd))
			;
	}
}

static void route(int on)
{
	char cmd[256];

	/* 停桥时只把 ALSA 路由交还给普通播放入口（DL1），不动用户选的输出端。 */
	if (!on) {
		snprintf(cmd, sizeof(cmd), "%s %s >/dev/null 2>&1", AUDIO_HELPER, out_mode);
		if (system(cmd))
			;
		return;
	}
	apply_route(out_mode);
}

static void tune(unsigned int khz)
{
	struct v4l2_frequency f = { .type = V4L2_TUNER_RADIO };

	/* V4L2_TUNER_CAP_LOW：单位 62.5 Hz，也就是每 kHz 16 份。 */
	f.frequency = khz * 16;
	if (ioctl(radio, VIDIOC_S_FREQUENCY, &f))
		fprintf(stderr, "调台失败：%s\n", strerror(errno));
}

static void write_pid(void)
{
	FILE *f = fopen(PID_FILE, "w");

	if (!f)
		return;
	fprintf(f, "%d\n", (int)getpid());
	fclose(f);
}

static void on_signal(int sig)
{
	(void)sig;
	stop = 1;
}

static void audio_stop(void)
{
	if (play_fd >= 0) {
		ioctl(play_fd, SNDRV_PCM_IOCTL_DROP);
		close(play_fd);
		play_fd = -1;
	}
	if (cap_fd >= 0) {
		ioctl(cap_fd, SNDRV_PCM_IOCTL_DROP);
		close(cap_fd);
		cap_fd = -1;
	}
	route(0);
	if (radio >= 0) {
		close(radio);
		radio = -1;
	}
	unlink(PID_FILE);
}

static int do_on(unsigned int khz, int volume, int mono, int foreground)
{
	int card, dev;

	radio = open(RADIO_DEV, O_RDWR);
	if (radio < 0) {
		fprintf(stderr, "打不开 %s：%s（先 modprobe radio-mt6797）\n", RADIO_DEV, strerror(errno));
		return 1;
	}
	if (volume >= 0) {
		struct v4l2_control c = { .id = V4L2_CID_AUDIO_VOLUME, .value = volume };

		ioctl(radio, VIDIOC_S_CTRL, &c);
	}
	if (mono >= 0) {
		struct v4l2_tuner t = { .index = 0 };

		t.audmode = mono ? V4L2_TUNER_MODE_MONO : V4L2_TUNER_MODE_STEREO;
		ioctl(radio, VIDIOC_S_TUNER, &t);
	}
	tune(khz);
	if (find_device(&card, &dev)) {
		fprintf(stderr, "内核里没有 Hostless_FM 声卡设备（AFE FM 通路没编进去？）\n");
		close(radio);
		return 1;
	}
	route(1);
	cap_fd = pcm_open(card, dev, 'c');
	play_fd = cap_fd < 0 ? -1 : pcm_open(card, dev, 'p');
	if (play_fd < 0) {
		fprintf(stderr, "开 Hostless_FM 失败：%s\n", strerror(errno));
		audio_stop();
		return 1;
	}
	if (!foreground) {
		if (daemon(0, 0)) {
			perror("daemon");
			audio_stop();
			return 1;
		}
	}
	write_pid();
	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	while (!stop)
		pause();
	audio_stop();
	return 0;
}

static int read_pid(void)
{
	FILE *f = fopen(PID_FILE, "r");
	int pid = -1;

	if (f) {
		if (fscanf(f, "%d", &pid) != 1)
			pid = -1;
		fclose(f);
	} else {
		/* pid 文件丢了（比如被清理 /run）就按 argv 找守护进程；
		 * 不能用 pgrep -x：那会把正在跑的 off/status 自己算进去。
		 * 但 pgrep -f 也会匹配到**正在执行 on 的自己**（argv 就是
		 * "/usr/local/bin/gemini-fm-audio on <freq>"），所以必须把自身
		 * pid 剔掉 —— 否则 on 永远认为"桥已经在跑"，永远不建链路
		 * （表现为 DAPM 全 Off、pcm closed、听不到声音）。 */
		char cmd[128];
		FILE *p;

		snprintf(cmd, sizeof(cmd), "pgrep -f '^%s on'", SELF);
		p = popen(cmd, "r");

		if (p) {
			char line[32];
			int cand;

			while (fgets(line, sizeof(line), p)) {
				if (sscanf(line, "%d", &cand) != 1)
					continue;
				if (cand == (int)getpid())
					continue;
				pid = cand;
				break;
			}
			pclose(p);
		}
	}
	if (pid > 0 && kill(pid, 0))
		return -1;
	return pid;
}

static int do_off(void)
{
	int pid = read_pid();

	if (pid < 0) {
		printf("FM 音频桥没在跑。\n");
		return 0;
	}
	kill(pid, SIGTERM);
	while (kill(pid, 0) == 0 && !usleep(50000))
		;
	printf("FM 音频桥已停止。\n");
	return 0;
}

static int do_status(void)
{
	int pid = read_pid(), fd;
	struct v4l2_tuner t = { .index = 0 };
	struct v4l2_frequency f = { .type = V4L2_TUNER_RADIO };

	printf("音频桥：%s\n", pid > 0 ? "运行中" : "未运行");
	fd = open(RADIO_DEV, O_RDWR | O_NONBLOCK);
	if (fd < 0) {
		printf("收音机：打不开（%s）—— 模块没加载？\n", strerror(errno));
		return pid > 0 ? 1 : 0;
	}
	if (!ioctl(fd, VIDIOC_G_FREQUENCY, &f))
		printf("频率：%.1f MHz\n", f.frequency / 16.0 / 1000.0);
	if (!ioctl(fd, VIDIOC_G_TUNER, &t))
		printf("信号：%u（0-65535）  %s\n", t.signal,
		       (t.rxsubchans & V4L2_TUNER_SUB_STEREO) ? "立体声" : "单声道");
	close(fd);
	return 0;
}

static const char *mode_name(const char *m)
{
	if (!strcmp(m, "speaker"))
		return "外放";
	if (!strcmp(m, "headphone"))
		return "耳机";
	return "自动（插耳机走耳机）";
}

static int do_route(const char *mode)
{
	if (strcmp(mode, "speaker") && strcmp(mode, "headphone") && strcmp(mode, "auto")) {
		fprintf(stderr, "输出端只能是 auto | speaker | headphone\n");
		return 2;
	}
	out_mode = mode;
	if (read_pid() > 0)
		apply_route(mode);
	else {
		char cmd[256];

		snprintf(cmd, sizeof(cmd), "%s %s >/dev/null 2>&1", AUDIO_HELPER, mode);
		if (system(cmd))
			;
	}
	printf("输出端：%s\n", mode_name(mode));
	return 0;
}

int main(int argc, char **argv)
{
	const char *cmd = NULL;
	unsigned int khz = 91400;
	/* 默认把调谐器侧音量放到最大：响度统一交给系统音量（PipeWire/ALSA），
	 * --volume 只在调试时用。 */
	int volume = 15, mono = -1, foreground = 0, i;

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--foreground"))
			foreground = 1;
		else if (!strcmp(argv[i], "--mono"))
			mono = 1;
		else if (!strcmp(argv[i], "--stereo"))
			mono = 0;
		else if (!strcmp(argv[i], "--volume") && i + 1 < argc)
			volume = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--speaker"))
			out_mode = "speaker";
		else if (!strcmp(argv[i], "--headphone"))
			out_mode = "headphone";
		else if (!strcmp(argv[i], "--auto"))
			out_mode = "auto";
		else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			printf("用法：\n"
			       "  gemini-fm-audio on [频率MHz]   起桥（默认 91.4），后台驻留\n"
			       "  gemini-fm-audio off            停桥\n"
			       "  gemini-fm-audio status         状态\n"
			       "  gemini-fm-audio route auto|speaker|headphone\n"
			       "                                 换输出端（桥在跑就立刻生效）\n"
			       "选项：--mode mono|stereo  --volume 0-15  --foreground\n"
			       "      --auto|--speaker|--headphone\n");
			return 0;
		} else if (!cmd)
			cmd = argv[i];
		else if (cmd && !strcmp(cmd, "on"))
			khz = (unsigned int)(atof(argv[i]) * 1000 + 0.5);
	}

	if (!cmd || !strcmp(cmd, "status"))
		return do_status();
	if (!strcmp(cmd, "off"))
		return do_off();
	if (!strcmp(cmd, "route"))
		return do_route(argc > 2 ? argv[argc - 1] : "auto");
	if (!strcmp(cmd, "on")) {
		if (read_pid() > 0) {
			printf("FM 音频桥已经在跑（换个频率直接用 fm <MHz>）。\n");
			return 0;
		}
		return do_on(khz, volume, mono, foreground);
	}
	fprintf(stderr, "未知命令：%s（on | off | status | route）\n", cmd);
	return 2;
}
