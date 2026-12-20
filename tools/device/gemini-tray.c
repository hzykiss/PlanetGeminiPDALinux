// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * gemini-tray — 单进程托盘：FM 收音机 + GNSS 开关（StatusNotifierItem + dbusmenu）
 *
 * 取代原来的 Python(Gio) 版 gemini-tray / gemini-fm-tray / gemini-gnss-tray。
 * 常驻内存从 ~33 MB PSS 降到几百 KB（libgio/libglib 与系统其它进程共享）。
 *
 * 行为保持：
 *   - 左键 FM = 打开 gemini-radio；GNSS = 开/关 gemini-gnss.service
 *   - 右键 dbusmenu：FM 播放/静音/频道/退出；GNSS 开关/状态/卫星/位置
 *   - 每个图标一条独立 session-bus 连接（同一对象路径 /StatusNotifierItem
 *     与 /MenuBar；SNI 规范要求这些固定路径）
 *   - 图标只给 IconName（Plasma 6.8 对 IconPixmap 不感兴趣，且生成 pixmap
 *     很吃 CPU/内存），IconName 为空时 Plasma 会完全不画这个图标
 */
#define _GNU_SOURCE
#include <gio/gio.h>
#include <glib.h>
#include <glib-unix.h>

#include <errno.h>
#include <fcntl.h>
#include <linux/videodev2.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#define BRIDGE       "/usr/local/bin/gemini-fm-audio"
#define RADIO_GUI    "/usr/local/bin/gemini-radio"
#define FM_PID_RUN   "/run/gemini-fm-audio.pid"
#define RADIO_DEV    "/dev/radio0"
#define GNSS_UNIT    "gemini-gnss.service"
#define GNSS_STATUS  "/run/gemini-gnss/status"
#define SNI_PATH     "/StatusNotifierItem"
#define MENU_PATH    "/MenuBar"
#define DEFAULT_FREQ 91400u

#define ICON_FM_OFF      "gemini-fm-off"
#define ICON_FM_DARK     "gemini-fm-dark"
#define ICON_FM_LIGHT    "gemini-fm-light"
#define ICON_GNSS_ON     "gemini-gnss"
#define ICON_GNSS_OFF    "gemini-gnss-off"
#define ICON_GREY        "#8e9196"

static const char *const SNI_XML =
"<node>"
" <interface name='org.kde.StatusNotifierItem'>"
"  <property name='Category' type='s' access='read'/>"
"  <property name='Id' type='s' access='read'/>"
"  <property name='Title' type='s' access='read'/>"
"  <property name='Status' type='s' access='read'/>"
"  <property name='IconName' type='s' access='read'/>"
"  <property name='IconPixmap' type='a(iiay)' access='read'/>"
"  <property name='OverlayIconName' type='s' access='read'/>"
"  <property name='OverlayIconPixmap' type='a(iiay)' access='read'/>"
"  <property name='AttentionIconName' type='s' access='read'/>"
"  <property name='AttentionIconPixmap' type='a(iiay)' access='read'/>"
"  <property name='AttentionMovieName' type='s' access='read'/>"
"  <property name='ToolTip' type='(sa(iiay)ss)' access='read'/>"
"  <property name='ItemIsMenu' type='b' access='read'/>"
"  <property name='Menu' type='o' access='read'/>"
"  <method name='ContextMenu'><arg name='x' type='i' direction='in'/><arg name='y' type='i' direction='in'/></method>"
"  <method name='Activate'><arg name='x' type='i' direction='in'/><arg name='y' type='i' direction='in'/></method>"
"  <method name='SecondaryActivate'><arg name='x' type='i' direction='in'/><arg name='y' type='i' direction='in'/></method>"
"  <method name='Scroll'><arg name='delta' type='i' direction='in'/><arg name='orientation' type='s' direction='in'/></method>"
"  <signal name='NewTitle'/>"
"  <signal name='NewIcon'/>"
"  <signal name='NewAttentionIcon'/>"
"  <signal name='NewOverlayIcon'/>"
"  <signal name='NewToolTip'/>"
"  <signal name='NewStatus'><arg name='status' type='s'/></signal>"
" </interface>"
"</node>";

static const char *const MENU_XML =
"<node>"
" <interface name='com.canonical.dbusmenu'>"
"  <property name='Version' type='u' access='read'/>"
"  <property name='TextDirection' type='s' access='read'/>"
"  <property name='Status' type='s' access='read'/>"
"  <property name='IconThemePath' type='as' access='read'/>"
"  <method name='GetLayout'><arg type='i' name='parentId' direction='in'/><arg type='i' name='recursionDepth' direction='in'/><arg type='as' name='propertyNames' direction='in'/><arg type='u' name='revision' direction='out'/><arg type='(ia{sv}av)' name='layout' direction='out'/></method>"
"  <method name='GetGroupProperties'><arg type='ai' name='ids' direction='in'/><arg type='as' name='propertyNames' direction='in'/><arg type='a(ia{sv})' name='properties' direction='out'/></method>"
"  <method name='GetProperty'><arg type='i' name='id' direction='in'/><arg type='s' name='name' direction='in'/><arg type='v' name='value' direction='out'/></method>"
"  <method name='Event'><arg type='i' name='id' direction='in'/><arg type='s' name='eventId' direction='in'/><arg type='v' name='data' direction='in'/><arg type='u' name='timestamp' direction='in'/></method>"
"  <method name='AboutToShow'><arg type='i' name='id' direction='in'/><arg type='b' name='needUpdate' direction='out'/></method>"
"  <method name='AboutToShowGroup'><arg type='ai' name='ids' direction='in'/><arg type='ai' name='updatesNeeded' direction='out'/><arg type='ai' name='idErrors' direction='out'/></method>"
"  <signal name='LayoutUpdated'><arg type='u' name='revision'/><arg type='i' name='parent'/></signal>"
"  <signal name='ItemsPropertiesUpdated'><arg type='a(ia{sv})' name='updatedProps'/><arg type='a(ias)' name='removedProps'/></signal>"
" </interface>"
"</node>";

typedef struct {
    guint khz;
    char *name;
} Station;

typedef struct {
    gboolean is_gnss;
    int bus_id;
    GMainLoop *loop;
    GDBusConnection *conn;
    char *bus_name;
    GDBusNodeInfo *sni_info;
    GDBusNodeInfo *menu_info;
    guint own_id;
    guint sni_reg;
    guint menu_reg;
    guint poll_timer;

    char *last_icon;
    char *last_tip;

    /* FM */
    gboolean fm_running;
    guint fm_freq;          /* kHz, 0 = 不知道 */
    int fm_signal;
    gboolean fm_stereo;
    gboolean fm_muted;
    guint fm_last_freq;
    gint64 fm_mute_at;      /* monotonic us */
    GPtrArray *stations;

    /* GNSS */
    gboolean gnss_active;
    char *gnss_note;
    char *gnss_sats;
    int gnss_nsat;
    int gnss_fix;
    char *gnss_lat;
    char *gnss_lon;
    char *gnss_alt;
    int gnss_valid;

    /* 主题色缓存（跟随面板明暗） */
    char *tint;
    gint64 tint_at;
} Tray;

typedef struct {
    int id;
    char *label;
    gboolean enabled;
    gboolean visible;
    char *type;
} ItemSpec;

static void item_spec_free(gpointer p)
{
    ItemSpec *s = p;
    if (!s) return;
    g_free(s->label);
    g_free(s->type);
    g_free(s);
}

static void stations_free(gpointer p)
{
    Station *s = p;
    if (!s) return;
    g_free(s->name);
    g_free(s);
}

static void set_string(char **dst, const char *src)
{
    if (!src) src = "";
    if (!*dst || strcmp(*dst, src) != 0) {
        g_free(*dst);
        *dst = g_strdup(src);
    }
}

static gboolean bytes_contains(const char *buf, gsize len, const char *needle)
{
    gsize nl = strlen(needle);
    if (!nl || len < nl) return FALSE;
    for (gsize i = 0; i + nl <= len; i++)
        if (memcmp(buf + i, needle, nl) == 0)
            return TRUE;
    return FALSE;
}

/* debounce: 大菜单属性每次只发变化项，避免 Plasma 反复重画托盘 */
static GVariant *empty_pixmaps(void)
{
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a(iiay)"));
    return g_variant_builder_end(&b);
}

static GVariant *make_tooltip(const char *icon, const char *title, const char *tip)
{
    GVariant *children[4] = {
        g_variant_new_string(icon),
        empty_pixmaps(),
        g_variant_new_string(title),
        g_variant_new_string(tip)
    };
    return g_variant_new_tuple(children, 4);
}

/* ---- 同步执行子进程（只用于快捷读取状态的短命令） ---- */
static int run_sync_capture(char **argv, char **out)
{
    GError *err = NULL;
    gint status = 0;
    gchar *stdout_buf = NULL;
    gboolean ok = g_spawn_sync(NULL, argv, NULL,
                               G_SPAWN_SEARCH_PATH |
                               G_SPAWN_STDERR_TO_DEV_NULL,
                               NULL, NULL, &stdout_buf, NULL, &status, &err);
    if (!ok) {
        if (err) g_error_free(err);
        g_free(stdout_buf);
        if (out) *out = NULL;
        return -1;
    }
    int rc = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    if (out) *out = stdout_buf;
    else g_free(stdout_buf);
    return rc;
}

static int run_sync(char **argv)
{
    return run_sync_capture(argv, NULL);
}

static void spawn_async(char **argv)
{
    GError *err = NULL;
    GPid pid = 0;
    gboolean ok = g_spawn_async(NULL, argv, NULL,
                                G_SPAWN_SEARCH_PATH |
                                G_SPAWN_STDERR_TO_DEV_NULL,
                                NULL, NULL, &pid, &err);
    if (!ok) {
        if (err) {
            fprintf(stderr, "gemini-tray: 启动 %s 失败: %s\n", argv[0], err->message);
            g_error_free(err);
        }
    }
}

/* ---- PID/状态读取 ---- */
static gboolean pid_alive(pid_t pid)
{
    char path[64];
    struct stat st;
    if (pid <= 1) return FALSE;
    g_snprintf(path, sizeof(path), "/proc/%ld", (long)pid);
    return stat(path, &st) == 0;
}

static gboolean read_pid_file(const char *path, pid_t *pid_out)
{
    gchar *contents = NULL;
    if (!g_file_get_contents(path, &contents, NULL, NULL))
        return FALSE;
    char *end = NULL;
    long v = strtol(contents, &end, 10);
    g_free(contents);
    if (end == contents || v <= 1) return FALSE;
    if (!pid_alive((pid_t)v)) return FALSE;
    if (pid_out) *pid_out = (pid_t)v;
    return TRUE;
}

static gboolean fm_bridge_running(void)
{
    const char *xdg = g_getenv("XDG_RUNTIME_DIR");
    char *p1 = NULL, *p3 = NULL;
    gboolean ok = FALSE;
    if (xdg && *xdg) {
        p1 = g_build_filename(xdg, "gemini-fm-audio.pid", NULL);
        if (read_pid_file(p1, NULL)) { ok = TRUE; goto done; }
    }
    if (read_pid_file(FM_PID_RUN, NULL)) { ok = TRUE; goto done; }
    p3 = g_strdup_printf("/tmp/gemini-fm-audio.%d.pid", (int)getuid());
    if (read_pid_file(p3, NULL)) { ok = TRUE; goto done; }
done:
    g_free(p1);
    g_free(p3);
    return ok;
}

static gboolean fm_gui_running(void)
{
    GDir *dir = g_dir_open("/proc", 0, NULL);
    if (!dir) return FALSE;
    const char *name;
    gboolean found = FALSE;
    while (!found && (name = g_dir_read_name(dir)) != NULL) {
        if (!g_ascii_isdigit(name[0])) continue;
        char path[64];
        g_snprintf(path, sizeof(path), "/proc/%s/cmdline", name);
        gchar *buf = NULL;
        gsize len = 0;
        if (!g_file_get_contents(path, &buf, &len, NULL)) continue;
        if (bytes_contains(buf, len, RADIO_GUI) &&
            bytes_contains(buf, len, "python3"))
            found = TRUE;
        g_free(buf);
    }
    g_dir_close(dir);
    return found;
}

/* ---- 主题色 / 图标名 ---- */
static void refresh_tint(Tray *t)
{
    if (t->is_gnss) return;
    gint64 now = g_get_monotonic_time();
    if (t->tint && (now - t->tint_at) < 30 * G_USEC_PER_SEC)
        return;
    char *debug = g_strdup(g_getenv("GEMINI_FM_DEBUG_TINT"));
    if (debug && *debug) {
        g_free(t->tint); t->tint = debug; t->tint_at = now;
        return;
    }
    g_free(debug);
    char *out = NULL;
    int rc = run_sync_capture((char *[]){"kreadconfig6", "--file", "kdeglobals",
                                         "--group", "Colors:Window", "--key", "ForegroundNormal", NULL}, &out);
    char *fg = NULL;
    if (rc == 0 && out) {
        g_strstrip(out);
        if (out[0] == '#' && strlen(out) >= 7) {
            fg = g_strndup(out, 7);
        } else if (out[0]) {
            int r=0,g=0,b=0;
            if (sscanf(out, "%d,%d,%d", &r,&g,&b) == 3) {
                fg = g_strdup_printf("#%02x%02x%02x", r & 255, g & 255, b & 255);
            }
        }
    }
    g_free(out);
    if (!fg) {
        out = NULL;
        rc = run_sync_capture((char *[]){"kreadconfig6", "--file", "kdeglobals",
                                         "--group", "Colors:Window", "--key", "BackgroundNormal", NULL}, &out);
        if (rc == 0 && out) {
            g_strstrip(out);
            char *bg = NULL;
            if (out[0] == '#' && strlen(out) >= 7) bg = g_strndup(out, 7);
            else if (out[0]) {
                int r=0,g=0,b=0;
                if (sscanf(out, "%d,%d,%d", &r,&g,&b) == 3)
                    bg = g_strdup_printf("#%02x%02x%02x", r & 255, g & 255, b & 255);
            }
            if (bg) {
                int r=strtol(bg+1,NULL,16)>>16 & 255;
                int g=strtol(bg+3,NULL,16)>>8 & 255;
                int b=strtol(bg+5,NULL,16) & 255;
                fg = g_strdup((0.299*r + 0.587*g + 0.114*b) > 128 ? "#232629" : "#eff0f1");
            }
            g_free(bg);
        }
        g_free(out);
    }
    if (!fg) fg = g_strdup("#eff0f1");
    g_free(t->tint);
    t->tint = fg;
    t->tint_at = now;
}

static guint parse_rgb_hex(const char *hex, int *r, int *g, int *b)
{
    if (!hex || (hex[0] != '#' && strlen(hex) < 7)) return 0;
    const char *p = hex[0] == '#' ? hex + 1 : hex;
    unsigned v = 0;
    if (sscanf(p, "%6x", &v) != 1) return 0;
    *r = (v >> 16) & 255; *g = (v >> 8) & 255; *b = v & 255;
    return 1;
}

static char *fm_icon_name(Tray *t)
{
    if (!t->fm_running) return g_strdup(ICON_FM_OFF);
    refresh_tint(t);
    int r=0,g=0,b=0;
    const char *tint = t->tint ? t->tint : ICON_GREY;
    parse_rgb_hex(tint, &r, &g, &b);
    int lum = (299 * r + 587 * g + 114 * b) / 1000;
    if (t->fm_running) {
        /* 面板浅（前景深）→ dark 图标；面板深（前景浅）→ light 图标 */
        if (lum < 128) return g_strdup(ICON_FM_LIGHT);
        return g_strdup(ICON_FM_DARK);
    }
    return g_strdup(ICON_FM_OFF);
}

static char *gnss_icon_name(Tray *t)
{
    return g_strdup(t->gnss_active ? ICON_GNSS_ON : ICON_GNSS_OFF);
}

static char *tray_icon_name(Tray *t)
{
    return t->is_gnss ? gnss_icon_name(t) : fm_icon_name(t);
}

/* ---- 文本 ---- */
static char *fm_mhz(guint khz)
{
    return g_strdup_printf("%.2f MHz", khz / 1000.0);
}

static char *fm_dbm(int signal, int step)
{
    if (step < 1) step = 1;
    double v = signal / 65535.0 * 60.0 - 111.0;
    double scaled = v / step;
    long q = (long)(scaled + (scaled >= 0 ? 0.5 : -0.5)) * step;
    return g_strdup_printf("%ld dBm", q);
}

static char *fm_state_text(Tray *t)
{
    if (t->fm_running && t->fm_freq) {
        char *mhz = fm_mhz(t->fm_freq);
        GString *s = g_string_new(NULL);
        g_string_append_printf(s, "播放中 · %s", mhz);
        g_free(mhz);
        if (t->fm_signal) {
            char *db = fm_dbm(t->fm_signal, 1);
            g_string_append_printf(s, " · %s · %s",
                                   t->fm_stereo ? "立体声" : "单声道", db);
            g_free(db);
        }
        if (t->fm_muted) g_string_append(s, " · 已静音");
        return g_string_free(s, FALSE);
    }
    if (t->fm_running) return g_strdup("播放中（读不到调谐器状态）");
    char *mhz = fm_mhz(t->fm_last_freq);
    char *out = g_strdup_printf("未播放 · 上次 %s", mhz);
    g_free(mhz);
    return out;
}

static char *fm_tooltip_text(Tray *t)
{
    GString *s = g_string_new("FM 收音机：");
    if (t->fm_running && t->fm_freq) {
        char *mhz = fm_mhz(t->fm_freq);
        g_string_append_printf(s, "播放中 · %s", mhz);
        g_free(mhz);
        if (t->fm_signal) {
            char *db = fm_dbm(t->fm_signal, 3);
            g_string_append_printf(s, " · %s · %s",
                                   t->fm_stereo ? "立体声" : "单声道", db);
            g_free(db);
        }
        if (t->fm_muted) g_string_append(s, " · 已静音");
    } else if (t->fm_running) {
        g_string_append(s, "播放中（读不到调谐器状态）");
    } else {
        char *mhz = fm_mhz(t->fm_last_freq);
        g_string_append_printf(s, "未播放 · 上次 %s", mhz);
        g_free(mhz);
    }
    g_string_append(s, "\n点一下打开 FM 界面");
    return g_string_free(s, FALSE);
}

static char *gnss_sats_text(Tray *t)
{
    if (!t->gnss_active) return g_strdup("卫星：未启用");
    if (t->gnss_nsat) {
        char *out = g_strdup_printf("卫星：%d 颗", t->gnss_nsat);
        if (t->gnss_sats && t->gnss_sats[0]) {
            char *s2 = g_strdup(t->gnss_sats);
            for (char *p = s2; *p; p++) if (*p == ',') *p = ' ';
            char *tmp = g_strdup_printf("%s（%s）", out, s2);
            g_free(out); g_free(s2);
            return tmp;
        }
        return out;
    }
    if (t->gnss_valid)
        return g_strdup_printf("卫星：正在搜（本秒 %d 个通道有测量）", t->gnss_valid);
    return g_strdup("卫星：还没搜到");
}

static char *gnss_position_text(Tray *t)
{
    if (t->gnss_fix && t->gnss_lat && t->gnss_lat[0] &&
        t->gnss_lon && t->gnss_lon[0]) {
        char *end1 = NULL, *end2 = NULL;
        double lat = g_ascii_strtod(t->gnss_lat, &end1);
        double lon = g_ascii_strtod(t->gnss_lon, &end2);
        if (end1 == t->gnss_lat || (end1 && *end1) ||
            end2 == t->gnss_lon || (end2 && *end2)) {
            return g_strdup_printf("位置：%s, %s", t->gnss_lat, t->gnss_lon);
        }
        const char *ns = lat >= 0 ? "N" : "S";
        const char *ew = lon >= 0 ? "E" : "W";
        GString *s = g_string_new(NULL);
        g_string_append_printf(s, "位置：%.6f°%s, %.6f°%s",
                               lat >= 0 ? lat : -lat, ns,
                               lon >= 0 ? lon : -lon, ew);
        if (t->gnss_alt && t->gnss_alt[0])
            g_string_append_printf(s, "，海拔 %s m", t->gnss_alt);
        return g_string_free(s, FALSE);
    }
    if (t->gnss_valid)
        return g_strdup_printf("位置：还没有定位（本秒 %d 个通道有测量，正在搜星）",
                               t->gnss_valid);
    return g_strdup("位置：还没有定位（等待卫星）");
}

static char *gnss_tooltip_text(Tray *t)
{
    GString *s = g_string_new(NULL);
    if (t->gnss_active) {
        g_string_append(s, "GPS：已开启");
        if (t->gnss_nsat)
            g_string_append_printf(s, "（%d 颗卫星）", t->gnss_nsat);
        else if (t->gnss_note && t->gnss_note[0] && strcmp(t->gnss_note, "-") != 0)
            g_string_append_printf(s, "（%s）", t->gnss_note);
    } else {
        g_string_append(s, "GPS：已关闭（点击开启）");
    }
    if (t->gnss_active) {
        char *pos = gnss_position_text(t);
        g_string_append_printf(s, "\n%s", pos);
        g_free(pos);
    }
    return g_string_free(s, FALSE);
}

static char *tray_tip(Tray *t)
{
    return t->is_gnss ? gnss_tooltip_text(t) : fm_tooltip_text(t);
}

/* ---- 站台 JSON（只取 freq/name/ps；不引入 json-glib） ---- */
static void utf8_append_codepoint(GString *out, unsigned cp)
{
    if (cp <= 0x7f) g_string_append_c(out, (char)cp);
    else if (cp <= 0x7ff) {
        g_string_append_c(out, (char)(0xc0 | (cp >> 6)));
        g_string_append_c(out, (char)(0x80 | (cp & 0x3f)));
    } else if (cp <= 0xffff) {
        g_string_append_c(out, (char)(0xe0 | (cp >> 12)));
        g_string_append_c(out, (char)(0x80 | ((cp >> 6) & 0x3f)));
        g_string_append_c(out, (char)(0x80 | (cp & 0x3f)));
    } else {
        g_string_append_c(out, (char)(0xf0 | (cp >> 18)));
        g_string_append_c(out, (char)(0x80 | ((cp >> 12) & 0x3f)));
        g_string_append_c(out, (char)(0x80 | ((cp >> 6) & 0x3f)));
        g_string_append_c(out, (char)(0x80 | (cp & 0x3f)));
    }
}

/* 从 p（指向开引号）解析 JSON 字符串，返回新字符串并推进 *pp 到闭引号后 */
static char *json_parse_string(const char *p, const char **pp)
{
    if (!p || *p != '"') return g_strdup("");
    p++;
    GString *out = g_string_new(NULL);
    while (*p && *p != '"') {
        if (*p != '\\') { g_string_append_c(out, *p++); continue; }
        p++;
        if (!*p) break;
        switch (*p) {
        case '"': g_string_append_c(out, '"'); p++; break;
        case '\\': g_string_append_c(out, '\\'); p++; break;
        case '/': g_string_append_c(out, '/'); p++; break;
        case 'b': g_string_append_c(out, '\b'); p++; break;
        case 'f': g_string_append_c(out, '\f'); p++; break;
        case 'n': g_string_append_c(out, '\n'); p++; break;
        case 'r': g_string_append_c(out, '\r'); p++; break;
        case 't': g_string_append_c(out, '\t'); p++; break;
        case 'u': {
            unsigned cp = 0;
            if (sscanf(p + 1, "%4x", &cp) == 1) {
                p += 5;
                if (cp >= 0xd800 && cp <= 0xdbff && p[0] == '\\' && p[1] == 'u') {
                    unsigned lo = 0;
                    if (sscanf(p + 2, "%4x", &lo) == 1 && lo >= 0xdc00 && lo <= 0xdfff) {
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                        p += 6;
                    }
                }
                utf8_append_codepoint(out, cp);
            } else {
                p++;
            }
            break;
        }
        default: g_string_append_c(out, *p++); break;
        }
    }
    if (*p == '"') p++;
    if (pp) *pp = p;
    return g_string_free(out, FALSE);
}

static char *extract_json_string_key(const char *start, const char *end,
                                     const char *key, char **next_after)
{
    size_t klen = strlen(key);
    char *pat = g_strdup_printf("\"%s\"", key);
    const char *p = start;
    char *result = NULL;
    while (p && p < end) {
        const char *q = g_strstr_len(p, end - p, pat);
        if (!q) break;
        const char *r = q + strlen(pat);
        while (r < end && g_ascii_isspace(*r)) r++;
        if (r < end && *r == ':') {
            r++;
            while (r < end && g_ascii_isspace(*r)) r++;
            if (r < end && *r == '"') {
                const char *after = NULL;
                result = json_parse_string(r, &after);
                if (next_after) *next_after = (char *)after;
                break;
            }
        }
        p = q + strlen(pat);
    }
    (void)klen;
    g_free(pat);
    return result ? result : g_strdup("");
}

static void stations_add_sorted(GPtrArray *arr, guint khz, char *name)
{
    Station *st = g_new0(Station, 1);
    st->khz = khz;
    st->name = name;
    guint pos = arr->len;
    for (guint i = 0; i < arr->len; i++) {
        Station *e = g_ptr_array_index(arr, i);
        if (khz < e->khz) { pos = i; break; }
    }
    g_ptr_array_insert(arr, (gint)pos, st);
}

static GPtrArray *fm_load_stations(void)
{
    GPtrArray *arr = g_ptr_array_new_with_free_func(stations_free);
    char *path = g_build_filename(g_get_home_dir(), ".config", "gemini-radio",
                                  "stations.json", NULL);
    gchar *data = NULL;
    gsize len = 0;
    if (!g_file_get_contents(path, &data, &len, NULL)) {
        g_free(path);
        return arr;
    }
    g_free(path);
    const char *p = data;
    while ((p = strstr(p, "\"freq\"")) != NULL) {
        const char *q = p + strlen("\"freq\"");
        while (*q && g_ascii_isspace(*q)) q++;
        if (*q == ':') q++;
        while (*q && g_ascii_isspace(*q)) q++;
        gboolean quoted = FALSE;
        if (*q == '"') { quoted = TRUE; q++; }
        char *endnum = NULL;
        long khz = strtol(q, &endnum, 10);
        if (endnum == q) { p += 6; continue; }
        if (quoted && *endnum == '"') endnum++;
        /* 找所在对象的 { ... } 边界 */
        const char *open = p;
        while (open > data && *open != '{') open--;
        if (*open != '{') { p = endnum; continue; }
        int depth = 0;
        gboolean instr = FALSE, esc = FALSE;
        const char *close = open;
        for (const char *s = open; s < data + len; s++) {
            char ch = *s;
            if (instr) {
                if (esc) esc = FALSE;
                else if (ch == '\\') esc = TRUE;
                else if (ch == '"') instr = FALSE;
            } else {
                if (ch == '"') instr = TRUE;
                else if (ch == '{') depth++;
                else if (ch == '}') {
                    depth--;
                    if (depth == 0) { close = s; break; }
                }
            }
            close = s;
        }
        if (close > open && khz >= 87500 && khz <= 108000) {
            char *name = extract_json_string_key(open, close + 1, "name", NULL);
            if (!name || !name[0]) {
                g_free(name);
                name = extract_json_string_key(open, close + 1, "ps", NULL);
            }
            g_strstrip(name);
            stations_add_sorted(arr, (guint)khz, name);
        }
        p = (endnum > p) ? endnum : p + 6;
    }
    g_free(data);
    return arr;
}

/* ---- FM 状态读取 ---- */
static void fm_read_tuner(guint *freq, int *signal, gboolean *stereo)
{
    *freq = 0; *signal = 0; *stereo = FALSE;
    int fd = open(RADIO_DEV, O_RDWR | O_NONBLOCK);
    if (fd < 0) return;
    struct v4l2_frequency f;
    memset(&f, 0, sizeof(f));
    f.tuner = 0;
    f.type = V4L2_TUNER_RADIO;
    if (ioctl(fd, VIDIOC_G_FREQUENCY, &f) == 0) {
        *freq = (guint)(f.frequency / 16);
    }
    struct v4l2_tuner tu;
    memset(&tu, 0, sizeof(tu));
    tu.index = 0;
    tu.type = V4L2_TUNER_RADIO;
    if (ioctl(fd, VIDIOC_G_TUNER, &tu) == 0) {
        *signal = (int)tu.signal;
        *stereo = (tu.rxsubchans & V4L2_TUNER_SUB_STEREO) != 0;
    }
    close(fd);
}

static gboolean fm_is_muted(Tray *t)
{
    gint64 now = g_get_monotonic_time();
    if (t->fm_mute_at && (now - t->fm_mute_at) < 10 * G_USEC_PER_SEC)
        return t->fm_muted;
    char *out = NULL;
    int rc = run_sync_capture((char *[]){"wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@", NULL}, &out);
    gboolean muted = (rc == 0 && out && strstr(out, "[MUTED]") != NULL);
    g_free(out);
    t->fm_mute_at = now;
    t->fm_muted = muted;
    return muted;
}

static void fm_refresh(Tray *t)
{
    t->fm_running = fm_bridge_running();
    if (t->fm_running) {
        guint freq = 0;
        int sig = 0;
        gboolean stereo = FALSE;
        fm_read_tuner(&freq, &sig, &stereo);
        if (freq) {
            t->fm_freq = freq;
            t->fm_last_freq = freq;
        }
        t->fm_signal = sig;
        t->fm_stereo = stereo;
    } else {
        t->fm_freq = 0;
        t->fm_signal = 0;
        t->fm_stereo = FALSE;
    }
    if (t->stations) g_ptr_array_free(t->stations, TRUE);
    t->stations = fm_load_stations();
    fm_is_muted(t);
}

static gboolean tray_emit_full(Tray *t);
static void fm_schedule_after(Tray *t, guint ms);

static void fm_open_gui(Tray *t)
{
    if (fm_gui_running()) {
        fprintf(stderr, "gemini-tray: gemini-radio 已在运行\n");
        return;
    }
    guint khz = t->fm_freq ? t->fm_freq : t->fm_last_freq;
    char freqbuf[32];
    g_snprintf(freqbuf, sizeof(freqbuf), "%.2f", khz / 1000.0);
    char *argv[] = {"setsid", RADIO_GUI, "--freq", freqbuf, NULL};
    spawn_async(argv);
}

static void fm_spawn_bridge(gboolean on, guint khz)
{
    if (on) {
        char freqbuf[32];
        g_snprintf(freqbuf, sizeof(freqbuf), "%.2f", khz / 1000.0);
        char *argv[] = {BRIDGE, "on", freqbuf, NULL};
        spawn_async(argv);
    } else {
        char *argv[] = {BRIDGE, "off", NULL};
        spawn_async(argv);
    }
}

static void fm_toggle_bridge(Tray *t)
{
    if (t->fm_running) {
        fm_spawn_bridge(FALSE, 0);
        fm_schedule_after(t, 1000);
    } else {
        fm_spawn_bridge(TRUE, t->fm_freq ? t->fm_freq : t->fm_last_freq);
        fm_schedule_after(t, 1500);
    }
}

static void fm_toggle_mute(Tray *t)
{
    char *argv[] = {"wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle", NULL};
    spawn_async(argv);
    fm_schedule_after(t, 400);
}

static void fm_tune(Tray *t, guint khz)
{
    if (t->fm_running) {
        char freqbuf[32];
        g_snprintf(freqbuf, sizeof(freqbuf), "%.2f", khz / 1000.0);
        char *argv[] = {"fm", "-q", freqbuf, NULL};
        spawn_async(argv);
        fm_schedule_after(t, 1200);
    } else {
        fm_spawn_bridge(TRUE, khz);
        fm_schedule_after(t, 1500);
    }
    t->fm_last_freq = khz;
}

/* ---- GNSS 状态读取 ---- */
static void gnss_refresh(Tray *t)
{
    int rc = run_sync((char *[]){"systemctl", "is-active", "--quiet", GNSS_UNIT, NULL});
    t->gnss_active = (rc == 0);
    set_string(&t->gnss_note, "-");
    set_string(&t->gnss_sats, "");
    t->gnss_nsat = 0; t->gnss_fix = 0; t->gnss_valid = 0;
    set_string(&t->gnss_lat, ""); set_string(&t->gnss_lon, ""); set_string(&t->gnss_alt, "");
    gchar *data = NULL;
    if (g_file_get_contents(GNSS_STATUS, &data, NULL, NULL)) {
        gboolean has_valid = FALSE;
        int meas = 0;
        char **lines = g_strsplit(data, "\n", -1);
        for (char **lp = lines; lp && *lp; lp++) {
            char *line = g_strdup(*lp);
            g_strstrip(line);
            char *eq = strchr(line, '=');
            if (eq) {
                *eq = 0;
                char *key = line;
                char *val = eq + 1;
                g_strstrip(key);
                if (!strcmp(key, "note")) set_string(&t->gnss_note, val);
                else if (!strcmp(key, "sats")) set_string(&t->gnss_sats, val);
                else if (!strcmp(key, "nsat")) t->gnss_nsat = atoi(val);
                else if (!strcmp(key, "fix")) t->gnss_fix = atoi(val);
                else if (!strcmp(key, "lat")) set_string(&t->gnss_lat, val);
                else if (!strcmp(key, "lon")) set_string(&t->gnss_lon, val);
                else if (!strcmp(key, "alt")) set_string(&t->gnss_alt, val);
                else if (!strcmp(key, "valid")) { t->gnss_valid = atoi(val); has_valid = TRUE; }
                else if (!strcmp(key, "meas")) { meas = atoi(val); }
            }
            g_free(line);
        }
        g_strfreev(lines);
        if (!has_valid && meas > 0) t->gnss_valid = meas;
        g_free(data);
    }
}

static void gnss_toggle(Tray *t)
{
    char *verb = t->gnss_active ? (char *)"stop" : (char *)"start";
    char *argv[] = {"systemctl", verb, GNSS_UNIT, NULL};
    int rc = run_sync(argv);
    fprintf(stderr, "gemini-tray: 执行 systemctl %s %s -> rc=%d\n", verb, GNSS_UNIT, rc);
    if (rc != 0) {
        fprintf(stderr, "gemini-tray: systemctl 返回 %d，改用 pkexec\n", rc);
        char *pkargv[] = {"pkexec", "/usr/local/bin/gemini-gnss",
                          t->gnss_active ? "off" : "on", NULL};
        spawn_async(pkargv);
    }
    fm_schedule_after(t, 1500);
}

static gboolean on_after_action(gpointer data)
{
    Tray *t = data;
    if (t->is_gnss) {
        gnss_refresh(t);
        tray_emit_full(t);
    } else {
        fm_refresh(t);
        tray_emit_full(t);
    }
    return G_SOURCE_REMOVE;
}

static void fm_schedule_after(Tray *t, guint ms)
{
    g_timeout_add(ms, on_after_action, t);
}

/* ---- D-Bus 属性 / 菜单 ---- */

static GVariant *make_item_props(const char *label, gboolean enabled,
                                 gboolean visible, const char *type)
{
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&b, "{sv}", "label", g_variant_new_string(label ? label : ""));
    g_variant_builder_add(&b, "{sv}", "enabled", g_variant_new_boolean(enabled));
    g_variant_builder_add(&b, "{sv}", "visible", g_variant_new_boolean(visible));
    g_variant_builder_add(&b, "{sv}", "type", g_variant_new_string(type ? type : "standard"));
    return g_variant_builder_end(&b);
}

static void specs_add(GPtrArray *specs, int id, char *label, gboolean enabled,
                      gboolean visible, const char *type)
{
    ItemSpec *s = g_new0(ItemSpec, 1);
    s->id = id;
    s->label = label;
    s->enabled = enabled;
    s->visible = visible;
    s->type = g_strdup(type ? type : "standard");
    g_ptr_array_add(specs, s);
}

static GPtrArray *tray_menu_specs(Tray *t)
{
    GPtrArray *specs = g_ptr_array_new_with_free_func(item_spec_free);
    if (t->is_gnss) {
        char *l1 = g_strdup(t->gnss_active ? "关闭 GPS" : "打开 GPS");
        specs_add(specs, 1, l1, TRUE, TRUE, "standard");
        char *state = g_strdup(t->gnss_active ? "已开启" : "已关闭");
        if (t->gnss_note && t->gnss_note[0] && strcmp(t->gnss_note, "-") != 0 &&
            strcmp(t->gnss_note, "镜像已灌入，运行中") != 0) {
            char *tmp = g_strdup_printf("状态：%s，%s", state, t->gnss_note);
            g_free(state); state = tmp;
        } else {
            char *tmp = g_strdup_printf("状态：%s", state);
            g_free(state); state = tmp;
        }
        specs_add(specs, 2, state, FALSE, TRUE, "standard");
        specs_add(specs, 6, gnss_sats_text(t), FALSE, TRUE, "standard");
        specs_add(specs, 5, gnss_position_text(t), FALSE, TRUE, "standard");
        specs_add(specs, 3, g_strdup(""), TRUE, FALSE, "separator");
        specs_add(specs, 4, g_strdup("详情：终端运行 gemini-gnss status"), FALSE, TRUE, "standard");
    } else {
        specs_add(specs, 1, g_strdup("打开 FM 界面"), TRUE, TRUE, "standard");
        specs_add(specs, 2, g_strdup(t->fm_running ? "停止播放" : "开始播放"), TRUE, TRUE, "standard");
        specs_add(specs, 3, g_strdup(t->fm_muted ? "取消静音" : "静音"), TRUE, TRUE, "standard");
        char *st = fm_state_text(t);
        char *sl = g_strdup_printf("状态：%s", st);
        g_free(st);
        specs_add(specs, 4, sl, FALSE, TRUE, "standard");
        specs_add(specs, 5, g_strdup(""), TRUE, FALSE, "separator");
        if (t->stations && t->stations->len > 0) {
            guint n = MIN(t->stations->len, 8u);
            for (guint i = 0; i < n; i++) {
                Station *stn = g_ptr_array_index(t->stations, i);
                char *mhz = fm_mhz(stn->khz);
                char *label;
                if (stn->name && stn->name[0]) {
                    if (t->fm_freq == stn->khz)
                        label = g_strdup_printf("● %s  %s", mhz, stn->name);
                    else
                        label = g_strdup_printf("%s  %s", mhz, stn->name);
                } else {
                    if (t->fm_freq == stn->khz)
                        label = g_strdup_printf("● %s", mhz);
                    else
                        label = g_strdup(mhz);
                }
                g_free(mhz);
                specs_add(specs, 100 + (int)i, label, TRUE, TRUE, "standard");
            }
        } else {
            specs_add(specs, 120, g_strdup("还没有频道：先打开界面扫描存台"),
                      FALSE, TRUE, "standard");
        }
        specs_add(specs, 6, g_strdup(""), TRUE, FALSE, "separator");
        specs_add(specs, 7, g_strdup("退出托盘图标"), TRUE, TRUE, "standard");
    }
    return specs;
}

static GVariant *make_root_props(void)
{
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&b, "{sv}", "children-display",
                          g_variant_new_string("submenu"));
    return g_variant_builder_end(&b);
}

static GVariant *build_root_layout(Tray *t)
{
    GPtrArray *specs = tray_menu_specs(t);
    GVariantBuilder children;
    g_variant_builder_init(&children, G_VARIANT_TYPE("av"));
    for (guint i = 0; i < specs->len; i++) {
        ItemSpec *s = g_ptr_array_index(specs, i);
        GVariantBuilder empty_children;
        g_variant_builder_init(&empty_children, G_VARIANT_TYPE("av"));
        GVariant *props = make_item_props(s->label, s->enabled, s->visible, s->type);
        GVariant *kids = g_variant_builder_end(&empty_children);
        GVariant *tuple_children[3] = {
            g_variant_new_int32(s->id),
            props,
            kids
        };
        GVariant *item = g_variant_new_tuple(tuple_children, 3);
        g_variant_builder_add_value(&children, g_variant_new_variant(item));
    }
    g_ptr_array_free(specs, TRUE);
    GVariant *root_children[3] = {
        g_variant_new_int32(0),
        make_root_props(),
        g_variant_builder_end(&children)
    };
    return g_variant_new_tuple(root_children, 3);
}

static GVariant *tray_sni_get_property(GDBusConnection *connection,
                                       const gchar *sender,
                                       const gchar *object_path,
                                       const gchar *interface_name,
                                       const gchar *property_name,
                                       GError **error,
                                       gpointer user_data)
{
    Tray *t = user_data;
    (void)connection; (void)sender; (void)object_path;
    (void)interface_name; (void)error;
    char *icon = tray_icon_name(t);
    GVariant *ret = NULL;
    if (!strcmp(property_name, "Category")) ret = g_variant_new_string("SystemServices");
    else if (!strcmp(property_name, "Id")) ret = g_variant_new_string(t->is_gnss ? "gemini-gnss" : "gemini-fm");
    else if (!strcmp(property_name, "Title")) ret = g_variant_new_string(t->is_gnss ? "GPS" : "FM");
    else if (!strcmp(property_name, "Status")) ret = g_variant_new_string("Active");
    else if (!strcmp(property_name, "IconName")) ret = g_variant_new_string(icon);
    else if (!strcmp(property_name, "IconPixmap") ||
             !strcmp(property_name, "OverlayIconPixmap") ||
             !strcmp(property_name, "AttentionIconPixmap"))
        ret = empty_pixmaps();
    else if (!strcmp(property_name, "OverlayIconName") ||
             !strcmp(property_name, "AttentionIconName") ||
             !strcmp(property_name, "AttentionMovieName"))
        ret = g_variant_new_string("");
    else if (!strcmp(property_name, "ToolTip")) {
        char *tip = tray_tip(t);
        ret = make_tooltip(icon, t->is_gnss ? "GPS" : "FM", tip);
        g_free(tip);
    } else if (!strcmp(property_name, "ItemIsMenu")) {
        ret = g_variant_new_boolean(TRUE);
    } else if (!strcmp(property_name, "Menu")) {
        ret = g_variant_new_object_path(MENU_PATH);
    } else {
        ret = g_variant_new_string("");
    }
    g_free(icon);
    return ret;
}

static void tray_sni_method_call(GDBusConnection *connection,
                                 const gchar *sender,
                                 const gchar *object_path,
                                 const gchar *interface_name,
                                 const gchar *method_name,
                                 GVariant *parameters,
                                 GDBusMethodInvocation *invocation,
                                 gpointer user_data)
{
    Tray *t = user_data;
    (void)connection; (void)sender; (void)object_path;
    (void)interface_name; (void)parameters;
    if (!strcmp(method_name, "Activate") || !strcmp(method_name, "SecondaryActivate")) {
        g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
        if (t->is_gnss) gnss_toggle(t);
        else fm_open_gui(t);
        return;
    }
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
}

static GVariant *tray_menu_get_property(GDBusConnection *connection,
                                        const gchar *sender,
                                        const gchar *object_path,
                                        const gchar *interface_name,
                                        const gchar *property_name,
                                        GError **error,
                                        gpointer user_data)
{
    (void)connection; (void)sender; (void)object_path;
    (void)interface_name; (void)error; (void)user_data;
    if (!strcmp(property_name, "Version")) return g_variant_new_uint32(3);
    if (!strcmp(property_name, "TextDirection")) return g_variant_new_string("ltr");
    if (!strcmp(property_name, "Status")) return g_variant_new_string("normal");
    if (!strcmp(property_name, "IconThemePath")) return g_variant_new_strv(NULL, 0);
    return g_variant_new_string("");
}

static void emit_menu_layout_updated(Tray *t)
{
    GError *err = NULL;
    g_dbus_connection_emit_signal(t->conn, NULL, MENU_PATH, "com.canonical.dbusmenu",
                                  "LayoutUpdated", g_variant_new("(ui)", 1u, 0), &err);
    if (err) g_error_free(err);
}

static gboolean quit_tray(gpointer data)
{
    g_main_loop_quit(data);
    return G_SOURCE_REMOVE;
}

static void tray_menu_handle_event(Tray *t, int iid, const char *event)
{
    if (strcmp(event, "clicked") && strcmp(event, "activated")) return;
    if (t->is_gnss) {
        if (iid == 1) gnss_toggle(t);
        return;
    }
    if (iid == 1) {
        fm_open_gui(t);
    } else if (iid == 2) {
        fm_toggle_bridge(t);
    } else if (iid == 3) {
        fm_toggle_mute(t);
    } else if (iid == 7) {
        fprintf(stderr, "gemini-tray: 退出\n");
        g_timeout_add(200, quit_tray, t->loop);
    } else if (iid >= 100 && iid < 120 && t->stations && t->stations->len > 0) {
        int idx = iid - 100;
        if (idx >= 0 && (guint)idx < t->stations->len) {
            Station *st = g_ptr_array_index(t->stations, idx);
            if (idx < 8) fm_tune(t, st->khz);
        }
    }
}

static void tray_menu_method_call(GDBusConnection *connection,
                                  const gchar *sender,
                                  const gchar *object_path,
                                  const gchar *interface_name,
                                  const gchar *method_name,
                                  GVariant *parameters,
                                  GDBusMethodInvocation *invocation,
                                  gpointer user_data)
{
    Tray *t = user_data;
    (void)connection; (void)sender; (void)object_path; (void)interface_name;

    if (!strcmp(method_name, "GetLayout")) {
        GVariant *root = build_root_layout(t);
        GVariant *children[2] = { g_variant_new_uint32(1), root };
        g_dbus_method_invocation_return_value(invocation, g_variant_new_tuple(children, 2));
        return;
    }
    if (!strcmp(method_name, "GetGroupProperties")) {
        GVariant *ids_v = g_variant_get_child_value(parameters, 0);
        gsize n_ids = g_variant_n_children(ids_v);
        int *ids = n_ids ? g_new(int, n_ids) : NULL;
        for (gsize i = 0; i < n_ids; i++) {
            GVariant *e = g_variant_get_child_value(ids_v, (gsize)i);
            ids[i] = g_variant_get_int32(e);
            g_variant_unref(e);
        }
        g_variant_unref(ids_v);
        GPtrArray *specs = tray_menu_specs(t);
        GVariantBuilder out;
        g_variant_builder_init(&out, G_VARIANT_TYPE("a(ia{sv})"));
        if (n_ids == 0) {
            for (int id = 0; id < 4096; id++) {
                GVariant *props = NULL;
                if (id == 0) {
                    props = make_root_props();
                } else {
                    for (guint i = 0; i < specs->len; i++) {
                        ItemSpec *s = g_ptr_array_index(specs, i);
                        if (s->id == id) {
                            props = make_item_props(s->label, s->enabled,
                                                    s->visible, s->type);
                            break;
                        }
                    }
                }
                if (!props) continue;
                GVariant *children[2] = { g_variant_new_int32(id), props };
                g_variant_builder_add_value(&out, g_variant_new_tuple(children, 2));
            }
        } else {
            for (gsize j = 0; j < n_ids; j++) {
                int id = ids[j];
                GVariant *props = NULL;
                if (id == 0) {
                    props = make_root_props();
                } else {
                    for (guint i = 0; i < specs->len; i++) {
                        ItemSpec *s = g_ptr_array_index(specs, i);
                        if (s->id == id) {
                            props = make_item_props(s->label, s->enabled,
                                                    s->visible, s->type);
                            break;
                        }
                    }
                }
                if (!props) continue;
                GVariant *children[2] = { g_variant_new_int32(id), props };
                g_variant_builder_add_value(&out, g_variant_new_tuple(children, 2));
            }
        }
        g_free(ids);
        g_ptr_array_free(specs, TRUE);
        GVariant *arr = g_variant_builder_end(&out);
        GVariant *tuple[1] = { arr };
        g_dbus_method_invocation_return_value(invocation, g_variant_new_tuple(tuple, 1));
        return;
    }
    if (!strcmp(method_name, "GetProperty")) {
        GVariant *inner = g_variant_new_string("");
        GVariant *v = g_variant_new_variant(inner);
        GVariant *tuple[1] = { v };
        g_dbus_method_invocation_return_value(invocation, g_variant_new_tuple(tuple, 1));
        return;
    }
    if (!strcmp(method_name, "AboutToShow")) {
        if (t->is_gnss) gnss_refresh(t); else fm_refresh(t);
        g_dbus_method_invocation_return_value(invocation, g_variant_new("(b)", TRUE));
        return;
    }
    if (!strcmp(method_name, "AboutToShowGroup")) {
        GVariant *e1 = g_variant_new_array(G_VARIANT_TYPE_INT32, NULL, 0);
        GVariant *e2 = g_variant_new_array(G_VARIANT_TYPE_INT32, NULL, 0);
        GVariant *tuple[2] = { e1, e2 };
        g_dbus_method_invocation_return_value(invocation, g_variant_new_tuple(tuple, 2));
        return;
    }
    if (!strcmp(method_name, "Event")) {
        GVariant *id_v = g_variant_get_child_value(parameters, 0);
        GVariant *ev_v = g_variant_get_child_value(parameters, 1);
        int iid = g_variant_get_int32(id_v);
        char *event = g_strdup(g_variant_get_string(ev_v, NULL));
        g_variant_unref(id_v);
        g_variant_unref(ev_v);
        g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
        tray_menu_handle_event(t, iid, event);
        g_free(event);
        return;
    }
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
}

static void emit_props_changed(Tray *t, gboolean full)
{
    char *icon = tray_icon_name(t);
    char *tip = tray_tip(t);
    GVariantBuilder changes;
    g_variant_builder_init(&changes, G_VARIANT_TYPE("a{sv}"));
    if (full) {
        g_variant_builder_add(&changes, "{sv}", "IconName", g_variant_new_string(icon));
        g_variant_builder_add(&changes, "{sv}", "IconPixmap", empty_pixmaps());
        g_variant_builder_add(&changes, "{sv}", "Status", g_variant_new_string("Active"));
        g_variant_builder_add(&changes, "{sv}", "ToolTip",
                              make_tooltip(icon, t->is_gnss ? "GPS" : "FM", tip));
        g_variant_builder_add(&changes, "{sv}", "Title", g_variant_new_string(t->is_gnss ? "GPS" : "FM"));
    } else {
        g_variant_builder_add(&changes, "{sv}", "ToolTip",
                              make_tooltip(icon, t->is_gnss ? "GPS" : "FM", tip));
    }
    GVariantBuilder invalid;
    g_variant_builder_init(&invalid, G_VARIANT_TYPE("as"));
    GVariant *children[3] = {
        g_variant_new_string("org.kde.StatusNotifierItem"),
        g_variant_builder_end(&changes),
        g_variant_builder_end(&invalid)
    };
    GVariant *body = g_variant_new_tuple(children, 3);
    GError *err = NULL;
    g_dbus_connection_emit_signal(t->conn, NULL, SNI_PATH, "org.freedesktop.DBus.Properties",
                                  "PropertiesChanged", body, &err);
    if (err) { fprintf(stderr, "gemini-tray: PropertiesChanged 失败: %s\n", err->message); g_error_free(err); }

    if (full) {
        gboolean icon_changed = (!t->last_icon || strcmp(t->last_icon, icon) != 0);
        gboolean tip_changed = (!t->last_tip || strcmp(t->last_tip, tip) != 0);
        if (icon_changed) {
            g_free(t->last_icon); t->last_icon = g_strdup(icon);
            g_dbus_connection_emit_signal(t->conn, NULL, SNI_PATH,
                                          "org.kde.StatusNotifierItem", "NewIcon",
                                          g_variant_new("()"), NULL);
        }
        if (tip_changed) {
            g_free(t->last_tip); t->last_tip = g_strdup(tip);
            g_dbus_connection_emit_signal(t->conn, NULL, SNI_PATH,
                                          "org.kde.StatusNotifierItem", "NewToolTip",
                                          g_variant_new("()"), NULL);
        }
        g_dbus_connection_emit_signal(t->conn, NULL, SNI_PATH,
                                      "org.kde.StatusNotifierItem", "NewStatus",
                                      g_variant_new("(s)", "Active"), NULL);
        emit_menu_layout_updated(t);
    } else {
        if (!t->last_tip || strcmp(t->last_tip, tip) != 0) {
            g_free(t->last_tip); t->last_tip = g_strdup(tip);
            g_dbus_connection_emit_signal(t->conn, NULL, SNI_PATH,
                                          "org.kde.StatusNotifierItem", "NewToolTip",
                                          g_variant_new("()"), NULL);
        }
    }
    g_free(icon);
    g_free(tip);
}

static gboolean tray_emit_full(Tray *t)
{
    if (!t->conn) return FALSE;
    emit_props_changed(t, TRUE);
    return TRUE;
}

/* ---- 轮询 ---- */
static gboolean tray_poll(gpointer data)
{
    Tray *t = data;
    if (t->is_gnss) {
        gboolean old_active = t->gnss_active;
        int old_nsat = t->gnss_nsat, old_fix = t->gnss_fix, old_valid = t->gnss_valid;
        char *old_note = g_strdup(t->gnss_note ? t->gnss_note : "");
        char *old_sats = g_strdup(t->gnss_sats ? t->gnss_sats : "");
        char *old_lat = g_strdup(t->gnss_lat ? t->gnss_lat : "");
        char *old_lon = g_strdup(t->gnss_lon ? t->gnss_lon : "");
        char *old_alt = g_strdup(t->gnss_alt ? t->gnss_alt : "");
        gnss_refresh(t);
        gboolean changed = old_active != t->gnss_active ||
                           old_nsat != t->gnss_nsat || old_fix != t->gnss_fix ||
                           old_valid != t->gnss_valid ||
                           strcmp(old_note, t->gnss_note ? t->gnss_note : "") ||
                           strcmp(old_sats, t->gnss_sats ? t->gnss_sats : "") ||
                           strcmp(old_lat, t->gnss_lat ? t->gnss_lat : "") ||
                           strcmp(old_lon, t->gnss_lon ? t->gnss_lon : "") ||
                           strcmp(old_alt, t->gnss_alt ? t->gnss_alt : "");
        g_free(old_note); g_free(old_sats); g_free(old_lat); g_free(old_lon); g_free(old_alt);
        if (changed) emit_props_changed(t, TRUE);
    } else {
        gboolean old_running = t->fm_running;
        guint old_freq = t->fm_freq;
        int old_sigq = t->fm_signal / 3277;
        gboolean old_stereo = t->fm_stereo, old_muted = t->fm_muted;
        guint old_n = t->stations ? t->stations->len : 0;
        fm_refresh(t);
        gboolean running_changed = old_running != t->fm_running;
        gboolean other_changed = old_freq != t->fm_freq ||
                                 old_sigq != t->fm_signal / 3277 ||
                                 old_stereo != t->fm_stereo ||
                                 old_muted != t->fm_muted ||
                                 old_n != (t->stations ? t->stations->len : 0);
        if (running_changed) emit_props_changed(t, TRUE);
        else if (other_changed) emit_props_changed(t, FALSE);
    }
    return G_SOURCE_CONTINUE;
}

/* ---- 注册到 StatusNotifierWatcher ---- */
static const GDBusInterfaceVTable sni_vtable = {
    tray_sni_method_call,
    tray_sni_get_property,
    NULL,
    { 0 }
};

static const GDBusInterfaceVTable menu_vtable = {
    tray_menu_method_call,
    tray_menu_get_property,
    NULL,
    { 0 }
};

static gboolean register_watcher_idle(gpointer data);

static void watcher_registered_cb(GObject *source, GAsyncResult *res, gpointer data)
{
    Tray *t = data;
    GError *err = NULL;
    GVariant *v = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), res, &err);
    if (v) g_variant_unref(v);
    if (err) {
        fprintf(stderr, "gemini-tray: 注册到托盘失败（%s），10 秒后重试\n", err->message);
        g_error_free(err);
        g_timeout_add(10000, register_watcher_idle, t);
    }
}

static gboolean register_watcher_idle(gpointer data)
{
    Tray *t = data;
    if (!t->conn || !t->bus_name) return G_SOURCE_REMOVE;
    g_dbus_connection_call(t->conn,
                           "org.kde.StatusNotifierWatcher",
                           "/StatusNotifierWatcher",
                           "org.kde.StatusNotifierWatcher",
                           "RegisterStatusNotifierItem",
                           g_variant_new("(s)", t->bus_name),
                           NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL,
                           watcher_registered_cb, t);
    return G_SOURCE_REMOVE;
}

static void on_name_acquired(GDBusConnection *connection, const char *name, gpointer data)
{
    Tray *t = data;
    (void)connection; (void)name;
    g_timeout_add(500, register_watcher_idle, t);
}

static void on_name_lost(GDBusConnection *connection, const char *name, gpointer data)
{
    (void)connection; (void)data;
    fprintf(stderr, "gemini-tray: 总线名 %s 被抢/失去\n", name ? name : "?");
}

static void tray_free(Tray *t)
{
    if (!t) return;
    if (t->sni_reg) g_dbus_connection_unregister_object(t->conn, t->sni_reg);
    if (t->menu_reg) g_dbus_connection_unregister_object(t->conn, t->menu_reg);
    if (t->own_id) g_bus_unown_name(t->own_id);
    g_clear_object(&t->conn);
    if (t->sni_info) g_dbus_node_info_unref(t->sni_info);
    if (t->menu_info) g_dbus_node_info_unref(t->menu_info);
    g_free(t->bus_name);
    g_free(t->last_icon);
    g_free(t->last_tip);
    g_free(t->tint);
    if (t->stations) g_ptr_array_free(t->stations, TRUE);
    g_free(t->gnss_note);
    g_free(t->gnss_sats);
    g_free(t->gnss_lat);
    g_free(t->gnss_lon);
    g_free(t->gnss_alt);
    g_free(t);
}

static Tray *tray_new(gboolean is_gnss, int bus_id, GMainLoop *loop)
{
    GError *err = NULL;
    Tray *t = g_new0(Tray, 1);
    t->is_gnss = is_gnss;
    t->bus_id = bus_id;
    t->loop = loop;
    t->fm_last_freq = DEFAULT_FREQ;
    t->gnss_note = g_strdup("-");
    t->gnss_sats = g_strdup("");
    t->gnss_lat = g_strdup("");
    t->gnss_lon = g_strdup("");
    t->gnss_alt = g_strdup("");

    if (is_gnss) {
        gnss_refresh(t);
    } else {
        t->stations = g_ptr_array_new_with_free_func(stations_free);
        fm_refresh(t);
    }

    gchar *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, NULL, &err);
    if (!address) {
        fprintf(stderr, "gemini-tray: 无法获取 session bus 地址: %s\n",
                err ? err->message : "?");
        if (err) g_error_free(err);
        tray_free(t);
        return NULL;
    }
    t->conn = g_dbus_connection_new_for_address_sync(
        address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
        G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &err);
    g_free(address);
    if (!t->conn) {
        fprintf(stderr, "gemini-tray: 连接 session bus 失败: %s\n",
                err ? err->message : "?");
        if (err) g_error_free(err);
        tray_free(t);
        return NULL;
    }
    g_dbus_connection_set_exit_on_close(t->conn, FALSE);

    t->sni_info = g_dbus_node_info_new_for_xml(SNI_XML, &err);
    if (!t->sni_info) {
        fprintf(stderr, "gemini-tray: SNI XML 解析失败: %s\n", err->message);
        g_error_free(err);
        tray_free(t);
        return NULL;
    }
    t->menu_info = g_dbus_node_info_new_for_xml(MENU_XML, &err);
    if (!t->menu_info) {
        fprintf(stderr, "gemini-tray: menu XML 解析失败: %s\n", err->message);
        g_error_free(err);
        tray_free(t);
        return NULL;
    }
    t->sni_reg = g_dbus_connection_register_object(
        t->conn, SNI_PATH, t->sni_info->interfaces[0], &sni_vtable, t, NULL, &err);
    if (!t->sni_reg) {
        fprintf(stderr, "gemini-tray: 注册 SNI 失败: %s\n", err ? err->message : "?");
        if (err) g_error_free(err);
        tray_free(t);
        return NULL;
    }
    t->menu_reg = g_dbus_connection_register_object(
        t->conn, MENU_PATH, t->menu_info->interfaces[0], &menu_vtable, t, NULL, &err);
    if (!t->menu_reg) {
        fprintf(stderr, "gemini-tray: 注册 menu 失败: %s\n", err ? err->message : "?");
        if (err) g_error_free(err);
        tray_free(t);
        return NULL;
    }
    t->bus_name = g_strdup_printf("org.kde.StatusNotifierItem-%d-%d",
                                  (int)getpid(), bus_id);
    t->own_id = g_bus_own_name_on_connection(t->conn, t->bus_name,
                                             G_BUS_NAME_OWNER_FLAGS_NONE,
                                             on_name_acquired, on_name_lost,
                                             t, NULL);
    guint interval = is_gnss ? 2000 : 2500;
    t->poll_timer = g_timeout_add(interval, tray_poll, t);
    return t;
}

static gboolean on_signal(gpointer data)
{
    GMainLoop *loop = data;
    g_main_loop_quit(loop);
    return G_SOURCE_CONTINUE;
}

int main(int argc, char **argv)
{
    if (argc > 1 && !strcmp(argv[1], "status")) {
        printf("gemini-tray: C 单进程托盘（FM + GNSS）\n");
        return 0;
    }
    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    Tray *fm = tray_new(FALSE, 1, loop);
    Tray *gnss = tray_new(TRUE, 2, loop);
    if (!fm && !gnss) {
        g_main_loop_unref(loop);
        return 1;
    }
    if (!fm) fprintf(stderr, "gemini-tray: FM 托盘启动失败，仅保留 GNSS\n");
    if (!gnss) fprintf(stderr, "gemini-tray: GNSS 托盘启动失败，仅保留 FM\n");
    g_unix_signal_add(SIGTERM, on_signal, loop);
    g_unix_signal_add(SIGINT, on_signal, loop);
    g_main_loop_run(loop);
    tray_free(fm);
    tray_free(gnss);
    g_main_loop_unref(loop);
    return 0;
}
