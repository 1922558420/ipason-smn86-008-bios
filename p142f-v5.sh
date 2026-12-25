#!/usr/bin/env bash
# Eii P142F / Ubuntu x86-64 / flashrom 1.3.0. No forced probing or lock overrides.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8
die() { printf '停止：%s\n' "$*" >&2; exit 1; }
mode=write
if [[ ${1:-} == --check ]]; then mode=check; shift; fi
[[ $# -le 1 && ${1:-} != -* ]] || die '用法：bash p142f-v5.sh [--check] [bios.bin路径]'
[[ $(uname -sm) == "Linux x86_64" ]] || die '仅供 Ubuntu x86_64 实机。'
(( EUID != 0 )) || die '请用普通用户执行，无需在脚本前加 sudo。'
if systemd-detect-virt -q || grep -qi microsoft /proc/sys/kernel/osrelease; then die '不能在虚拟机、WSL 或容器中使用。'; fi
here=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
image=${1:-"$here/bios.bin"}
[[ -f $image && -r $image ]] || die "找不到 $image 。请将脚本和 bios.bin 放在同一目录。"
image=$(realpath -e -- "$image")
[[ $(stat -Lc %s -- "$image") == 16777216 ]] || die '仅支持 16 MiB 整片镜像。'
hash=$(sha256sum < "$image")
hash=${hash%% *}
# Use the user's V3 build, never the older system binary.
shopt -s nullglob
candidates=("$HOME"/.local/opt/p142f-*/build/flashrom)
(( ${#candidates[@]} > 0 )) || die '请先用当前用户运行 bash p142f-v3.sh --build ./bios.bin'
(( ${#candidates[@]} == 1 )) || die '找到多个 V3 编译版本，请核对后只在该目录保留一个。'
tool=${candidates[0]}
[[ -x $tool && -O $tool && ! -L $tool ]] || die '请使用自己编译的 V3 程序。'
version=$("$tool" --version)
[[ $version == *"v1.3.0"* ]] || die '未找到已验证命令格式的 flashrom 1.3.0。'
"$tool" -L | grep -i '8086:4da4' || die '该工具未列出 8086:4da4。'
printf '工具 %s\n镜像 %s\nSHA-256 %s\n' "$tool" "$image" "$hash"
command -v systemd-inhibit >/dev/null || die '缺少 systemd-inhibit。'
python3 -I -u - "$mode" "$image" "$hash" "$tool" <<'PY'
import hashlib, os, shutil, subprocess, sys, tempfile, time, signal, fcntl
from pathlib import Path

mode, image, expected, tool = sys.argv[1:]
image = Path(image)
SIZE, BIOS, SPD = 0x1000000, 0x800000, 0xf700f8
region = ["--ifd", "-i", "bios"]
writing = False
work = None
startdir = Path.cwd()
def check(ok, msg):
    if not ok:
        raise RuntimeError(msg)

def read(path):
    return Path(path).read_text().strip()

def sha(data):
    return hashlib.sha256(data).hexdigest()

def validate(b, name):
    check(len(b) == SIZE, name + "容量不符")
    check(b[16:20] == bytes.fromhex("5aa5f00f") and b[0x16] == 4 and
          b[0x40:0x4c] == bytes.fromhex("000000000008ff0f0100ff07"), name + "分区不匹配")
    check(b[0xf5401c:0xf54020] == b"$FID" and b[0xf54023:0xf5402c] == b"3CNJC001\0",
          name + "项目编号不是 3CNJC001")
    check(b[0xec10a4:0xec10ac] == b"$JSLFSP$" and
          all(b[x+40:x+44] == b"_FVH" for x in (0x890000,0xc10000,0xec1000,0xf40000)),
          name + "平台或固件卷不匹配")
    check(b[0xf650b0:0xf650c0] == bytes.fromhex("14c3bb5642b45a4dba5cd842dafdbb24"),
          name + "内存初始化模块的位置不匹配")
    check(b[SPD:SPD+512] not in (bytes(512), bytes([255])*512), name + "内存参数表为空")

def power():
    supplies = list(Path("/sys/class/power_supply").glob("*"))
    check(any((p/"online").is_file() and read(p/"online")=="1" and
              read(p/"type") in ("Mains","USB","USB_C","USB_PD","USB_PD_DRP") for p in supplies),
          "未检测到外接电源")
    for p in supplies:
        if read(p/"type")!="Battery" or ((p/"scope").is_file() and read(p/"scope")=="Device"):
            continue
        if (p/"present").is_file() and read(p/"present")=="0":
            continue
        check(read(p/"status")!="Discharging", "电池正在放电")
        if (p/"capacity").is_file():
            check(int(read(p/"capacity"))>=30, "请将电池充到 30% 以上")

def save(name,data):
    with open(name,"xb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    check(Path(name).read_bytes()==data, "暂存文件回读失败")

def flash(*args):
    cmd=["sudo","-n","systemd-inhibit","--what=sleep:shutdown","--mode=block",
         "--why=P142F BIOS",tool,"-p","internal",*args]
    print("+ flashrom -p internal"," ".join(args))
    with open("flashrom.log","ab",buffering=0) as log:
        log.write((" ".join(cmd)+"\n").encode())
        result=subprocess.run(cmd,stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT)
    if result.returncode:
        print(Path("flashrom.log").read_bytes()[-2400:].decode(errors="replace"))
        raise RuntimeError("flashrom 执行失败，请查看 flashrom.log")

def snapshot(name):
    # Create as the invoking user; flashrom 1.3.0 opens the file in wb mode.
    with open(name,"xb"):
        pass
    flash("--ifd","-i","fd","-i","bios","-r",str(Path(name).resolve()))
    data=Path(name).read_bytes()
    validate(data,"本机回读")
    return data

def ask(text,answer):
    with open("/dev/tty","r",encoding="utf-8") as tty:
        print(text,flush=True)
        check(tty.readline().strip()==answer,"已取消")

try:
    dmi=Path("/sys/class/dmi/id")
    check(read(dmi/"board_vendor")=="Eii" and read(dmi/"board_name")=="P142F","主板不匹配")
    pci=Path("/sys/bus/pci/devices/0000:00:1f.5")
    check(read(pci/"vendor")=="0x8086" and read(pci/"device")=="0x4da4","SPI 控制器不匹配")
    current=read(dmi/"bios_version")
    print("Eii P142F，系统 BIOS 版本",current)
    target=image.read_bytes()
    check(sha(target)==expected,"镜像发生变化")
    validate(target,"输入镜像")
    for label,a,z,h in [
        ("SPD 之前的 BIOS 区",BIOS,SPD,"6986426863b122018c123aac7613db415bba062106374fc0f0789273abea292e"),
        ("内置 SPD 表",SPD,SPD+512,"a142f32016e6567e8da91aa0eddd52d571aad5a0ed63585d08659e7d6aaa79e8"),
        ("SPD 之后的 BIOS 区",SPD+512,SIZE,"d5184c32bfb968b02717645c944125ea2eee965bc9737a058b76ebc41369fd32")]:
        print(label,"与原始 .024 镜像一致" if sha(target[a:z])==h else "与原始 .024 镜像不同")
    if mode=="check":
        print("离线检查结束，未访问闪存。无法据此确认 EC 连接、写保护或开机兼容性。")
        sys.exit(0)
    power()
    check(shutil.disk_usage("/tmp").free>=64*1024**2,"/tmp 至少需要 64 MiB 临时空间")
    lock=open(Path.home()/".p142f-v5.lock","a")
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    print("本次不再备份。将写入 BIOS 后 8 MiB，包括 NVRAM 和启动块，保留 FD 和 ME。")
    print("如果 EC 与 BIOS 共用闪存，探测也可能导致意外关机。修改后的 BIOS 可能无法启动。")
    ask("仅当已确认本机支持系统内刷写、EC 不共用闪存且已有可恢复备份时，输入 P142F 开始。否则按回车退出。","P142F")
    subprocess.run(["sudo","-v"],check=True)
    work=Path(tempfile.mkdtemp(prefix="p142f-",dir="/tmp"))
    os.chdir(work)
    print("本次日志",work/"flashrom.log")
    print("正在核对本机固件标识及分区。")
    before=snapshot("current.tmp")
    Path("current.tmp").unlink()
    if before[BIOS:]==target[BIOS:]:
        print("BIOS 区相同，跳过写入。")
        sys.exit(0)
    print("BIOS 区差异字节数",sum(x!=y for x,y in zip(before[BIOS:],target[BIOS:])))
    save("write-image.bin",target)
    power()
    check(sha(Path("write-image.bin").read_bytes())==expected,"暂存镜像不一致")
    for sig in (signal.SIGHUP,signal.SIGINT,signal.SIGTERM,signal.SIGQUIT):
        signal.signal(sig,signal.SIG_IGN)
    writing=True
    print("正在写入，切勿断电、关机或关闭终端。")
    # Verify the selected BIOS area, without requiring reads in a restricted ME.
    flash(*region,"-N","-w",str(work/"write-image.bin"))
    print("正在独立回读校验。")
    after=snapshot("after-read.tmp")
    check(after[BIOS:]==target[BIOS:] and after[:4096]==before[:4096],"写后校验不一致")
    writing=False
    print("BIOS 区逐字节校验通过，FD 未变化。不会自动重启。")
except (Exception,KeyboardInterrupt) as exc:
    print("停止：",exc,file=sys.stderr)
    print("写入结果未确认，请保持开机和供电，不要重启，保留日志和已有备份。" if writing else "未执行 BIOS 写入。",file=sys.stderr)
    sys.exit(1)
finally:
    if work is not None:
        os.chdir(startdir)
        for item in ("current.tmp","write-image.bin","after-read.tmp"):
            try:
                (work/item).unlink(missing_ok=True)
            except OSError as err:
                print("临时文件清理失败：",err,file=sys.stderr)
PY
