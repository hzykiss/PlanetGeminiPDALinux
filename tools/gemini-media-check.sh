#!/bin/bash
# Gemini PDA (MT6797) hardware video codec check.
#
# Run this ON the device (or over ssh).  It reports which codecs have a V4L2
# hardware codec, which only decode in software, and how fast the JPEG block
# is compared with libjpeg-turbo.
#
#   ssh root@<device> 'bash -s' < tools/gemini-media-check.sh
#
# Requires: ffmpeg, gst-launch-1.0 with gst-plugins-{good,bad}, v4l-utils.
# package list: pacman -S --needed ffmpeg gst-plugins-good gst-plugins-bad v4l-utils

set -u
TMP=$(mktemp -d /tmp/media-check.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

line() { printf '%s\n' "------------------------------------------------------------"; }

echo "kernel: $(uname -r) $(dmesg 2>/dev/null | grep -m1 -o '#[0-9]* SMP' || true)"
line

echo "V4L2 devices:"
for d in /sys/class/video4linux/*; do
	[ -e "$d" ] || continue
	name=$(cat "$d/name" 2>/dev/null)
	drv=$(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null)
	printf '  /dev/%-8s %-14s driver=%s\n' "$(basename "$d")" "$name" "${drv:-none}"
done
line

echo "Video codecs (720p30, 3 s clip):"
printf '  %-12s %-22s %s\n' "codec" "software decode" "hardware decode"
for spec in "h264:h264" "hevc:hevc" "vp9:vp9" "vp8:vp8" "mpeg2:mpeg2video" "mpeg4:mpeg4"; do
	codec=${spec%%:*}
	enc=${spec##*:}
	src="$TMP/$codec.mp4"
	[ "$codec" = vp8 ] && src="$TMP/$codec.webm"
	ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1280x720:rate=30 \
		-t 3 -c:v "$enc" -b:v 2M -y "$src" 2>/dev/null || { printf '  %-12s %-22s %s\n' "$codec" "encode failed" "-"; continue; }
	sw=$(ffmpeg -hide_banner -nostats -i "$src" -f null - 2>&1 | grep -o 'speed=[0-9.]*x' | tail -1)
	sw=${sw:-n/a}
	case $codec in
		h264) w=h264_v4l2m2m ;; hevc) w=hevc_v4l2m2m ;; vp8) w=vp8_v4l2m2m ;;
		mpeg2) w=mpeg2_v4l2m2m ;; mpeg4) w=mpeg4_v4l2m2m ;; vp9) w="" ;;
	esac
	if [ -z "$w" ]; then
		hw="no v4l2m2m wrapper"
	elif ! ffmpeg -hide_banner -decoders 2>/dev/null | grep -q " $w "; then
		hw="no wrapper in this ffmpeg"
	else
		out=$(ffmpeg -hide_banner -loglevel error -c:v "$w" -i "$src" -f null - 2>&1 | head -1)
		if [ -z "$out" ]; then hw="WORKS"; else hw="no device ($(echo "$out" | cut -c1-46))"; fi
	fi
	printf '  %-12s %-22s %s\n' "$codec" "$sw" "$hw"
done
line

echo "MJPEG / JPEG (the only block that is actually accelerated):"
[ -x "$(command -v gst-launch-1.0)" ] || { echo "  gstreamer not installed"; exit 0; }
for size in 1920x1080 3840x2160; do
	ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc2=size=$size" \
		-frames:v 1 -y "$TMP/f.jpg" 2>/dev/null || continue
	N=30
	bench() { # $1 = decoder element
		t0=$(date +%s%N)
		timeout 200 gst-launch-1.0 -q multifilesrc location="$TMP/f.jpg" loop=1 \
			num-buffers=$N ! jpegparse ! "$1" ! fakesink num-buffers=$N >/dev/null 2>&1
		rc=$?
		t1=$(date +%s%N)
		awk -v n=$N -v ms=$(( (t1-t0)/1000000 )) -v rc=$rc \
			-v d="$1" -v s="$size" \
			'BEGIN{printf "  %-10s %-12s rc=%d %6d ms  %5.1f fps\n", s, d, rc, ms, n*1000/(ms>0?ms:1)}'
	}
	bench v4l2jpegdec
	bench jpegdec
done
line
echo "JPEG encode (1920x1080 YUY2, 20 frames):"
for e in v4l2jpegenc jpegenc; do
	t0=$(date +%s%N)
	timeout 120 gst-launch-1.0 -q videotestsrc num-buffers=20 ! \
		video/x-raw,format=YUY2,width=1920,height=1080 ! "$e" ! fakesink num-buffers=20 >/dev/null 2>&1
	t1=$(date +%s%N)
	printf '  %-12s %6d ms\n' "$e" $(( (t1-t0)/1000000 ))
done
