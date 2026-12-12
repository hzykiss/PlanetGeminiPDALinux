# SPDX-License-Identifier: GPL-2.0-or-later
# Host-side preview of the Gemini graphical boot menu.

CFLAGS	?= -O2 -Wall -Wextra
CONVERT	?= $(shell command -v magick >/dev/null 2>&1 && echo magick || echo convert)

all: menu-preview

menu-preview: menu-preview.c video_font_ter16x32.h video_font_data.h
	$(CC) $(CFLAGS) -I. -o $@ menu-preview.c

preview: menu-preview
	mkdir -p out
	./menu-preview --out out
	for f in out/*.ppm; do $(CONVERT) "$$f" "$${f%.ppm}.png"; done

clean:
	rm -rf menu-preview out

.PHONY: all preview clean
