// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Host-side preview of the Gemini graphical boot menu.
 *
 * This is a layout/colour mock-up of the titan2-boot style menu adapted to
 * the Gemini PDA panel (2160x1080 landscape, i.e. the physical 1080x2160
 * framebuffer rotated by 270 degrees).  It renders into a plain memory
 * framebuffer and writes PPM files, so the menu can be reviewed without
 * flashing U-Boot.
 *
 * The drawing primitives (fb_fill/fb_text) mirror the Titan 2 boot menu
 * (https://github.com/Serlk/titan2-boot, GPL-2.0-or-later) and the 16x32
 * Terminus font is the one U-Boot already builds with
 * (CONFIG_VIDEO_FONT_16X32, include/video_font_ter16x32.h, GPL-2.0).
 *
 * Build:  make -C tools/uboot-menu-preview
 * Run:    tools/uboot-menu-preview/menu-preview --out /tmp/menu
 *         magick /tmp/menu/menu-*.ppm /tmp/menu/menu-*.png
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "video_font_ter16x32.h"

#define FONT_W 16
#define FONT_H 32
#define FONT_CHAR_PIXELS (FONT_W / 8 * FONT_H)

/* Logical (rotated) panel size: 2160x1080 landscape. */
#define W 2160
#define H 1080

/* titan2-boot palette (ARGB8888). */
#define COL_BG		0xff101418u
#define COL_FG		0xffd8dde3u
#define COL_DIM		0xff7d8590u
#define COL_SEL_BG	0xff3b82f6u
#define COL_SEL_FG	0xffffffffu
#define COL_ERR		0xffff6b6bu
#define COL_BAR_BG	0xff2a3038u
#define COL_TITLE	0xff8ab4f8u

/* Layout, in logical pixels.  Kept together so it is easy to tune. */
#define TITLE_Y		32
#define TITLE_SCALE	3
#define SUB_Y		140
#define SUB_SCALE	1
#define ITEMS_Y		196	/* top of the item area */
#define ITEM_PAD_V	12	/* air above/below a 1x glyph row */
#define ITEM_PAD_X	72	/* air left/right of the longest label */
#define SEL_X		80
#define SEL_W		(W - 2 * SEL_X)
#define STATUS_Y	916
#define STATUS_SCALE	2
#define BAR_X		200
#define BAR_W		(W - 2 * BAR_X)
#define BAR_H		12
#define BAR_Y		996
#define HINT_Y		1028
#define HINT_SCALE	1

static uint32_t fb[W * H];

static const char *menu_title = "Planet Gemini PDA";
static const char *menu_sign  = "Design By HZY";
static const char *sub_title = "eMMC \xfa extlinux \xfa U-Boot";

static const char *items[] = {
	"Linux (eMMC, extlinux)",
	"Android (eMMC boot3)",
	"Recovery (eMMC recovery)",
	"Fastboot (USB)",
	"USB mass storage (eMMC)",
	"U-Boot console",
	"Reset",
	"Exit to console",
};
/* short names for the countdown line ("Booting <short> in N s") */
static const char *items_short[] = {
	"Linux", "Android", "Recovery", "Fastboot", "USB mass storage",
	"U-Boot console", "Reset", "Exit",
};
#define N_ITEMS ((int)(sizeof(items) / sizeof(items[0])))

static void fb_fill(int x, int y, int w, int h, uint32_t c)
{
	int i, j;

	if (x < 0) {
		w += x;
		x = 0;
	}
	if (y < 0) {
		h += y;
		y = 0;
	}
	if (x + w > W)
		w = W - x;
	if (y + h > H)
		h = H - y;
	if (w <= 0 || h <= 0)
		return;

	for (j = 0; j < h; j++) {
		uint32_t *p = fb + (size_t)(y + j) * W + x;

		for (i = 0; i < w; i++)
			p[i] = c;
	}
}

static int fb_text_width(int s, const char *str)
{
	return (int)strlen(str) * FONT_W * s;
}

static void fb_text(int x, int y, int s, uint32_t fg, uint32_t bg,
		    const char *str)
{
	for (; *str; str++, x += FONT_W * s) {
		unsigned char c = (unsigned char)*str;
		const unsigned char *g = video_fontdata_16x32 +
			(size_t)c * FONT_CHAR_PIXELS;
		int gx, gy, sx, sy;

		for (gy = 0; gy < 32; gy++) {
			unsigned int bits = (unsigned int)g[gy * 2] << 8 |
					    g[gy * 2 + 1];

			for (gx = 0; gx < 16; gx++) {
				uint32_t col = (bits >> (15 - gx)) & 1 ? fg : bg;

				for (sy = 0; sy < s; sy++) {
					uint32_t *p = fb +
						(size_t)(y + gy * s + sy) * W +
						x + gx * s;

					for (sx = 0; sx < s; sx++)
						p[sx] = col;
				}
			}
		}
	}
}

static void fb_text_center(int y, int s, uint32_t fg, uint32_t bg,
			   const char *str)
{
	fb_text((W - fb_text_width(s, str)) / 2, y, s, fg, bg, str);
}

/* Item block geometry, computed from the label set (like titan2's layout()):
 * the labels are centred as a block, and the selection bar is the block's
 * width rather than the whole screen, because this panel is 2160 px wide. */
static int item_scale = 1;	/* glyph scale: 1 = 32 px rows, 2 = 64 px */
static int bar_full;		/* 1 = titan2-style full-width selection bar */
static int item_h, box_x, box_w, items_y0;

static void layout_items(void)
{
	int area_h = STATUS_Y - 24 - ITEMS_Y;
	int maxw = 0;
	int i;

	item_h = 32 * item_scale + 2 * ITEM_PAD_V;
	for (i = 0; i < N_ITEMS; i++) {
		int tw = fb_text_width(item_scale, items[i]);

		if (tw > maxw)
			maxw = tw;
	}
	box_w = bar_full ? W - 2 * SEL_X : maxw + 2 * ITEM_PAD_X;
	if (box_w > W - 2 * SEL_X)
		box_w = W - 2 * SEL_X;
	box_x = (W - box_w) / 2;
	items_y0 = ITEMS_Y + (area_h - N_ITEMS * item_h) / 2;
	if (items_y0 < ITEMS_Y)
		items_y0 = ITEMS_Y;
}

static void draw_item(int i, int sel)
{
	int y = items_y0 + i * item_h;
	uint32_t bg = sel ? COL_SEL_BG : COL_BG;
	uint32_t fg = sel ? COL_SEL_FG : COL_FG;

	/* Always repaint the whole row (parity with menu_ui.c: a partial
	 * redraw would leave the old selection bar around the glyphs). */
	fb_fill(box_x, y, box_w, item_h, bg);
	fb_text_center(y + (item_h - 32 * item_scale) / 2, item_scale, fg, bg,
		       items[i]);
}

static void draw_status(const char *s, uint32_t col)
{
	fb_fill(0, STATUS_Y, W, BAR_Y + BAR_H - STATUS_Y, COL_BG);
	if (s)
		fb_text_center(STATUS_Y, STATUS_SCALE, col, COL_BG, s);
}

static void draw_bar(uint64_t left_us, uint64_t total_us)
{
	int w = (int)((uint64_t)BAR_W * left_us / total_us);

	fb_fill(BAR_X, BAR_Y, w, BAR_H, COL_SEL_BG);
	fb_fill(BAR_X + w, BAR_Y, BAR_W - w, BAR_H, COL_BAR_BG);
}

static void countdown_text(char *buf, size_t len, const char *name,
			   uint64_t left_us)
{
	unsigned int s = (unsigned int)((left_us + 999999) / 1000000);

	snprintf(buf, len, "Booting %s in %u s", name, s);
}

static void draw_menu(int sel, int countdown, uint64_t left_us,
		      uint64_t total_us)
{
	char buf[128];
	int i;

	fb_fill(0, 0, W, H, COL_BG);
	fb_text_center(TITLE_Y, TITLE_SCALE, COL_TITLE, COL_BG, menu_title);
	fb_text_center(SUB_Y, SUB_SCALE, COL_DIM, COL_BG, sub_title);
	layout_items();
	for (i = 0; i < N_ITEMS; i++)
		draw_item(i, i == sel);

	if (countdown) {
		countdown_text(buf, sizeof(buf), items_short[sel], left_us);
		draw_status(buf, COL_FG);
		draw_bar(left_us, total_us);
	} else {
		draw_status(NULL, COL_FG);
	}

	fb_text_center(HINT_Y, HINT_SCALE, COL_DIM, COL_BG,
		       "Up/Down: choose    Enter: start");
	fb_text(W - 40 - (int)strlen(menu_sign) * 16, HINT_Y, HINT_SCALE,
		COL_DIM, COL_BG, menu_sign);
}

static void write_ppm(const char *path)
{
	FILE *f = fopen(path, "wb");
	static unsigned char row[W * 3];
	int x, y;

	if (!f) {
		perror(path);
		exit(1);
	}
	fprintf(f, "P6\n%d %d\n255\n", W, H);
	for (y = 0; y < H; y++) {
		for (x = 0; x < W; x++) {
			uint32_t c = fb[(size_t)y * W + x];

			row[x * 3 + 0] = (c >> 16) & 0xff;
			row[x * 3 + 1] = (c >> 8) & 0xff;
			row[x * 3 + 2] = c & 0xff;
		}
		fwrite(row, 1, sizeof(row), f);
	}
	fclose(f);
}

static void usage(const char *argv0)
{
	fprintf(stderr,
		"usage: %s [--out DIR] [--scale 1|2] [--full] [--tag NAME]\n"
		"  --scale N  item glyph scale (default 1 = 32 px rows)\n"
		"  --full     full-width selection bar (titan2 style)\n"
		"  --tag NAME write DIR/menu-NAME-{default,second,idle}.ppm\n"
		"  (default tag: menu, i.e. DIR/menu-default.ppm ...)\n",
		argv0);
}

int main(int argc, char **argv)
{
	const char *out = ".";
	const char *tag = "menu";
	char path[4096];
	int i;

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--out") && i + 1 < argc) {
			out = argv[++i];
		} else if (!strcmp(argv[i], "--scale") && i + 1 < argc) {
			item_scale = atoi(argv[++i]);
			if (item_scale < 1 || item_scale > 3)
				item_scale = 1;
		} else if (!strcmp(argv[i], "--full")) {
			bar_full = 1;
		} else if (!strcmp(argv[i], "--tag") && i + 1 < argc) {
			tag = argv[++i];
		} else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			usage(argv[0]);
			return 0;
		} else {
			usage(argv[0]);
			return 1;
		}
	}

	/* default: first entry selected, full 3 s countdown */
	draw_menu(0, 1, 3000000, 3000000);
	snprintf(path, sizeof(path), "%s/%s-default.ppm", out, tag);
	write_ppm(path);

	/* second entry (Android) selected, 2 s left */
	draw_menu(1, 1, 2000000, 3000000);
	snprintf(path, sizeof(path), "%s/%s-second.ppm", out, tag);
	write_ppm(path);

	/* Recovery selected and a key was pressed: countdown stopped */
	draw_menu(2, 0, 0, 0);
	snprintf(path, sizeof(path), "%s/%s-idle.ppm", out, tag);
	write_ppm(path);

	printf("wrote %s/%s-{default,second,idle}.ppm (%dx%d, scale %d%s)\n",
	       out, tag, W, H, item_scale, bar_full ? ", full bar" : "");
	return 0;
}
