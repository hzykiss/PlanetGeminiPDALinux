#!/bin/bash
# GFNS/DSP start sequence over /dev/gnss0 (STP task 2)
exec 3<>/dev/gnss0 || { echo "open failed"; exit 1; }
Z='\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'
CFG='\x01\x00\x00\x02\x00\x64\x00\x00\xff\xd0\x07\x80\xba\x8c\x01\x00\xc2\x01\x00\xe8\x03\x00\x00\x00\xf0\x00\x00\x80\x97\x67\xff\xff\x02'"$Z"
# UTC: year-1900, month-1, day, hour, min, sec, then zeros
read Y M D h m s < <(date -u '+%Y %m %d %H %M %S')
u(){ printf '\\x%02x' $(( $1 & 255 )); }
UTC="$(u $((Y-1900)))$(u $((10#$M-1)))$(u $((10#$D)))$(u $((10#$h)))$(u $((10#$m)))$(u $((10#$s)))"'\x00\x00\x00\x00\x00\x00'
frame(){ # type, payload-escapes, payload-len
  local t=$1 p=$2 n=$3
  local lh=$(( n >> 8 )) ll=$(( n & 255 ))
  local cs=$(( (0 + t + lh + ll) & 255 ))
  printf '%b' "\xa5\x00$(printf '\\x%02x' $t)$(printf '\\x%02x' $lh)$(printf '\\x%02x' $ll)$(printf '\\x%02x' $cs)$p\xa3" >&3
}
drain(){ timeout 0.8 head -c 256 <&3 2>/dev/null | od -An -tx1 | tr -s ' '; }
W(){ printf '%s -> ' "$1"; frame $2 "$3" $4; echo "sent"; }
W "MNL_INIT(0x13)" 0x13 "" 0
drain
W "MNL_INIT_CFG(0x14/49)" 0x14 "$CFG" 49
drain
W "DEL_NV(0x44/4)" 0x44 '\x00\x00\x00\x00' 4
drain
W "UTC(0x83/12)" 0x83 "$UTC" 12
drain
W "START(0x40)" 0x40 "" 0
echo "=== listening 12 s:"
timeout 12 od -An -tx1 -w32 <&3 | head -40
exec 3<&-
