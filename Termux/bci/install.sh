#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="$HOME/bci"
GH_PROXY="https://gh-proxy.org/https://"
RUN_URL="${GH_PROXY}raw.githubusercontent.com/IDXCY/my/main/Termux/bci/run.sh"

# 封装通用报错退出与下载校验函数
die() { echo "❌ $*" >&2; exit 1; }
fetch() {
    curl -fsSL "$1" -o "$2" || die "下载失败: $2"
    [ -s "$2" ] || die "文件为空: $2"
}

# 1. 记录脚本路径（以便安装完成后自删）并检查依赖
SELF_PATH=$([ -f "$0" ] && echo "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" || true)
for cmd in curl tar awk grep; do
    command -v "$cmd" >/dev/null 2>&1 || die "缺少必要命令: $cmd"
done

mkdir -p "$INSTALL_DIR" && cd "$INSTALL_DIR"

# 判断当前属于「首次安装」还是「更新模式」
IS_UPDATE=false
[ -f "config.conf" ] && IS_UPDATE=true

echo "====================================="
echo " $([ "$IS_UPDATE" = true ] && echo "检测到已有配置，进入【无痛更新模式】" || echo "开始【全新安装】")"
echo "====================================="

echo -e "\n[1/5] 更新主程序 run.sh ..."
fetch "$RUN_URL" "run.sh.new"
head -n 1 run.sh.new | grep -q "bash" || { rm -f run.sh.new; die "run.sh 校验失败"; }
mv run.sh.new run.sh
chmod +x run.sh
echo "run.sh 已更新至最新版本"

echo -e "\n[2/5] 检查 CloudflareSpeedTest ..."
download_cfst() {
    case "$(uname -m)" in
        aarch64|arm64) ARCH="arm64" ;;
        x86_64|amd64)  ARCH="amd64" ;;
        *)             die "不支持架构: $(uname -m)" ;;
    esac

    CFST_URL="${GH_PROXY}github.com/XIU2/CloudflareSpeedTest/releases/latest/download/cfst_linux_${ARCH}.tar.gz"
    curl -fL "$CFST_URL" | tar -zxO > cfst.new || { rm -f cfst.new; die "CFST 下载或解压失败"; }
    [ -s cfst.new ] || { rm -f cfst.new; die "CFST 解压后为空"; }
    mv cfst.new cfst
    chmod +x cfst
    echo "cfst (${ARCH}) 下载/更新完成"
}

if [ -x "./cfst" ]; then
    # 已存在：询问是否更新，默认回车（或非交互终端）直接跳过
    if [ -t 0 ]; then
        read -r -p "检测到已存在 ./cfst，是否更新？[y/N] (默认回车跳过): " UPDATE_CFST < /dev/tty || true
        UPDATE_CFST="${UPDATE_CFST//[[:space:]]/}"
        if [[ "${UPDATE_CFST,,}" == y* ]]; then
            download_cfst
        else
            echo "已跳过 cfst 更新，继续使用现有版本"
        fi
    else
        echo "已存在 ./cfst（非交互模式），自动跳过更新"
    fi
else
    # 不存在：执行首次下载安装（否则后续无法测速）
    echo "未检测到 ./cfst，开始首次下载..."
    download_cfst
fi

echo -e "\n[3/5] 拉取并使用两阶段自适应探活引擎洗牌 Cloudflare IP 段..."
ulimit -n 4096 2>/dev/null || true
TMP_V4=$(mktemp)
TMP_V6=$(mktemp)
trap 'rm -f "$TMP_V4" "$TMP_V6"' EXIT

fetch "https://cloudflare.com/ips-v4" "$TMP_V4"
fetch "https://cloudflare.com/ips-v6" "$TMP_V6"

python3 - "$TMP_V4" "$TMP_V6" "ipv4.txt" "ipv6.txt" <<'PY'
import sys, asyncio, ipaddress, random, re

async def check_ip(ip_str, sem, timeout=1.8):
    async with sem:
        try:
            _, writer = await asyncio.wait_for(asyncio.open_connection(ip_str, 443), timeout=timeout)
            writer.close()
            await writer.wait_closed()
            return True
        except Exception:
            return False

async def probe_batch(ip_to_net_pairs, concurrency=160):
    if not ip_to_net_pairs:
        return set()
    sem = asyncio.Semaphore(concurrency)
    tasks = [asyncio.create_task(check_ip(ip, sem)) for ip, _ in ip_to_net_pairs]
    results = await asyncio.gather(*tasks)
    return {net for (_, net), ok in zip(ip_to_net_pairs, results) if ok}

async def two_step_probe(nets, is_v6=False, concurrency=160):
    """两阶段自适应探活：1.先测3个确定性典型主机号 -> 2.仅对未通网段补测3个低位随机主机号"""
    if not nets:
        return []

    # 第一轮：确定性典型主机号（短路快筛）
    step1_pairs = []
    for net in nets:
        base = net.network_address
        if is_v6:
            # Cloudflare IPv6 典型规则低位地址
            offsets = [1, 0x10, 0x680001]
        else:
            # IPv4 典型网关与常用主机号
            max_h = max(1, net.num_addresses - 2)
            offsets = [o for o in (1, 2, 100) if o <= max_h] or [1]
        for o in offsets:
            step1_pairs.append((str(base + o), net))

    alive_step1 = await probe_batch(step1_pairs, concurrency=concurrency)
    failed_nets = [n for n in nets if n not in alive_step1]

    # 第二轮：仅对第一轮未通的网段，补测 3 个低位随机主机号防漏杀
    step2_pairs = []
    for net in failed_nets:
        base = net.network_address
        if is_v6:
            # 低位 16 位空间 (0x0002 ~ 0xffff) 随机抽取 3 个不重复主机号
            rand_offsets = random.sample(range(2, 0xffff), 3)
        else:
            max_h = max(2, net.num_addresses - 2)
            pool = [x for x in range(3, max_h + 1) if x != 100]
            rand_offsets = random.sample(pool, min(3, len(pool))) if pool else [1]
        for o in rand_offsets:
            step2_pairs.append((str(base + o), net))

    alive_step2 = await probe_batch(step2_pairs, concurrency=concurrency)
    total_alive = alive_step1 | alive_step2

    # 保持原始网段顺序返回
    return [n for n in nets if n in total_alive]

async def scan_ipv4(v4_file):
    raw = open(v4_file).read()
    cidrs = list(dict.fromkeys(re.findall(r'(\d+\.\d+\.\d+\.\d+/\d+)', raw)))
    all_24 = []
    for c in cidrs:
        n = ipaddress.ip_network(c, strict=False)
        all_24.extend([n] if n.prefixlen >= 24 else n.subnets(new_prefix=24))

    print(f"[IPv4 两阶段探活] 正在扫描全部 {len(all_24)} 个 /24 子网...")
    alive = await two_step_probe(all_24, is_v6=False, concurrency=160)
    print(f"✅ IPv4 筛选完成，保留 {len(alive)} 个存活 /24 子网\n")
    return [str(n) for n in alive]

async def scan_ipv6(v6_file):
    raw = open(v6_file).read()
    cidrs = list(dict.fromkeys(re.findall(r'([0-9a-fA-F:]+/[0-9]{1,3})', raw)))
    roots = [ipaddress.ip_network(c, strict=False) for c in cidrs]

    # 第一步：网格区块两阶段探活
    grid_nets = []
    for r in roots:
        target_p = min(42, max(r.prefixlen + 6, 38)) if r.prefixlen <= 32 else min(r.prefixlen + 4, 48)
        grid_nets.extend(r.subnets(new_prefix=target_p))

    print(f"[IPv6 网格两阶段探活] 正在扫描全空间 {len(grid_nets)} 个网格区块...")
    alive_grid = await two_step_probe(grid_nets, is_v6=True, concurrency=160)
    print(f"  ↳ 网格命中 {len(alive_grid)} 个活跃区块，正在向周边精细扩散至 /48...")

    # 第二步：命中的活跃区块展开至 /48 进行第二轮两阶段探活
    fine_nets = []
    for net in alive_grid:
        fine_p = max(net.prefixlen, 48)
        fine_nets.extend([net] if net.prefixlen >= fine_p else net.subnets(new_prefix=fine_p))

    alive_fine = await two_step_probe(fine_nets, is_v6=True, concurrency=160)
    print(f"✅ IPv6 扩散精筛完成，沉淀 {len(alive_fine)} 个高纯度 /48 活跃子网")
    return [str(n) for n in alive_fine]

async def main():
    v4_res = await scan_ipv4(sys.argv[1])
    open(sys.argv[3], "w").write("\n".join(v4_res) + ("\n" if v4_res else ""))

    v6_res = await scan_ipv6(sys.argv[2])
    open(sys.argv[4], "w").write("\n".join(v6_res) + ("\n" if v6_res else ""))

asyncio.run(main())
PY

[ -s ipv4.txt ] || die "实测未发现任何可用 IPv4 网段，请检查网络"

if [ "$IS_UPDATE" = true ]; then
    echo -e "\n[4/5] 保留原有配置并补全缺失新参数..."
    grep -q "^CFCOLO=" config.conf            || echo "CFCOLO=''" >> config.conf
    grep -q "^SUBNET_KEEP=" config.conf       || echo "SUBNET_KEEP=150" >> config.conf
    grep -q "^EXPAND_PER_SUBNET=" config.conf || echo "EXPAND_PER_SUBNET=8" >> config.conf
    chmod 600 config.conf
    echo "config.conf 与历史优质网段已完整保留"
else
    echo -e "\n[4/5] 初始化配置..."
    read -rsp $'\nCloudflare API Token: ' CF_TOKEN
    echo -e "\n"
    read -rp "Zone (例如 example.qzz.io): " ZONE
    read -rp "完整域名 (例如 bci.example.qzz.io): " DOMAIN

    while true; do
        read -rp "测速URL (需 R2 自定义域名或 r2.dev 公开直链): " TEST_URL
        if [[ "$TEST_URL" == *"https://cloudflarestorage.com"* ]]; then
            echo "❌ 错误：不能填 S3 API 域名，请填写 R2 绑定的公开访问域名！"
        elif [[ "$TEST_URL" =~ ^https?:// ]]; then
            break
        else
            echo "❌ 请输入以 http:// 或 https:// 开头的有效 URL"
        fi
    done

    read -rp "锁定机房三字码 (直接回车则全机房测试，推荐 LAX,SJC,SEA): " CFCOLO

    cat > config.conf <<EOF
CF_TOKEN='${CF_TOKEN}'
ZONE='${ZONE}'
DOMAIN='${DOMAIN}'
TEST_URL='${TEST_URL}'
PROXY=false
KEEP_V4=3
KEEP_V6=3

# 进阶优化参数：
CFCOLO='${CFCOLO}'
SUBNET_KEEP=150
EXPAND_PER_SUBNET=8
EOF
    chmod 600 config.conf
fi

echo -e "\n[5/5] 完成"
cat <<EOF

=====================================
 $([ "$IS_UPDATE" = true ] && echo "更新完成（脚本、CFST 与 IP 段库均已刷新）" || echo "安装完成")
=====================================

工作目录:
$INSTALL_DIR

运行测速:
cd $INSTALL_DIR && ./run.sh

EOF

[ -n "$SELF_PATH" ] && [ -f "$SELF_PATH" ] && (sleep 1; rm -f "$SELF_PATH") >/dev/null 2>&1 &
exit 0
