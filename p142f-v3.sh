#!/usr/bin/env bash
# Eii P142F v3. No SPI probe, flash access, write operation or system flashrom replacement.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C.UTF-8
die() { printf '%s\n' "$*" >&2; exit 1; }
build=no
if [[ ${1:-} == --build ]]; then build=yes; shift; fi
[[ $# -le 1 && ${1:-} != -* ]] || die '用法：bash p142f-v3.sh [--build] [bios.bin 路径]'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die '请在笔记本的 Ubuntu 系统下执行。'
(( EUID != 0 )) || die '用普通用户执行即可，不要在脚本前加 sudo。'
here=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
echo 'P142F 检查工具 v3。仅读取系统信息、软件支持列表和本地文件，不探测 SPI 芯片。'
dmi=/sys/class/dmi/id
for k in board_vendor board_name bios_version bios_date chassis_type; do
    if [[ -r $dmi/$k ]]; then printf '%s = %s\n' "$k" "$(<"$dmi/$k")"; fi
done
[[ -r $dmi/board_vendor && -r $dmi/board_name ]] || die '无法核对主板信息。'
[[ $(<"$dmi/board_vendor") == Eii && $(<"$dmi/board_name") == P142F ]] || die '主板不是 Eii P142F。'
dev=/sys/bus/pci/devices/0000:00:1f.5
[[ -r $dev/vendor && -r $dev/device ]] || die '未找到 00:1f.5 的 PCI 信息。'
[[ $(<"$dev/vendor") == 0x8086 && $(<"$dev/device") == 0x4da4 ]] || die 'SPI 控制器与 8086:4da4 不符。'
echo 'PCI 8086:4da4 匹配 Intel Jasper Lake。'
image=${1:-}
if [[ -z $image ]]; then
    xdg=$(xdg-user-dir DOWNLOAD 2>/dev/null || true)
    for folder in "$here" "$PWD" "$xdg" "$HOME/下载" "$HOME/Downloads"; do
        [[ -n $folder && -f $folder/bios.bin ]] || continue
        if [[ -n $image && ! $image -ef $folder/bios.bin ]]; then
            die '找到多个 bios.bin，请把目标镜像的路径加到命令末尾。'
        fi
        image="$folder/bios.bin"
    done
fi
if [[ -n $image ]]; then
    echo "检查本地文件 $image"
    python3 -I - "$image" <<'PY'
import hashlib, sys
from pathlib import Path
with Path(sys.argv[1]).open("rb") as f:
    b=f.read(16777217)
if len(b)!=16777216 or b[0xf54023:0xf5402c]!=b"3CNJC001\0" or b[0x44:0x48]!=bytes.fromhex("0008ff0f"):
    sys.exit("镜像大小、项目编号或分区与原始文件不符。")
h=lambda s:hashlib.sha256(s).hexdigest()
print("镜像 SHA-256 =",h(b))
print("原始文件版本 E.P142F_37.S4.C1.E1.024，以下只比较 BIOS 区。")
for label,lo,hi,ref in [
 ("SPD 参数表之前（含 NVRAM）",0x800000,0xf700f8,"6986426863b122018c123aac7613db415bba062106374fc0f0789273abea292e"),
 ("内置 SPD 参数表",0xf700f8,0xf702f8,"a142f32016e6567e8da91aa0eddd52d571aad5a0ed63585d08659e7d6aaa79e8"),
 ("SPD 参数表之后",0xf702f8,0x1000000,"d5184c32bfb968b02717645c944125ea2eee965bc9737a058b76ebc41369fd32")]:
    print(label, "与原始文件一致" if h(b[lo:hi])==ref else "与原始文件不同")
PY
else
    echo '未找到 bios.bin，跳过文件比较。可在命令末尾指定路径。'
fi
check_list() {
    "$1" --version | sed -n '1p'
    "$1" -L | awk 'tolower($0) ~ /8086:4da4/ {print; found=1} END {if(!found) exit 1}'
}
shopt -s nullglob
candidates=("$HOME"/.local/opt/p142f-*/build/flashrom)
if (( ${#candidates[@]} > 1 )); then
    die '找到多个 V3 编译版本，请核对后只在该目录保留一个。'
elif (( ${#candidates[@]} == 1 )); then
    tool=${candidates[0]}
    [[ -x $tool && -O $tool && ! -L $tool ]] || die '请使用自己编译的 V3 程序。'
    [[ $("$tool" --version) == *"v1.3.0"* ]] || die '本地工具版本与 V5 要求不符。'
    check_list "$tool" || die '本地工具未列出 8086:4da4。'
    echo "复用已编译的程序 $tool"
elif [[ $build == yes ]]; then
    echo '安装编译依赖并单独编译 flashrom 1.3.0，不覆盖系统版本。'
    sudo apt-get update
    sudo apt-get install -y --no-remove build-essential meson ninja-build libpci-dev pkg-config curl ca-certificates bzip2
    mkdir -p "$HOME/.local/opt"
    dest=$(mktemp -d "$HOME/.local/opt/p142f-XXXXXX")
    cd "$dest"
    curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 --max-time 180 https://download.flashrom.org/releases/flashrom-v1.3.0.tar.bz2 -o src.tar.bz2
    echo 'a053234453ccd012e79f3443bdcc61625cf97b7fd7cb4cdd8bfbffbe8b149623  src.tar.bz2' | sha256sum -c -
    tar -xjf src.tar.bz2
    meson setup build flashrom-v1.3.0 -Dprogrammer=internal -Dtests=disabled -Dich_descriptors_tool=disabled
    ninja -C build -j2
    check_list "$dest/build/flashrom" || die '编译后的程序未列出 8086:4da4。'
    echo "独立程序路径 $dest/build/flashrom"
elif command -v flashrom >/dev/null && check_list "$(command -v flashrom)"; then
    echo '系统版本识别该控制器。V5 使用独立程序，请先用 --build 编译。'
else
    echo '系统 flashrom 未列出 8086:4da4，或工具不可用。可使用 --build 单独编译。'
fi
echo '检查结束。控制器支持列表不能确认笔记本 EC 是否共用闪存或镜像是否可启动。'
