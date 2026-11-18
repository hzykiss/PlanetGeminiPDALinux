// SPDX-License-Identifier: GPL-2.0-only
/*
 * gemini-fm-audio —— Gemini（MT6797 + MT6631）FM 的"音频桥"
 *
 * 为什么需要它：这块板子的 FM 音频不走 ALSA 的普通播放路径。tuner 的音频出
 * CONSYS 内部 I2S，进 AFE 的第二路 I2S 输入。要有两条前提：
 *   1. "Connsys I2S" 这个 DAPM supply 得被顶起来，否则 I2S 没有时钟、
 *      会抓到**全 0**（实测 186000 帧全零）；顶它的唯一办法是开着一路
 *      Hostless_FM 流，所以桥必须保留那个没有 DMA 的前级。
 *   2. 真正出声走**软件回环**：UL2（Capture_2，hw:0,4）把 AFE 的
 *      I2S0_CH1/CH2 录出来 → ffmpeg 异步重采样 → PipeWire 默认 sink。
 *
 * 为什么不用厂家那条"ADDA 直通"（ADDA_DL_CHx = I2S0_CHx）：
 *   - 它绕开 PipeWire，于是**系统音量、静音、每应用音量全都管不住**，
 *     而且音量为 0 也还是有声音（2026-11-09 用户报的两个问题）；
 *   - 走 PipeWire 之后这些全部自然生效。
 *
 * 为什么要 ffmpeg 的 aresample=async=1：AFE 的 I2S 采集时钟比名义值慢约
 * 1-2%（实测 47394 fps @ 名义 48000），直接喂 pw-cat 会周期性欠载，
 * 听起来"一阵一阵停顿"。async 会平滑地补齐/丢弃样本，输出到 sink 的是
 * 干净的 48000。启动时先测 3 秒真实采集速率当输入基准，避免音调偏差。
 *
 * 它还有一个作用：一直持有 /dev/radio0。这颗驱动的上电/下电是按"是不是最后
 * 一个打开者"决定的，所以只要它开着，`fm 91.4` 这种一次性调台程序执行完退出
 * 也不会让 tuner 断电。
 *
 * 两种出声方式（--direct 切换）：
 *   默认 = 软件回环（上面说的那条）。系统音量、静音、每应用音量全部生效，
 *          代价是 arecord + ffmpeg 常驻（约 5-10% 单核）和 1-2% 的时钟偏差补偿。
 *   --direct = 厂家硬件直通（ADDA_DL_CHx = I2S0_CHx 保持打开，不起回环）。
 *          实测寄存器：AFE_CONN3/CONN4 直通位为 1、ASRC 校准器非 0、无 arecord/ffmpeg
 *          进程，更省电；但声音绕过 PipeWire，**系统音量/静音管不住**，音量只能用
 *          调谐器内部的 16 级数字增益（本程序 --volume，默认给满 15）。
 *
 * 用法：
 *   gemini-fm-audio on [频率MHz] [--direct] [--speaker|--headphone|--auto]
 *                   [--mono] [--volume N(0-15)] [--foreground]
 *   gemini-fm-audio off            停桥，交还混音路由
 *   gemini-fm-audio status         看是否在跑、哪种模式、频率/信号/立体声
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <linux/videodev2.h>
#include <sound/asound.h>

#define RADIO_DEV	"/dev/radio0"
#define SELF		"/usr/local/bin/gemini-fm-audio"
#define PID_FILE	"/run/gemini-fm-audio.pid"	/* root 启动时用这个 */
#define PID_FILE_USER	"gemini-fm-audio.pid"	/* 普通用户：$XDG_RUNTIME_DIR 下 */
#define AUDIO_HELPER	"/usr/local/bin/gemini-audio"
#define AMIXER		"/usr/bin/amixer"
#define ARECORD		"/usr/bin/arecord"
#define FFMPEG		"/usr/bin/ffmpeg"
#define UL2_DEV		"hw:0,4"	/* Capture_2：AFE UL2 内存接口 */
#define PIPE_LOG	"/tmp/gemini-fm-audio-pipe.log"

static int radio = -1, cap_fd = -1, play_fd = -1;
static pid_t pipe_pid = -1;	/* arecord|ffmpeg 那条软件回环 */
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

static void set_mix(const char *name, int on)
{
	char cmd[256];

	snprintf(cmd, sizeof(cmd), "%s -c 0 cset name='%s' %d >/dev/null 2>&1", AMIXER, name, on);
	if (system(cmd))
		;
}

/*
 * 两条 AFE 混音，作用完全不同：
 *   ADDA_DL_CHx = I2S0_CHx  —— 厂家那条"硬件直通"：FM 直接灌进 DAC。
 *                              它绕开 PipeWire，系统音量/静音/每应用音量全管不住，
 *                              而且音量为 0 也照样有声（用户 2026-11-09 报的两个问题）。
 *                              但 Hostless_FM 的**播放**端点要靠它建立 DAPM 通路才能
 *                              open（否则 dpcm_fe_dai_open 返回 EINVAL）。
 *   UL2_CHx     = I2S0_CHx  —— 采集侧：把 AFE 的 I2S0 接进 UL2 内存接口，
 *                              也就是 hw:0,4；不打开它，arecord 只能录到全 0。
 *
 * 所以顺序是：先用直通把 hostless 打开 → 再关掉直通（硬静音）→ 只留 UL2 采集。
 * 实测关掉直通后 "Connsys I2S" 的时钟仍然 On、UL2 继续有数据，所以安全。
 */
static void direct_mix(int on)
{
	set_mix("ADDA_DL_CH1 I2S0_CH1", on);
	set_mix("ADDA_DL_CH2 I2S0_CH2", on);
}

static void ul2_mix(int on)
{
	set_mix("UL2_CH1 I2S0_CH1", on);
	set_mix("UL2_CH2 I2S0_CH2", on);
}

static void apply_route(const char *mode)
{
	char cmd[256];

	/* 正常播放通路（外放功放 / 耳机音量 / Speaker Switch）先就位，
	 * 软件回环最后也是从这条路出去的。 */
	snprintf(cmd, sizeof(cmd), "%s %s >/dev/null 2>&1", AUDIO_HELPER, mode);
	if (system(cmd))
		;
	direct_mix(1);	/* 只为让 hostless 能 open，open 完立刻 silence_direct() */
	ul2_mix(1);
}

/* 关掉硬件直通：从此 FM 只有软件回环这一路声音，音量归 PipeWire 管。 */
static void silence_direct(void)
{
	direct_mix(0);
}

static void route(int on)
{
	char cmd[256];

	/* 停桥时只把 ALSA 路由交还给普通播放入口（DL1），不动用户选的输出端。 */
	if (!on) {
		snprintf(cmd, sizeof(cmd), "%s %s >/dev/null 2>&1", AUDIO_HELPER, out_mode);
		if (system(cmd))
			;
		ul2_mix(0);
		direct_mix(0);
		return;
	}
	apply_route(out_mode);
}

/* 找 seat0 上的登录用户：PipeWire / pulse 是那个用户的，root 连不上。 */
static const char *session_user(void)
{
	static char user[64];
	static int done;
	FILE *p;

	if (done)
		return user[0] ? user : NULL;
	done = 1;
	p = popen("loginctl list-sessions --no-legend 2>/dev/null "
		  "| awk '$4==\"seat0\"{print $3; exit}'", "r");
	if (p) {
		if (fgets(user, sizeof(user), p))
			user[strcspn(user, "\n")] = 0;
		pclose(p);
	}
	if (!user[0])
		snprintf(user, sizeof(user), "gemini");
	return user;
}

/* 起软件回环：arecord(hw:0,4) | ffmpeg(异步重采样到 48000) | pulse */
static pid_t start_pipe(int rate)
{
	char env1[128], env2[192], num[32];
	const char *user = session_user();
	const char *script =
		"exec " ARECORD " -D " UL2_DEV " -f S16_LE -r 48000 -c 2 -t raw -q"
		" --buffer-size=48000 --period-size=12000 - 2>" PIPE_LOG ".ar"
		" | " FFMPEG " -hide_banner -loglevel warning -f s16le -ar $GEMINI_FM_RATE -ac 2 -i -"
		" -af aresample=osr=48000:async=1:min_hard_comp=0.02"
		" -f pulse -ac 2 -ar 48000 default 2>" PIPE_LOG;
	int uid = (int)getuid();
	pid_t pid;

	/*
	 * XDG_RUNTIME_DIR / 会话 D-Bus 要指向**会话用户**的运行时目录。
	 * 老代码用 getuid()：root 起的桥（ssh、systemd）于是把 /run/user/0 塞给
	 * runuser 后的 gemini 进程，PipeWire 拒绝（"not owned by us (uid 1001)"），
	 * ffmpeg 直接退出、只剩 arecord —— 表现是"桥说运行中但没声音"。
	 */
	if (geteuid() == 0 && user) {
		struct passwd *pw = getpwnam(user);

		if (pw)
			uid = (int)pw->pw_uid;
	}
	if (!rate)
		rate = 48000;
	snprintf(env1, sizeof(env1), "XDG_RUNTIME_DIR=/run/user/%d", uid);
	snprintf(env2, sizeof(env2), "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/%d/bus", uid);
	snprintf(num, sizeof(num), "GEMINI_FM_RATE=%d", rate);
	pid = fork();
	if (pid)
		return pid;
	setsid();
	/* 关键：回环进程绝不能继承调用者的 stdout/stderr。do_on 在 daemon() 之前就
	 * fork 出它们，所以 `subprocess.run(..., capture_output=True)` 的调用者
	 * （tray / GUI）会一直等管道 EOF —— 表现为托盘菜单卡死 20 多秒。 */
	{
		int nullfd = open("/dev/null", O_RDWR);

		if (nullfd >= 0) {
			dup2(nullfd, 0);
			dup2(nullfd, 1);
			dup2(nullfd, 2);
			if (nullfd > 2)
				close(nullfd);
		}
	}
	/* root 起的桥要把回环降到会话用户（否则 PipeWire 连不上）；本来就以该用户
	 * 运行的桥（tray / GUI）没有 runuser 权限，直接 exec，省掉一层。 */
	if (geteuid() != 0)
		execlp("env", "env", env1, env2, num, "sh", "-c", script, (char *)NULL);
	else
		execlp("runuser", "runuser", "-u", user ? user : "gemini", "--",
		       "env", env1, env2, num, "sh", "-c", script, (char *)NULL);
	_exit(127);
}

static void stop_pipe(void)
{
	if (pipe_pid > 0) {
		kill(-pipe_pid, SIGTERM);
		kill(pipe_pid, SIGTERM);
		waitpid(pipe_pid, NULL, 0);
		pipe_pid = -1;
	}
	/* 兜底：进程组没建起来时可能残留，按完整命令行收一次 */
	if (system("pkill -f 'arecord -D " UL2_DEV " -f S16_LE' >/dev/null 2>&1"))
		;
}

static void tune(unsigned int khz)
{
	struct v4l2_frequency f = { .type = V4L2_TUNER_RADIO };

	/* V4L2_TUNER_CAP_LOW：单位 62.5 Hz，也就是每 kHz 16 份。 */
	f.frequency = khz * 16;
	if (ioctl(radio, VIDIOC_S_FREQUENCY, &f))
		fprintf(stderr, "调台失败：%s\n", strerror(errno));
}

/* pid 文件放哪：root 用 /run（老位置，兼容 ssh 里手动跑的桥），
 * 普通用户（gemini-radio / gemini-fm-tray 直接 exec 本程序）用 $XDG_RUNTIME_DIR ——
 * /run 是 root 的 tmpfs，gemini 写不进去，以前因此出现"桥明明在跑、tray/status 却说
 * 未运行"，而且 GUI 每次点击都被当成没启动。 */
static const char *pid_path(void)
{
	static char buf[256];
	const char *xdg;

	if (geteuid() == 0)
		return PID_FILE;
	xdg = getenv("XDG_RUNTIME_DIR");
	if (xdg && *xdg) {
		snprintf(buf, sizeof(buf), "%s/%s", xdg, PID_FILE_USER);
		return buf;
	}
	snprintf(buf, sizeof(buf), "/tmp/gemini-fm-audio.%d.pid", (int)getuid());
	return buf;
}

/*
 * 桥的运行参数落一份，供休眠回来重启用：s2idle 会掉电复位 AFE，arecord 那条
 * 回环必死（xrun/EIO），调谐器也可能被 CONSYS 断电，所以醒后只能整条重建。
 * gemini-suspend 在 freeze 前后读它，用 "gemini-fm-audio restart" 恢复。
 */
static const char *state_path(void)
{
	static char buf[256];
	const char *xdg;

	if (geteuid() == 0)
		return "/run/gemini-fm-audio.state";
	xdg = getenv("XDG_RUNTIME_DIR");
	if (xdg && *xdg) {
		snprintf(buf, sizeof(buf), "%s/gemini-fm-audio.state", xdg);
		return buf;
	}
	return NULL;
}

static void write_state(unsigned int khz, int direct)
{
	const char *path = state_path();
	FILE *f;

	if (!path)
		return;
	f = fopen(path, "w");
	if (!f)
		return;
	fprintf(f, "%u %s %s\n", khz, direct ? "direct" : "software", out_mode ? out_mode : "auto");
	fclose(f);
}

static void write_pid(void)
{
	FILE *f = fopen(pid_path(), "w");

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
	stop_pipe();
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
	unlink(pid_path());
	if (state_path())
		unlink(state_path());
}

static int do_on(unsigned int khz, int volume, int mono, int foreground, int direct)
{
	int card, dev, rate;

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
	/* 调谐器自己的静音位要显式清掉：上一次测试/暂停留下的 mute=1 会让
	 * 任何路径都没声，很难排查。响度统一交给系统音量。 */
	{
		struct v4l2_control c = { .id = V4L2_CID_AUDIO_MUTE, .value = 0 };

		ioctl(radio, VIDIOC_S_CTRL, &c);
	}
	tune(khz);
	if (find_device(&card, &dev)) {
		fprintf(stderr, "内核里没有 Hostless_FM 声卡设备（AFE FM 通路没编进去？）\n");
		close(radio);
		return 1;
	}
	/* 1) 先把直通混音打开：Hostless_FM 的播放端点必须有 DAPM 通路才算有
	 *    backend，否则 dpcm_fe_dai_open 直接返回 EINVAL（"开 Hostless_FM
	 *    失败：Invalid argument"就是这么来的）。 */
	route(1);
	/* 2) 开 hostless（采集+播放）：它是唯一能顶起 "Connsys I2S" 时钟的东西；
	 *    没有它，hw:0,4 抓到的是全 0。 */
	cap_fd = pcm_open(card, dev, 'c');
	play_fd = cap_fd < 0 ? -1 : pcm_open(card, dev, 'p');
	if (play_fd < 0) {
		fprintf(stderr, "开 Hostless_FM 失败：%s\n", strerror(errno));
		audio_stop();
		return 1;
	}
	if (direct) {
		/* 直通模式：直通混音**保持打开**，DAC 直接吃 AFE 的 I2S0，
		 * 不起 arecord/ffmpeg。音量只剩调谐器的 16 级数字增益。 */
		usleep(300000);
		if (!foreground) {
			printf("FM 音频桥已启动（硬件直通）：%.1f MHz，音量由调谐器控制（系统音量不生效）\n",
			       khz / 1000.0);
			fflush(stdout);
		}
		if (!foreground) {
			if (daemon(0, 0)) {
				perror("daemon");
				audio_stop();
				return 1;
			}
		}
		write_pid();
		write_state(khz, 1);
		signal(SIGTERM, on_signal);
		signal(SIGINT, on_signal);
		while (!stop)
			pause();
		audio_stop();
		return 0;
	}
	/* 3) 现在把硬件直通关掉：硬件那路静音，声音只从软件回环出，
	 *    于是系统音量/静音/每应用音量全部生效，也不会和回环叠成回声。 */
	silence_direct();
	usleep(300000);	/* 等 I2S 时钟稳定，否则测速会偏低 */
	/* 4) 起软件回环 */
	/* 采集基准固定 48000：这块板子的 AFE I2S 采集实测 48012 Hz（两次测量做差
	 * 得到，误差 0.03%），用单次测量反而会被 ~50-150 ms 的 arecord 启动开销
	 * 带偏好几个百分点（实测被算成 46048 / 49850）。偏差交给 ffmpeg 的
	 * async=1 平滑补偿，音调与连续性都正确。 */
	rate = 48000;
	pipe_pid = start_pipe(rate);
	if (pipe_pid < 0) {
		fprintf(stderr, "起软件回环失败（runuser/arecord/ffmpeg？）\n");
		audio_stop();
		return 1;
	}
	if (!foreground) {
		printf("音频桥已启动：%.1f MHz，采集基准 %d Hz，音量走系统 sink\n", khz / 1000.0, rate);
		fflush(stdout);	/* stdout 接管道时是全缓冲，不刷就随 daemon() 一起丢了 */
	}
	if (!foreground) {
		if (daemon(0, 0)) {
			perror("daemon");
			audio_stop();
			return 1;
		}
	}
	write_pid();
	write_state(khz, 0);
	signal(SIGTERM, on_signal);
	signal(SIGINT, on_signal);
	while (!stop)
		pause();
	audio_stop();
	return 0;
}

static int read_pid(void)
{
	const char *paths[2];
	FILE *f = NULL;
	int pid = -1;
	int i;

	/* 自己身份的 pid 文件优先，但 root 起的桥（/run）也要认得出来 */
	paths[0] = pid_path();
	paths[1] = PID_FILE;
	for (i = 0; i < 2 && !f; i++) {
		if (!paths[i] || (i == 1 && strcmp(paths[0], PID_FILE) == 0))
			continue;
		f = fopen(paths[i], "r");
	}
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

/*
 * 休眠回来重建整条链：s2idle 会复位 AFE，原来那条 arecord|ffmpeg 回环一定
 * 已经死在 xrun/EIO 上，调谐器也可能因为 CONSYS 掉电而需要重新上电。
 * 参数从状态文件读，所以调用者（gemini-suspend）什么都不用记。
 */
static int do_restart(void)
{
	const char *path = state_path();
	char mode[16] = "", out[16] = "";
	unsigned int khz = 0;
	FILE *f;
	int pid, i;

	if (!path || !(f = fopen(path, "r"))) {
		printf("FM 音频桥不在运行，无需恢复。\n");
		return 0;
	}
	if (fscanf(f, "%u %15s %15s", &khz, mode, out) != 3) {
		fclose(f);
		printf("状态文件损坏（%s），跳过。\n", path);
		return 1;
	}
	fclose(f);
	printf("按上次的参数重建 FM 音频桥：%.1f MHz，%s，输出 %s\n",
	       khz / 1000.0, !strcmp(mode, "direct") ? "硬件直通" : "软件回环", out);
	if (!strcmp(out, "speaker") || !strcmp(out, "headphone"))
		out_mode = out;
	else
		out_mode = "auto";
	pid = read_pid();
	if (pid > 0) {
		kill(pid, SIGTERM);
		for (i = 0; i < 40 && kill(pid, 0) == 0; i++)
			usleep(50000);
	}
	usleep(300000);	/* 让驱动把调谐器重新上电 */
	return do_on(khz, 15, -1, 0, !strcmp(mode, "direct"));
}

static int do_status(void)
{
	int pid = read_pid(), fd;
	struct v4l2_tuner t = { .index = 0 };
	struct v4l2_frequency f = { .type = V4L2_TUNER_RADIO };

	if (pid > 0) {
		int n = system("pgrep -f 'arecord -D " UL2_DEV "' >/dev/null 2>&1") == 0;
		int m = system("pgrep -x ffmpeg >/dev/null 2>&1") == 0;

		printf("音频桥：运行中（%s）\n",
		       n ? "软件回环：UL2 → ffmpeg → PipeWire" : "硬件直通：AFE 直灌 DAC，音量用调谐器");
		printf("回环进程：arecord %s / ffmpeg %s\n", n ? "在" : "不在", m ? "在" : "不在");
	} else {
		printf("音频桥：未运行\n");
	}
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
	if (read_pid() > 0) {
		apply_route(mode);
		/* apply_route 会把直通混音打开；只有软件回环模式才需要再关掉，
		 * 直通模式（没有 arecord 在跑）必须留着，否则一换输出端就没声。 */
		if (system("pgrep -f 'arecord -D " UL2_DEV "' >/dev/null 2>&1") == 0)
			silence_direct();
	}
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
	int volume = 15, mono = -1, foreground = 0, direct = 0, i;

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
		else if (!strcmp(argv[i], "--direct"))
			direct = 1;
		else if (!strcmp(argv[i], "--software"))
			direct = 0;
		else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			printf("用法：\n"
			       "  gemini-fm-audio on [频率MHz]   起桥（默认 91.4），后台驻留\n"
			       "  gemini-fm-audio off            停桥\n"
			       "  gemini-fm-audio status         状态\n"
		       "  gemini-fm-audio restart        按上次参数重建（休眠回来用）\n"
			       "  gemini-fm-audio route auto|speaker|headphone\n"
			       "                                 换输出端（桥在跑就立刻生效）\n"
			       "选项：--mode mono|stereo  --volume 0-15  --foreground\n"
			       "      --auto|--speaker|--headphone\n"
			       "      --direct  硬件直通（更省电，但系统音量不生效）\n"
			       "      --software 软件回环（默认，系统音量/静音生效）\n");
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
	if (!strcmp(cmd, "restart"))
		return do_restart();
	if (!strcmp(cmd, "route"))
		return do_route(argc > 2 ? argv[argc - 1] : "auto");
	if (!strcmp(cmd, "on")) {
		if (read_pid() > 0) {
			printf("FM 音频桥已经在跑（换个频率直接用 fm <MHz>）。\n");
			return 0;
		}
		return do_on(khz, volume, mono, foreground, direct);
	}
	fprintf(stderr, "未知命令：%s（on | off | status | restart | route）\n", cmd);
	return 2;
}
