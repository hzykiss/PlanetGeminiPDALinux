#!/bin/bash
# 61-nextkde-bake.sh — 在主机上交叉编译 NextKDE（aarch64），产物直接装进 rootfs。
#
# 为什么在主机编：rootfs 本身就是完整的 aarch64 用户态，Qt6/KF6/KWin 的头文件和
# 库都在里面，所以 clang 可以 `--target=aarch64-linux-gnu --sysroot=<rootfs>`
# 直接交叉编译，链接用 lld（主机的 GNU ld 不支持 aarch64）。实测 8 核主机上整份
# NextKDE（kos-platform + KWin 效果 + glass 效果 + kos-settings + Go 服务）约
# 5 分钟编完；同样的活儿在 qemu arm64 容器里要 30–60 分钟。设备侧因此零编译、
# 不需要联网、镜像里也不带 gcc/go/cmake（p29 只有 6 GB）。
#
# 用法（先做好 DESKTOP=nextkde 的 rootfs）：
#   make rootfs-nextkde       # 装运行环境（kwin/plasma/quickshell/…）
#   make nextkde-bake         # 交叉编译 + 装进 out-gemini/rootfs + 重打镜像
#   make arch-x25-spflash-nextkde   # 打包成刷机 zip
#
# 每次编的都是**最新的发布版本**：默认用 GitHub 上最新的 release tag（拿不到就退到
# 版本号最大的 tag，再不行用默认分支），不钉具体提交。要临时固定就设 NEXTKDE_REF。
#
# 环境变量：NEXTKDE_REF（默认 latest = 最新 release tag）、NEXTKDE_REPO、NEXTKDE_CACHE、
#           NEXTKDE_BUILD_TYPE（默认 MinSizeRel）、NEXTKDE_JOBS（默认 nproc）、
#           NEXTKDE_REPACK=0（只装进 rootfs，不重打 ext4 镜像/tar）、
#           ALARM_MIRROR（缓存里缺包时从哪里下载）
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR=${OUT_DIR:-$PROJECT_ROOT/out-gemini}
ROOT=${ROOT:-$OUT_DIR/rootfs}
REF=${NEXTKDE_REF:-latest}   # latest = 自动解析成最新 release tag
REPO=${NEXTKDE_REPO:-https://github.com/NextKde/NextKde.git}
CACHE=${NEXTKDE_CACHE:-$OUT_DIR/cache/NextKde}
BUILD_TYPE=${NEXTKDE_BUILD_TYPE:-MinSizeRel}
JOBS=${NEXTKDE_JOBS:-$(nproc)}
BUILD="$CACHE/.build/kosctl"
SHIM="$OUT_DIR/nextkde-shim"
TOOLCHAIN="$OUT_DIR/aarch64-toolchain.cmake"
# 只在编译期需要、镜像里故意不装的东西（gcc 的 crt/libgcc/头文件、ECM、Vulkan 头）
STASH="$OUT_DIR/cache/aarch64-build-stash"
PKG_CACHE="$OUT_DIR/cache/pacman-pkg"
DESKTOP_USER=${NEXTKDE_USER:-gemini}
ALARM_MIRROR=${ALARM_MIRROR:-https://ca.us.mirror.archlinuxarm.org}

abspath() {
	case "$1" in
	/*) printf '%s\n' "$1" ;;
	*) printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")" ;;
	esac
}
OUT_DIR=$(abspath "$OUT_DIR")
ROOT=$(abspath "$ROOT")
CACHE=$(abspath "$CACHE")

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m!!!\033[0m %s\n' "$*" >&2; exit 1; }
# 这台机器的 sudo 时间戳是按父进程记的，换个进程树就要重新认证；所以非交互
# 运行开始时把口令放环境里，用 SUDO_ASKPASS 提供（交互运行时就让 sudo 自己问）。
sudo_() {
	if [ -n "${SUDO_ASKPASS:-}" ]; then sudo -A "$@"; else sudo "$@"; fi
}

[ -d "$ROOT/etc" ] || die "$ROOT 不存在；先跑 make rootfs-nextkde"
[ -x "$ROOT/usr/bin/quickshell" ] || die "rootfs 里没有 quickshell；DESKTOP 是不是没设成 nextkde？"

# 目标用户的 uid/gid 从 rootfs 自己的 /etc/passwd 里取（Arch 的 gemini 是 1001）
read -r TARGET_UID TARGET_GID < <(awk -F: -v u="$DESKTOP_USER" '$1 == u {print $3, $4; exit}' "$ROOT/etc/passwd")
[ -n "${TARGET_UID:-}" ] || die "$ROOT/etc/passwd 里没有用户 $DESKTOP_USER"

# --- 1. 主机工具 ---------------------------------------------------------------
log "检查主机工具链"
missing=()
for t in git clang clang++ ld.lld cmake ninja go patchelf python3 mke2fs zstd sha256sum; do
	command -v "$t" >/dev/null 2>&1 || missing+=("$t")
done
if [ ${#missing[@]} -gt 0 ]; then
	die "缺主机工具：${missing[*]}
  sudo pacman -S --needed clang lld cmake ninja go patchelf python e2fsprogs zstd"
fi

# 装 KWin 插件要写 rootfs 的 /usr（root 属主），先拿到 sudo 凭证，
# 后面 shim 里的 sudo 就不会在编译中途停下来问密码。
log "需要 sudo 权限：把 KWin 插件/装饰写进 $ROOT/usr"
# 交互运行时让 sudo 自己问；非交互时（口令从 stdin 管道进来）把它记下来，
# 后面 shim 里的 sudo 用 askpass 取 —— 这台机器的 sudo 时间戳是按父进程算的，
# 换了进程就得重新认证，不能让编译在中途停下来问密码。
if [ -t 0 ]; then
	sudo -v || die "拿不到 sudo 权限"
else
	IFS= read -r KOS_SUDO_PASSWORD || true
	[ -n "${KOS_SUDO_PASSWORD:-}" ] || die "从 stdin 没读到 sudo 口令"
	export KOS_SUDO_PASSWORD
	printf '%s\n' "$KOS_SUDO_PASSWORD" | sudo -S -v || die "拿不到 sudo 权限"
	askpass=$(mktemp)
	printf '#!/bin/sh\nprintf "%%s\\n" "$KOS_SUDO_PASSWORD"\n' > "$askpass"
	chmod +x "$askpass"
	export SUDO_ASKPASS="$askpass"
fi

# sudo 的时间戳默认 15 分钟就过期，而编译可能更久；后台每 4 分钟续一次。
# 非交互时用 askpass 续（票按父进程算，-n 在这里永远拿不到），续不上就退出。
if [ -n "${SUDO_ASKPASS:-}" ]; then
	( while sleep 240; do sudo -A -v >/dev/null 2>&1 || exit 0; done ) &
	SUDO_KEEPER=$!
	trap 'kill "$SUDO_KEEPER" 2>/dev/null || true; rm -f "$SUDO_ASKPASS"' EXIT
fi

# rootfs 里 /home/$DESKTOP_USER 在镜像里属目标用户，这里临时改成当前用户以便写入
if [ "$(stat -c %u "$ROOT/home/$DESKTOP_USER")" != "$(id -u)" ]; then
	log "把 $ROOT/home/$DESKTOP_USER 临时改成 $(id -un) 以便写入"
	sudo_ chown -R "$(id -u):$(id -g)" "$ROOT/home/$DESKTOP_USER"
fi

# --- 2. 编译期专用依赖（不进镜像）----------------------------------------------
# 镜像里没有 gcc / extra-cmake-modules / vulkan-headers（省 ~1.5 GB），但交叉编译
# 需要它们提供的三样东西：
#   usr/include/c++/<ver>  + crt*.o + libgcc*.a   gcc 包：libstdc++ 头文件、启动代码、
#                                                 编译器内置函数（clang 也要 crt*.o）
#   usr/share/ECM/cmake                           extra-cmake-modules（纯 CMake 模块）
#   usr/include/vulkan                            vulkan-headers（KWin 插件的可选后端）
# 这些包构建容器都下载过，就在 out-gemini/cache/pacman-pkg 里；这里把它们解到
# $STASH，通过工具链文件里的 CMAKE_PREFIX_PATH / -isystem 暴露给编译器。
find_cached_pkg() {  # $1: 包名前缀（例如 gcc / extra-cmake-modules）
	ls -1 "$PKG_CACHE/$1"-[0-9]*.pkg.tar.* 2>/dev/null | head -1 || true
}

download_pkg() {  # $1: 包名前缀 → 打印下载到的路径
	local name=$1 listing url
	listing=$(curl -fsSL "$ALARM_MIRROR/extra/os/aarch64/" || true)
	url=$(printf '%s' "$listing" \
		| grep -oE "$name-[0-9][^\"<>]*\\.pkg\\.tar\\.[a-z]+" | sort -u | tail -1)
	[ -n "$url" ] || die "缓存里没有 $name，从 $ALARM_MIRROR 也没找到"
	log "下载 $url"
	mkdir -p "$OUT_DIR/cache"
	curl -fL --retry 3 -o "$OUT_DIR/cache/$url" "$ALARM_MIRROR/extra/os/aarch64/$url"
	printf '%s\n' "$OUT_DIR/cache/$url"
}

stash_pkg() {  # $1: 包名前缀  $2...: 要留的路径（bsdtar 模式）
	local name=$1
	shift
	local pkg tmp
	pkg=$(find_cached_pkg "$name")
	[ -n "$pkg" ] || pkg=$(download_pkg "$name")
	tmp=$(mktemp -d)
	bsdtar -xf "$pkg" -C "$tmp" "$@"
	printf '%s\n' "$tmp"
}

prepare_stash() {
	local want=(
		"usr/include/c++"
		"usr/lib/gcc"
		"usr/share/ECM"
		"usr/include/vulkan"
		"usr/include/vk_video"
	)
	local have=1 p
	for p in "${want[@]}"; do
		[ -e "$STASH/$p" ] || have=0
	done
	if [ "$have" = 1 ]; then
		GCC_VER=$(ls "$STASH/usr/include/c++" | head -1)
		return 0
	fi

	log "准备编译期依赖到 $STASH（gcc 运行时 / ECM / Vulkan 头）"
	rm -rf "$STASH"
	mkdir -p "$STASH"
	local tmp
	tmp=$(stash_pkg gcc 'usr/include/c++*' 'usr/lib/gcc/*')
	cp -a "$tmp/usr/include/c++" "$STASH/usr/include/" 2>/dev/null || {
		mkdir -p "$STASH/usr/include"
		cp -a "$tmp/usr/include/c++" "$STASH/usr/include/"
	}
	install -d "$STASH/usr/lib"
	find "$tmp/usr/lib/gcc" -type f \( -name 'crt*.o' -o -name 'libgcc*.a' \) \
		-exec cp -t "$STASH/usr/lib" {} +
	rm -rf "$tmp"

	tmp=$(stash_pkg extra-cmake-modules 'usr/share/ECM/*')
	install -d "$STASH/usr/share"
	cp -a "$tmp/usr/share/ECM" "$STASH/usr/share/"
	rm -rf "$tmp"

	tmp=$(stash_pkg vulkan-headers 'usr/include/vulkan*' 'usr/include/vk_video*' 'usr/share/vulkan/*')
	install -d "$STASH/usr/include"
	cp -a "$tmp/usr/include/." "$STASH/usr/include/" 2>/dev/null || true
	[ -d "$tmp/usr/share/vulkan" ] && {
		install -d "$STASH/usr/share"
		cp -a "$tmp/usr/share/vulkan" "$STASH/usr/share/"
	}
	rm -rf "$tmp"

	GCC_VER=$(ls "$STASH/usr/include/c++" | head -1)
	[ -f "$STASH/usr/lib/libgcc.a" ] && [ -f "$STASH/usr/share/ECM/cmake/ECMConfig.cmake" ] \
		|| die "编译期依赖准备失败（$STASH）"
}
prepare_stash
log "gcc 运行时版本：$GCC_VER；ECM：$STASH/usr/share/ECM/cmake"

# --- 3. 源码 -------------------------------------------------------------------
mkdir -p "$(dirname "$CACHE")"

# 上游只发源码 tag（没有 aarch64 二进制发布包），所以"最新发布版本"= 最新 release tag。
slug=$(printf '%s' "$REPO" | sed -E 's|.*github\.com[:/]||; s|\.git$||')
if [ "$REF" = latest ] || [ "$REF" = release ]; then
	# 先问 GitHub API（最准），被限流/断网就退到 ls-remote 里版本号最大的 tag
	# 注意 set -o pipefail：API 限流/断网时 curl 会返回非 0，必须 || true，
	# 否则整个脚本会在这里退出
	REF=$(timeout 25 curl -fsSL "https://api.github.com/repos/$slug/releases/latest" 2>/dev/null \
		| sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1 || true)
	if [ -z "$REF" ]; then
		REF=$(timeout 60 git ls-remote --tags --refs "$REPO" 2>/dev/null \
			| sed 's|.*refs/tags/||' | grep -E '^v?[0-9]' | sort -V | tail -1 || true)
	fi
	[ -n "$REF" ] || { REF=HEAD; warn "查不到最新 release tag，改用默认分支 HEAD"; }
fi
log "NextKDE 源码：$REPO @ $REF"

if [ ! -d "$CACHE/.git" ]; then
	log "克隆 $CACHE"
	for i in 1 2 3; do
		rm -rf "$CACHE"
		if [ "$REF" = HEAD ]; then
			git clone --depth 1 -q "$REPO" "$CACHE" && break
		else
			git clone --depth 1 -q --branch "$REF" "$REPO" "$CACHE" && break
		fi
		warn "clone 失败（第 $i 次），重试…"
		sleep 5
	done
	[ -d "$CACHE/.git" ] || die "克隆 NextKDE 源码失败"
else
	# 换版本时连同上次打的 kosctl 补丁一起丢掉（reset --hard），.build 等未跟踪文件保留
	for i in 1 2 3; do
		git -C "$CACHE" fetch --depth 1 -q origin "$REF" \
			&& git -C "$CACHE" reset --hard -q FETCH_HEAD && break
		warn "更新到 $REF 失败（第 $i 次），重试…"
		sleep 5
	done
	git -C "$CACHE" rev-parse --verify -q FETCH_HEAD >/dev/null || warn "更新失败，沿用现有工作区"
	# reset --hard FETCH_HEAD 会留下 detached HEAD，tools/source-release.py 这类脚本
	# 会往日志里刷“致命错误：HEAD 没有指向一个分支”；指到本地分支上就没这噪音
	git -C "$CACHE" checkout -q -B nextkde-build 2>/dev/null || true
fi
SRC_REV=$(git -C "$CACHE" rev-parse --short HEAD 2>/dev/null || echo unknown)
log "源码版本：$REF ($SRC_REV)"

# kosctl 的 cmake 调用不带 CMAKE_TOOLCHAIN_FILE，交叉编译必须补上；另外它安装完会
# 用 kos-settings 同步 GTK 窗口按钮并写默认装饰，那一步在 aarch64 二进制里会
# QProcess::start（qemu-user 下 fork 直接 EINVAL），所以这里跳过、交给设备首次开机。
log "给 kosctl 打交叉编译补丁"
# 每次都以 git 里的上游原文为准重新打补丁（先丢掉上一次的改动），
# 这样不依赖任何"打过没有"的标记，也不会叠两层。
# 上游补丁：patches/nextkde/*.patch 打在工作区上（reset --hard 之后所以每次都要重打）。
# 目前只有一个——把 KWin 侧 window-bridge 的 50 ms 空轮询改成"入队时唤醒"，
# 实测 kos-platform 空闲 CPU 3.9% -> 2.3%、TakeCommand 20/s -> 2/s，命令延迟仍 ~50 ms。
if [ -d "$PROJECT_ROOT/patches/nextkde" ]; then
	for _p in "$PROJECT_ROOT"/patches/nextkde/*.patch; do
		[ -f "$_p" ] || continue
		if git -C "$CACHE" apply --check "$_p" 2>/dev/null; then
			git -C "$CACHE" apply "$_p"
			log "已打上游补丁：$(basename "$_p")"
		elif git -C "$CACHE" apply --reverse --check "$_p" 2>/dev/null; then
			log "上游补丁已存在，跳过：$(basename "$_p")"
		else
			die "上游补丁打不上：$(basename "$_p")（上游改了 window-bridge.js / KWinBridge.cpp？）"
		fi
	done
fi

git -C "$CACHE" checkout -- tools/kosctl 2>/dev/null || true
python3 - "$CACHE/tools/kosctl" <<'PY'
import io, sys

path = sys.argv[1]
src = io.open(path, encoding="utf-8").read()

TOOLCHAIN_ARGS = (
    '        ${KOS_TOOLCHAIN_FILE:+-DCMAKE_TOOLCHAIN_FILE="$KOS_TOOLCHAIN_FILE"} \\\n'
    '        ${KOS_TOOLCHAIN_FILE:+-DQT_HOST_PATH="${KOS_HOST_QT_PATH:-/usr}"} \\\n'
)


def sub(old, new):
    """把 old 换成 new；上下文对不上就报错（说明上游改了结构）。"""
    global src
    if old not in src:
        sys.exit("kosctl 的补丁上下文对不上（%r）；上游是不是改了？看 scripts/61-nextkde-bake.sh"
                 % old.splitlines()[0][:60])
    src = src.replace(old, new, 1)


# 1. 主工程的 configure
sub(
    '        -DBUILD_TESTING=OFF\n',
    '        -DBUILD_TESTING=OFF \\\n' + TOOLCHAIN_ARGS +
    '        # KOS-TOOLCHAIN-PATCH-MAIN\n',
)

# 2. glass-effect 子工程是另一个 configure 调用点，同样要带工具链
sub(
    '        -DGLASS_X11=OFF\n',
    '        -DGLASS_X11=OFF \\\n' + TOOLCHAIN_ARGS +
    '        # KOS-TOOLCHAIN-PATCH-GLASS\n',
)

# 3. 安装收尾跳过 kos-settings：它用 QProcess 拉 python 同步 GTK 按钮，
#    aarch64 二进制在 qemu-user 下 fork 直接 EINVAL。放到设备首次开机做。
sub(
    '    if [[ -x "$prefix/bin/kos-settings" ]]; then\n'
    '        "$prefix/bin/kos-settings" --install-window-defaults\n'
    '    else',
    '    if [[ "${KOS_SKIP_WINDOW_DEFAULTS:-0}" == 1 ]]; then\n'
    '        printf \'Install window defaults is deferred: run kos-settings --install-window-defaults on the target.\\n\'\n'
    '    elif [[ -x "$prefix/bin/kos-settings" ]]; then\n'
    '        "$prefix/bin/kos-settings" --install-window-defaults\n'
    '    else',
)

io.open(path, "w", encoding="utf-8").write(src)
print("已打补丁")
PY

# --- 4. 交叉编译工具链文件 ------------------------------------------------------
log "写工具链文件 $TOOLCHAIN"
INCLUDES="-isystem $STASH/usr/include/c++/$GCC_VER -isystem $STASH/usr/include/c++/$GCC_VER/aarch64-unknown-linux-gnu -isystem $STASH/usr/include/c++/$GCC_VER/backward -isystem $STASH/usr/include"
cat > "$TOOLCHAIN" <<EOF
# 由 scripts/61-nextkde-bake.sh 生成，不要手改（每次 bake 都会重写）。
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER clang)
set(CMAKE_CXX_COMPILER clang++)
set(CMAKE_C_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_CXX_COMPILER_TARGET aarch64-linux-gnu)
set(CMAKE_SYSROOT $ROOT)
set(CMAKE_FIND_ROOT_PATH \${CMAKE_SYSROOT})
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
# 主机的 GNU ld 只支持 x86，交叉链接必须用 lld；crt*.o / libgcc.a 在 stash 里。
# --sysroot 必须显式写进链接标志：CMake 只把它塞进编译命令，链接时 clang 不会自己
# 补上，于是从零开始的一次 configure 会在编译器自检阶段失败（-lc/-lstdc++ 找不到），
# 而增量构建因为沿用缓存里的旧参数看不出这个问题。
set(KOS_LINK_FLAGS "--sysroot=$ROOT -fuse-ld=lld -B$STASH/usr/lib -L$STASH/usr/lib -L$ROOT/usr/lib")
set(CMAKE_EXE_LINKER_FLAGS_INIT "\${KOS_LINK_FLAGS}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "\${KOS_LINK_FLAGS}")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "\${KOS_LINK_FLAGS}")
# 镜像里没有 gcc：libstdc++ 头文件、Vulkan 头文件都从 stash 里取
set(CMAKE_C_FLAGS_INIT "$INCLUDES")
set(CMAKE_CXX_FLAGS_INIT "$INCLUDES")
# ECM / Vulkan 的 CMake 包在 stash 里（镜像里没有 extra-cmake-modules / vulkan-headers）
list(APPEND CMAKE_PREFIX_PATH "$STASH/usr")
set(ECM_DIR "$STASH/usr/share/ECM/cmake" CACHE PATH "")
# Vulkan 头在 stash、加载器库在 sysroot：直接告诉 FindVulkan，不然它只会在
# sysroot 里找头文件（FIND_ROOT_PATH_MODE_INCLUDE=ONLY），找不到就硬报错。
set(Vulkan_INCLUDE_DIR "$STASH/usr/include" CACHE PATH "")
set(Vulkan_LIBRARY "$ROOT/usr/lib/libvulkan.so" CACHE FILEPATH "")
set(ENV{PKG_CONFIG_SYSROOT_DIR} \${CMAKE_SYSROOT})
set(ENV{PKG_CONFIG_LIBDIR} "\${CMAKE_SYSROOT}/usr/lib/pkgconfig:\${CMAKE_SYSROOT}/usr/share/pkgconfig:$STASH/usr/lib/pkgconfig")
EOF

# 工具链一改（换 rootfs、换 flag），CMakeCache 里的 flag 不会跟着更新，
# 只能从头编（约 5 分钟）；用内容哈希记住上次用的是哪份工具链。
new=$(sha256sum "$TOOLCHAIN" | cut -d' ' -f1)
if [ -f "$BUILD/CMakeCache.txt" ] && [ "$(cat "$BUILD/.toolchain.sha256" 2>/dev/null)" != "$new" ]; then
	log "工具链变了，清掉旧的构建目录"
	rm -rf "$BUILD"
fi
mkdir -p "$BUILD"
printf '%s\n' "$new" > "$BUILD/.toolchain.sha256"

# --- 5. 交叉编译时的 shim -------------------------------------------------------
# kosctl 假定自己跑在目标机上：它要 sudo 装 /usr、用 pacman 查依赖、在 PATH 里
# 找 quickshell / qdbus6。这里用最小的替身把它们导到正确的地方。
log "准备交叉编译 shim：$SHIM"
rm -rf "$SHIM"
mkdir -p "$SHIM"

# sudo：把 /usr 的参数重定向进 rootfs，再走真 sudo（rootfs 的 /usr 是 root 属主）
cat > "$SHIM/sudo" <<EOF
#!/bin/bash
# 交叉编译专用 sudo：把目标是 /usr 的安装命令重定向进镜像 rootfs。
# 必须用绝对路径 /usr/bin/sudo，否则 PATH 里的本脚本会递归调用自己。
ROOT=$ROOT
out=()
for a in "\$@"; do
	case "\$a" in
	/usr | /usr/*) out+=("\$ROOT\$a") ;;
	*) out+=("\$a") ;;
	esac
done
if [ -n "\${KOS_SUDO_PASSWORD:-}" ]; then
	export SUDO_ASKPASS=$SHIM/askpass
	exec /usr/bin/sudo -A "\${out[@]}"
fi
exec /usr/bin/sudo "\${out[@]}"
EOF

# 非交互时给 shim 的 sudo 提供口令（SUDO_ASKPASS 指向这个脚本）
cat > "$SHIM/askpass" <<'EOF'
#!/bin/sh
printf '%s\n' "${KOS_SUDO_PASSWORD:?no password in environment}"
EOF

# pacman -Q：镜像里的包主机上没有，一律报"已安装"（不然 kosctl 会去装东西）
cat > "$SHIM/pacman" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-Q" ] || [ "${1:-}" = "-Qq" ]; then
	for p in "$@"; do
		case "$p" in -*) ;; *) echo "$p 1.0-1" ;; esac
	done
	exit 0
fi
exec /usr/bin/pacman "$@"
EOF

# quickshell 只在设备上跑：依赖检查过了就行
printf '#!/bin/sh\nexit 0\n' > "$SHIM/quickshell"
# 别让 qdbus6 连到主机自己的会话总线（那样会把宿主 KWin 的状态当成镜像的）
printf '#!/bin/sh\nexit 1\n' > "$SHIM/qdbus6"
chmod +x "$SHIM"/*

# --- 6. 编译 + 安装 -------------------------------------------------------------
log "交叉编译 NextKDE（$BUILD_TYPE，-j$JOBS）"
# QEMU_LD_PREFIX：kosctl 会执行 sysroot 里的 aarch64 工具（kconfig_compiler_kf6 等），
# 走 binfmt 的 qemu-aarch64-static 时靠它找动态链接器；PATH 最前面是 shim。
env -u WAYLAND_DISPLAY -u DISPLAY -u XDG_SESSION_TYPE \
	HOME="$ROOT/home/$DESKTOP_USER" \
	XDG_CONFIG_HOME="$ROOT/home/$DESKTOP_USER/.config" \
	XDG_DATA_HOME="$ROOT/home/$DESKTOP_USER/.local/share" \
	XDG_STATE_HOME="$ROOT/home/$DESKTOP_USER/.local/state" \
	XDG_CACHE_HOME="$ROOT/home/$DESKTOP_USER/.cache" \
	KOS_PREFIX="$ROOT/home/$DESKTOP_USER/.local" \
	KOS_SKIP_SYSTEMD=1 \
	KOS_SKIP_WINDOW_DEFAULTS=1 \
	KOS_BUILD_SPATIAL=OFF \
	KOS_BUILD_TYPE="$BUILD_TYPE" \
	KOS_TOOLCHAIN_FILE="$TOOLCHAIN" \
	CMAKE_BUILD_PARALLEL_LEVEL="$JOBS" \
	PATH="$SHIM:$PATH" \
	QEMU_LD_PREFIX="$ROOT" \
	GOARCH=arm64 GOOS=linux CGO_ENABLED=0 \
	GOCACHE="${NEXTKDE_GOCACHE:-$OUT_DIR/cache/go-build}" \
	GOMODCACHE="${NEXTKDE_GOMODCACHE:-$OUT_DIR/cache/go-mod}" \
	"$CACHE/tools/kosctl" install

# --- 7. 收尾：路径修正 / 用户单元 / 属主 ----------------------------------------
log "修正装出来的配置里的绝对路径（宿主路径 → 设备路径）"
# kosctl 把 $KOS_PREFIX 写进了单元和 .desktop，交叉编译时它是 <rootfs>/home/...，
# 设备上没有这一段；quickshell 也是从 shim 的 PATH 里解析出来的。
while IFS= read -r -d '' f; do
	sed -i "s|$ROOT||g" "$f"
done < <(grep -rlZ --include='*.service' --include='*.desktop' -- "$ROOT" "$ROOT/home/$DESKTOP_USER" 2>/dev/null)
while IFS= read -r -d '' f; do
	sed -i "s|$SHIM/quickshell|/usr/bin/quickshell|g" "$f"
done < <(grep -rlZ --include='*.service' --include='*.desktop' -- "$SHIM" "$ROOT/home/$DESKTOP_USER" 2>/dev/null)

log "启用用户单元（graphical-session.target，与 systemctl --user enable 一致）"
wants="$ROOT/home/$DESKTOP_USER/.config/systemd/user/graphical-session.target.wants"
install -d "$wants"
for u in kos-platform kos-data kos-shell; do
	ln -sfn "../$u.service" "$wants/$u.service"
done

# graphical-session.target.wants 在真机上**没有**把这三个单元拉起来（systemd 明明
# 算出了 Wants=，但启动事务里没有它们），结果 kos-shell 一直 inactive、桌面只有壁纸。
# default.target 是用户管理器的根目标，放这里一定能被拉起；kos-shell 自带
# After=plasma-kwin_wayland.service + Restart=on-failure，即使先于合成器起来也会
# 自己重试到 wayland socket 可用。真机 2026-11-04 验证：三个单元开机全部 active。
default_wants="$ROOT/home/$DESKTOP_USER/.config/systemd/user/default.target.wants"
install -d "$default_wants"
for u in kos-platform kos-data kos-shell; do
	ln -sfn "../$u.service" "$default_wants/$u.service"
done

# default.target 比 KWin 早，quickshell 会在 wayland socket 出现前启动、SIGABRT 崩掉，
# 而且它自带"10 秒内崩溃就不再重启"的保护 → 桌面只剩壁纸（真机 2026-11-05 日志里
# kos-platform 一起 core-dump）。给要连合成器的两个单元加 ExecStartPre 等一下。
unit_dir="$ROOT/home/$DESKTOP_USER/.config/systemd/user"
for u in kos-platform kos-shell; do
	install -d "$unit_dir/$u.service.d"
	cat > "$unit_dir/$u.service.d/wait-compositor.conf" <<'CONF'
# 等 Plasma 的 wayland socket，再启动（default.target 早于 KWin）
[Service]
ExecStartPre=/usr/local/bin/gemini-kos-wait
CONF
done
# 失败重跑会留下 install-backups，别让它跟着进镜像
rm -rf "$ROOT/home/$DESKTOP_USER/.local/state/kos/install-backups"

# 壁纸：plasmashellrc 的 ShellPackage=org.kos.desktop 是个 LookAndFeel 包，plasmashell 因此
# 拿不到桌面 containment —— 实测它连 appletsrc 都不建、一像素壁纸都不画（改成 stock 包名它
# 立刻画壁纸，但同时冒出 Plasma 自己的面板）。所以壁纸交给 KOS 自己画，plasmashell 直接跳过
# （见 scripts/rootfs/desktops/nextkde.sh），省掉一个 188 MB 的空转进程。
# 壁纸用构建时缩好的 2160x1080（8.9 MB 纹理）；直接用 Breeze 的 7680x2160 原图是 66 MB。
wini="$ROOT/home/$DESKTOP_USER/.local/state/quickshell/kos/wallpaper.ini"
mkdir -p "$(dirname "$wini")"
cat > "$wini" <<'INI'
[Wallpaper]
mode=image
fitMode=crop
image=/usr/share/wallpapers/gemini/gemini-2160x1080.png
takeoverEnabled=true
transition=fade
INI
# 目标用户是 1001，普通用户自己改不了属主，必须走 sudo_
sudo_ chown "$TARGET_UID:$TARGET_GID" "$(dirname "$wini")" "$wini"

# 控制中心卡顿（2026-11-05 修，两处）：① 面板一关就 unmap，下次打开整棵卡片子树
# 重新 polish，实测每次烧 ~2 s 单核 CPU（GUI 线程 polish 单帧 287 ms）；改成常驻映射、
# 用已有的 opacity/mask 隐藏后，后续每次开关只剩 0.2-0.4 s。② 每次 shell 启动后的第一次
# 仍是 ~2 s，所以在启动 8 s 后静默走一次真实开关路径（opacity 0、mask 为空、不抢焦点）
# 把它挪进开机窗口，用户第一次点也只有 ~0.2 s。两处上游一改就报错，不会静默失效。
ccq="$ROOT/home/$DESKTOP_USER/.config/quickshell/kos/desktop/modules/bar/ControlCenterPanel.qml"
if [ -f "$ccq" ]; then
	python3 - "$ccq" <<'PYPATCH'
import io, sys
p = sys.argv[1]
s = io.open(p, encoding="utf-8").read()
changed = []
def sub(old, new):
    global s
    if s.count(old) != 1:
        sys.exit("ControlCenterPanel.qml: 锚点 %r 命中 %d 次，上游改了？" % (old, s.count(old)))
    s = s.replace(old, new, 1); changed.append(old.strip()[:40])

if "    visible: popupMotion.mapped\n" in s:
    sub("    visible: popupMotion.mapped\n",
        "    // Gemini patch (scripts/61): keep the surface mapped. Unmapping on close throws\n"
        "    // the polished scene graph away, so the next open re-polishes the whole card tree\n"
        "    // (~2 s of one core on this SoC). Hidden via contentItem.opacity and an empty mask.\n"
        "    visible: true\n")
if "panel._prewarming" not in s:
    sub("    contentItem.opacity: popupMotion.progress",
        "    contentItem.opacity: panel._prewarming ? 0 : popupMotion.progress")
    sub("    grabFocus: popupMotion.interactive",
        "    grabFocus: popupMotion.interactive && !panel._prewarming")
    sub("    mask: popupMotion.interactive ? panelInputRegion : emptyRegion",
        "    mask: (popupMotion.interactive && !panel._prewarming) ? panelInputRegion : emptyRegion")
    sub("    contentItem.enabled: popupMotion.interactive",
        "    contentItem.enabled: popupMotion.interactive && !panel._prewarming")
    block = """    // Gemini patch (scripts/61): prewarm the panel once per shell start.
    // The first real open costs ~2 s of binding polish on this SoC; one silent
    // open/close through the real toggle path (opacity 0, no input mask, no focus)
    // moves that into the boot window, leaving every user open at ~0.2 s.
    property bool _prewarming: false
    property int prewarmDelayMs: 8000
    function _prewarm(): void {
        if (panel.isOpen || panel.pendingOpen || panel._prewarming) return
        panel._prewarming = true
        ControlCenterService.toggleRequested()
        _prewarmClose.restart()
    }
    Timer {
        interval: panel.prewarmDelayMs
        running: panel.prewarmDelayMs > 0
        repeat: false
        onTriggered: panel._prewarm()
    }
    // Close only what the prewarm itself opened, and keep the invisible gate until the
    // close animation has finished -- releasing it earlier flashes the panel briefly.
    Timer {
        id: _prewarmClose
        interval: 2500
        repeat: false
        onTriggered: {
            if (!panel._prewarming) return
            if (panel.isOpen) ControlCenterService.toggleRequested()
            _prewarmDone.restart()
        }
    }
    Timer {
        id: _prewarmDone
        interval: 450
        repeat: false
        onTriggered: panel._prewarming = false
    }
    // Safety net: a stuck gate leaves the panel invisible AND unclickable for the whole
    // session (a missing _prewarmClose timer did exactly that once), so always release it.
    Timer {
        interval: 15000
        running: panel._prewarming
        repeat: false
        onTriggered: if (panel._prewarming && !panel.isOpen) panel._prewarming = false
    }

"""
    sub("    PopupMotion {", block + "    PopupMotion {")
if changed:
    io.open(p, "w", encoding="utf-8").write(s)
    print("控制中心 QML 补丁：%d 处" % len(changed))
PYPATCH
fi

# glass.so 是这个内核上唯一吃满帧预算的 KWin 特效：它与 bar/dock/DeskCenter 一起
# 参与每帧合成，实测（A 机、全屏动画 + 60 Hz 指针）开着时 3.6-4.8 % 的帧超过 25 ms、
# 单帧最长 79 ms，把四个 KOS 特效逐个二分后只有 glass 有代价（其余各 0-0.1 %），
# 关掉后 0.54 %、p95 19 ms。它还是个 blur 实现，其 continuous-corners 着色器在这块
# panfrost/GLES 上编译失败（"#extension directive is not allowed in the middle of a
# shader"）只能走 fallback。关掉后 Dock 的玻璃底略平，其余外观一致，所以镜像里关掉。
kwinrc="$ROOT/home/$DESKTOP_USER/.config/kwinrc"
if [ -f "$kwinrc" ] && ! grep -qx 'glassEnabled=false' "$kwinrc"; then
	if grep -q '^glassEnabled=' "$kwinrc"; then
		sed -i 's/^glassEnabled=.*/glassEnabled=false/' "$kwinrc"
	else
		sed -i '/^\[Plugins\]/a glassEnabled=false' "$kwinrc"
	fi
fi

log "把 $ROOT/home/$DESKTOP_USER 交还目标用户 $DESKTOP_USER ($TARGET_UID:$TARGET_GID)"
sudo_ chown -R "$TARGET_UID:$TARGET_GID" "$ROOT/home/$DESKTOP_USER"

install -d "$ROOT/var/lib/gemini"
printf '%s\n' "$(date -u +%FT%TZ) $REF ($SRC_REV)" \
	| sudo_ tee "$ROOT/var/lib/gemini/nextkde.prebaked" >/dev/null
sudo_ chmod 644 "$ROOT/var/lib/gemini/nextkde.prebaked"

# Disable the first-boot installer on prebaked images.  ConditionPathExists only
# decides whether the job *runs*; the unit still carries
# Wants=network-online.target, so on an offline device it keeps multi-user.target
# in "waiting" (systemctl is-system-running stays "starting") until
# systemd-networkd-wait-online gives up - measured on the first device test.
sudo_ rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/gemini-nextkde-install.service"

log "产物"
ls -l "$ROOT/home/$DESKTOP_USER/.local/libexec/" "$ROOT/home/$DESKTOP_USER/.local/bin/"
ls -l "$ROOT/usr/lib/qt6/plugins/kwin/effects/plugins/"

# --- 8. 重打 ext4 镜像 / tar（不然刷机包里还是旧的）-----------------------------
if [ "${NEXTKDE_REPACK:-1}" = 1 ]; then
	log "重打 rootfs 镜像"
	DESKTOP=nextkde ROOTFS_DIR="$ROOT" OUT_DIR="$OUT_DIR" bash "$PROJECT_ROOT/scripts/71-repack-rootfs.sh"
else
	warn "跳过重打镜像（NEXTKDE_REPACK=0）：刷机前记得 make rootfs-repack"
fi

log "完成。下一步：make arch-x25-spflash-nextkde"
