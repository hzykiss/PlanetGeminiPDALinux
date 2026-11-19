// SPDX-License-Identifier: GPL-2.0-only
/*
 * gemini-gnss-nmea —— 把解算出来的位置变成 NMEA，喂给 GeoClue。
 *
 * 数据流：
 *     gemini-gnssd（DSP 原始测量）→ 解算器 → /run/gemini-gnss/position
 *                                              │ lat= lon= alt=
 *                                              ▼
 *                                  gemini-gnss-nmea（本程序）
 *                                              │ $GPRMC/$GPGGA 每秒一行
 *                                              ▼
 *                            unix socket /run/gemini-gnss/nmea.sock
 *                                              ▼
 *                     GeoClue2 的 network-nmea 源（geoclue.conf 的 nmea-socket=）
 *
 * GeoClue 2.7 没有"本地串口 GPS"源，只有 network-nmea（avahi 或 unix socket），
 * 所以这里用 unix socket 当口子：既不用 pty，也不用改 GeoClue 代码。
 * 没有解算结果时**什么也不发**（不伪造 fix）；已连上的客户端不会被断开，
 * 等到有位置再出句子。
 *
 * 2026-11-19 由 Python 版改写（常驻 13 MB → ~1 MB），行为与环境变量保持一致。
 */
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define MAXCLIENTS 16
#define BUF 256

static char rundir[128] = "/run/gemini-gnss";
static char posfile[192];
static char sockpath[192];
static char statusfile[192];
static double interval = 1.0;

/* body 不含 '$' 和校验和：写进 out，补 *XX\r\n */
static void nmea(const char *body, char *out, size_t len)
{
	unsigned char ck = 0;
	const char *p;
	size_t blen = strlen(body);

	for (p = body + 1; *p; p++)
		ck ^= (unsigned char)*p;
	if (blen + 6 >= len)
		blen = len > 6 ? len - 6 : 0;
	memcpy(out, body, blen);
	snprintf(out + blen, len - blen, "*%02X\r\n", ck);
}

/* 十进制度 → ddmm.mmmm / dddmm.mmmm + 半球 */
static void deg_to_nmea(double value, int is_lat, char *out, size_t len,
			const char **hemi)
{
	double v = fabs(value), minutes;
	int deg = (int)v;

	minutes = (v - deg) * 60.0;
	if (is_lat) {
		snprintf(out, len, "%02d%07.4f", deg, minutes);
		*hemi = value >= 0 ? "N" : "S";
	} else {
		snprintf(out, len, "%03d%07.4f", deg, minutes);
		*hemi = value >= 0 ? "E" : "W";
	}
}

/* 从 key=value 文件里取一个 double；缺失/坏值返回 -1 */
static double kv_double(const char *file, const char *key)
{
	FILE *f = fopen(file, "r");
	char line[128];
	size_t klen = strlen(key);
	double v = 0.0;
	int found = 0;

	if (!f)
		return -1.0;
	while (fgets(line, sizeof(line), f)) {
		if (!strncmp(line, key, klen) && line[klen] == '=') {
			if (sscanf(line + klen + 1, "%lf", &v) == 1)
				found = 1;
			break;
		}
	}
	fclose(f);
	return found ? v : -1.0;
}

/* 读 position 文件：0 = 有位置；-1 = 没有 */
static int read_position(double *lat, double *lon, double *alt)
{
	*lat = kv_double(posfile, "lat");
	*lon = kv_double(posfile, "lon");
	if (*lat < -90.0 || *lat > 90.0 || *lon < -180.0 || *lon > 180.0)
		return -1;
	*alt = kv_double(posfile, "alt");
	if (*alt < -1000.0)
		*alt = 0.0;
	return 0;
}

static void drop_client(int *fds, int *n, int idx)
{
	close(fds[idx]);
	fds[idx] = fds[--(*n)];
}

int main(void)
{
	struct sockaddr_un addr;
	struct timespec now, last = { 0, 0 };
	char body[256];
	int srv, fds[MAXCLIENTS], n = 0, i;
	int sats;
	const char *env;

	signal(SIGPIPE, SIG_IGN);

	env = getenv("GEMINI_GNSS_RUN");
	if (env && *env)
		snprintf(rundir, sizeof(rundir), "%s", env);
	env = getenv("GEMINI_GNSS_NMEA_INTERVAL");
	if (env && *env) {
		double v = atof(env);

		if (v > 0.0)
			interval = v;
	}
	snprintf(posfile, sizeof(posfile), "%s/position", rundir);
	snprintf(statusfile, sizeof(statusfile), "%s/status", rundir);
	env = getenv("GEMINI_GNSS_NMEA_SOCK");
	if (env && *env)
		snprintf(sockpath, sizeof(sockpath), "%s", env);
	else
		snprintf(sockpath, sizeof(sockpath), "%s/nmea.sock", rundir);

	mkdir(rundir, 0755);
	unlink(sockpath);

	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	snprintf(addr.sun_path, sizeof(addr.sun_path), "%.107s", sockpath);

	srv = socket(AF_UNIX, SOCK_STREAM, 0);
	if (srv < 0) {
		fprintf(stderr, "gemini-gnss-nmea: socket: %s\n", strerror(errno));
		return 1;
	}
	if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
	    listen(srv, 8) < 0) {
		fprintf(stderr, "gemini-gnss-nmea: bind %s: %s\n", sockpath,
			strerror(errno));
		return 1;
	}
	chmod(sockpath, 0666);
	fcntl(srv, F_SETFL, fcntl(srv, F_GETFL, 0) | O_NONBLOCK);

	fprintf(stderr,
		"gemini-gnss-nmea: 在 %s 上等 GeoClue 连进来（数据源 %s）\n",
		sockpath, posfile);

	for (;;) {
		struct pollfd pfd = { .fd = srv, .events = POLLIN };

		/* 50 ms 一跳：兼顾接新连接和 1 s 的发送节拍 */
		poll(&pfd, 1, 50);
		if (pfd.revents & POLLIN) {
			for (;;) {
				int c = accept(srv, NULL, NULL);

				if (c < 0)
					break;
				fcntl(c, F_SETFL, fcntl(c, F_GETFL, 0) |
							O_NONBLOCK);
				if (n < MAXCLIENTS) {
					fds[n++] = c;
					fprintf(stderr,
						"gemini-gnss-nmea: 新客户端，共 %d 个\n",
						n);
				} else {
					close(c);
				}
			}
		}

		clock_gettime(CLOCK_MONOTONIC, &now);
		{
			double dt = (now.tv_sec - last.tv_sec) +
				    (now.tv_nsec - last.tv_nsec) / 1e9;

			if (dt < interval)
				continue;
		}
		last = now;

		if (n == 0)
			continue;

		{
			double lat, lon, alt;

			if (read_position(&lat, &lon, &alt) < 0)
				continue;

			sats = (int)kv_double(statusfile, "nsat");
			if (sats < 1)
				sats = 1;

			{
				time_t t = time(NULL);
				struct tm gm;
				double frac = 0.0;
				char hhmmss[32], ddmmyy[32];
				char ns[24], ew[24];
				const char *ns_h, *ew_h;
				char s1[BUF], s2[BUF];
				struct timespec rt;

				clock_gettime(CLOCK_REALTIME, &rt);
				frac = rt.tv_nsec / 1e9;
				gmtime_r(&t, &gm);
				snprintf(hhmmss, sizeof(hhmmss), "%02d%02d%05.2f",
					 gm.tm_hour, gm.tm_min,
					 gm.tm_sec + frac);
				snprintf(ddmmyy, sizeof(ddmmyy), "%02d%02d%02d",
					 gm.tm_mday, gm.tm_mon + 1,
					 (gm.tm_year + 1900) % 100);
				deg_to_nmea(lat, 1, ns, sizeof(ns), &ns_h);
				deg_to_nmea(lon, 0, ew, sizeof(ew), &ew_h);

				snprintf(body, sizeof(body),
					 "$GPRMC,%s,A,%s,%s,%s,%s,0.0,0.0,%s,,,A",
					 hhmmss, ns, ns_h, ew, ew_h, ddmmyy);
				nmea(body, s1, sizeof(s1));
				snprintf(body, sizeof(body),
					 "$GPGGA,%s,%s,%s,%s,%s,1,%02d,1.0,%.1f,M,0.0,M,,",
					 hhmmss, ns, ns_h, ew, ew_h, sats, alt);
				nmea(body, s2, sizeof(s2));

				for (i = 0; i < n; ) {
					if (send(fds[i], s1, strlen(s1),
						 MSG_NOSIGNAL) < 0 &&
					    errno != EAGAIN &&
					    errno != EWOULDBLOCK) {
						drop_client(fds, &n, i);
						continue;
					}
					if (send(fds[i], s2, strlen(s2),
						 MSG_NOSIGNAL) < 0 &&
					    errno != EAGAIN &&
					    errno != EWOULDBLOCK) {
						drop_client(fds, &n, i);
						continue;
					}
					i++;
				}
			}
		}
	}

	/* 不可达 */
	return 0;
}
