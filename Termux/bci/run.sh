#!/usr/bin/env bash
set -euo pipefail

cd "$(cd "$(dirname "$0")" && pwd)"

# 兼容 Termux 的 HTTPS 根证书路径
TERMUX_CERT="/data/data/com.termux/files/usr/etc/tls/cert.pem"
[ -f "$TERMUX_CERT" ] && export SSL_CERT_FILE="$TERMUX_CERT"

die() { echo -e "❌ $*" >&2; exit 1; }
extract_ips() { awk -F',' 'NR>1 && $1!="" {print $1}' "$1"; }

# 1. 加载配置
[ -f "config.conf" ] || die "找不到 config.conf"
[ -x "./cfst" ]      || die "找不到 ./cfst"
# shellcheck source=/dev/null
source config.conf

CFCOLO="${CFCOLO:-}"
SUBNET_KEEP="${SUBNET_KEEP:-150}"
EXPAND_PER_SUBNET="${EXPAND_PER_SUBNET:-8}"

TMP_SRC=$(mktemp)
TMP_IP=$(mktemp)
TMP_CSV=$(mktemp)
trap 'rm -f "$TMP_SRC" "$TMP_IP" "$TMP_CSV"' EXIT

# 2. Cloudflare API 请求与 Zone ID 获取
cf_api() {
    local method="$1" endpoint="$2" data="${3:-}"
    local args=(-fsS -X "$method" "https://api.cloudflare.com/client/v4/${endpoint}" -H "Authorization: Bearer ${CF_TOKEN}")
    [ -n "$data" ] && args+=(-H "Content-Type: application/json" --data "$data")
    curl "${args[@]}"
}

ZONE_RESP=$(cf_api GET "zones?name=${ZONE}") || die "连接 Cloudflare API 失败"
ZONE_ID=$(echo "$ZONE_RESP" | grep -o '"result":\[{"id":"[^"]*"' | cut -d'"' -f6)
[ -n "$ZONE_ID" ] || die "获取 Zone ID 失败，请检查 CF_TOKEN 或 ZONE"

# 3. 单阶段测速执行
run_stage() {
    local label="$1" input_file="$2" output_file="$3"
    shift 3

    echo -e "\n========== ${label} ==========" >&2
    ./cfst "$@" -url "${TEST_URL}" -f "$input_file" -o "$output_file" >&2 \
        || die "测速异常 [${label}]"

    [ -s "$output_file" ] && [ "$(wc -l < "$output_file")" -gt 1 ] \
        || die "无可用 IP [${label}]，脚本终止"
}

# 4. 网段智能裂变（IPv4 按 /24 固定前24位裂变后8位；IPv6 按 /120 固定前120位裂变后8位）
expand_subnets() {
    local proto="$1" verified_ips="$2" good_file="$3" out_file="$4" max_subnets="$5" count="$6"

    awk -v proto="$proto" -v max_s="$max_subnets" -v cnt="$count" '
    BEGIN { srand() }
    # 将任意简写 IPv6 归一化为 8 组完整 4 位十六进制，返回前 120 位前缀（如 2606:4700:0000:57aa:eff4:a530:f79a:e7）
    function get_v6_120_prefix(ip,    parts, n1, n2, zeros, full, a, b, g, i, last_hex) {
        sub(/\/.*/, "", ip)
        if (index(ip, "::") > 0) {
            split(ip, parts, "::")
            n1 = split(parts[1], a, ":")
            n2 = split(parts[2], b, ":")
            zeros = 8 - (n1 + n2)
            full = ""
            for (i = 1; i <= n1; i++) if (a[i] != "") full = full (full ? ":" : "") a[i]
            for (i = 1; i <= zeros; i++) full = full (full ? ":" : "") "0"
            for (i = 1; i <= n2; i++) if (b[i] != "") full = full (full ? ":" : "") b[i]
            ip = full
        }
        split(ip, g, ":")
        if (length(g[1]) == 0 || length(g[8]) == 0) return ""
        # 补齐每组为 4 位十六进制
        for (i = 1; i <= 8; i++) g[i] = sprintf("%04x", strtonum("0x" g[i]))
        last_hex = substr(g[8], 1, 2)
        return g[1] ":" g[2] ":" g[3] ":" g[4] ":" g[5] ":" g[6] ":" g[7] ":" last_hex
    }
    NF > 0 {
        gsub(/\r/, "", $0)
        prefix = ""
        if (proto == "IPv4") {
            if (match($0, /^[0-9]+\.[0-9]+\.[0-9]+/)) prefix = substr($0, RSTART, RLENGTH)
        } else {
            prefix = get_v6_120_prefix($0)
        }

        if (prefix != "" && !(prefix in seen_prefix) && unique_count < max_s) {
            seen_prefix[prefix] = 1
            unique_count++
            delete used
            generated = 0
            while (generated < cnt) {
                host = int(rand() * 253) + 1
                if (!(host in used)) {
                    used[host] = 1
                    if (proto == "IPv4") {
                        print prefix "." host
                    } else {
                        printf "%s%02x\n", prefix, host
                    }
                    generated++
                }
            }
        }
    }' "$verified_ips" $([ -s "$good_file" ] && echo "$good_file") > "$out_file"
}

# 5. 保存历史优质网段（IPv4 存 /24，IPv6 存 /120）
save_good_subnets() {
    local proto="$1" ip_list="$2" good_file="$3"
    [ -z "$ip_list" ] && return 0

    [ -s "$good_file" ] && sed -i -e '$a\' "$good_file" 2>/dev/null || true

    echo "$ip_list" | awk -v proto="$proto" '
    function get_v6_120_cidr(ip,    parts, n1, n2, zeros, full, a, b, g, i) {
        if (index(ip, "::") > 0) {
            split(ip, parts, "::")
            n1 = split(parts[1], a, ":")
            n2 = split(parts[2], b, ":")
            zeros = 8 - (n1 + n2)
            full = ""
            for (i = 1; i <= n1; i++) if (a[i] != "") full = full (full ? ":" : "") a[i]
            for (i = 1; i <= zeros; i++) full = full (full ? ":" : "") "0"
            for (i = 1; i <= n2; i++) if (b[i] != "") full = full (full ? ":" : "") b[i]
            ip = full
        }
        split(ip, g, ":")
        if (length(g[1]) == 0 || length(g[8]) == 0) return ""
        for (i = 1; i <= 8; i++) g[i] = sprintf("%04x", strtonum("0x" g[i]))
        return g[1] ":" g[2] ":" g[3] ":" g[4] ":" g[5] ":" g[6] ":" g[7] ":" substr(g[8], 1, 2) "00/120"
    }
    NF > 0 {
        if (proto == "IPv4" && match($0, /^[0-9]+\.[0-9]+\.[0-9]+/)) {
            print substr($0, RSTART, RLENGTH) ".0/24"
        } else if (proto == "IPv6") {
            cidr = get_v6_120_cidr($0)
            if (cidr != "") print cidr
        }
    }' >> "$good_file"

    awk 'NF>0 && !seen[$0]++' "$good_file" | tail -n 150 > "${good_file}.tmp" && mv "${good_file}.tmp" "$good_file"
}

# 6. 核心四阶段测速漏斗（IPv4 与 IPv6 统一走 /24 与 /120 后8位裂变）
speedtest_funnel() {
    local proto="$1" src_file="$2" keep_num="$3" final_csv="$4" good_file="$5"

    (( keep_num <= 0 )) && return 0
    [ -s "$src_file" ] || die "IP 段文件 ${src_file} 不存在或为空"

    local colo_args=()
    [ -n "$CFCOLO" ] && colo_args=(-cfcolo "$CFCOLO")

        # 若为 IPv6 且网段数超过 30 条，先用异步引擎在 2 秒内筛出当前延迟最低的前 25 个网段，避免 cfst 扫十几万 IP
    local active_src="$src_file"
    if [ "$proto" = "IPv6" ] && [ "$(wc -l < "$src_file")" -gt 30 ]; then
        echo -e "\n========== IPv6 Pre-Filter (异步延迟预筛 TOP25 网段) ==========" >&2
        python3 - "$src_file" "$TMP_SRC" <<'PY'
import sys, asyncio, ipaddress, random, time

async def rtt_check(ip_str, sem, timeout=1.5):
    async with sem:
        t0 = time.monotonic()
        try:
            _, writer = await asyncio.wait_for(asyncio.open_connection(ip_str, 443), timeout=timeout)
            rtt = (time.monotonic() - t0) * 1000
            writer.close()
            await writer.wait_closed()
            return rtt
        except Exception:
            return None

async def main():
    nets = [ipaddress.ip_network(line.strip()) for line in open(sys.argv[1]) if line.strip()]
    sem = asyncio.Semaphore(150)
    tasks, task_nets = [], []
    for n in nets:
        for _ in range(2):
            ip_str = str(n.network_address + random.randint(2, 0xffff))
            tasks.append(asyncio.create_task(rtt_check(ip_str, sem)))
            task_nets.append(n)

    rtts = await asyncio.gather(*tasks)
    best_by_net = {}
    for n, rtt in zip(task_nets, rtts):
        if rtt is not None and (n not in best_by_net or rtt < best_by_net[n]):
            best_by_net[n] = rtt

    # 按实测握手延迟从低到高排序，只取前 25 个最优 /48 网段
    top_nets = [str(n) for n, _ in sorted(best_by_net.items(), key=lambda x: x[1])[:25]]
    open(sys.argv[2], "w").write("\n".join(top_nets) + "\n")
    print(f"已从 {len(nets)} 个网段中精选出延迟最低的 {len(top_nets)} 个进入 cfst", file=sys.stderr)

asyncio.run(main())
PY
        [ -s "$TMP_SRC" ] && active_src="$TMP_SRC"
    fi


    # Stage 1: TCPing 海选 -> 取前 400 个代表 IP
    run_stage "${proto} Stage 1 (TCPing海选)" "$active_src" "$TMP_CSV" \
        -dd -n 200 -t 4 -tll 40 -tl 650 -tlr 0.5
    extract_ips "$TMP_CSV" | head -n 1000 > "$TMP_IP"
    sleep 3

    # Stage 2: 轻量 HTTPing 验真 -> 取前 SUBNET_KEEP 个真通网段
    run_stage "${proto} Stage 2 (HTTPing验真)" "$TMP_IP" "$TMP_CSV" \
        -dd -httping -n 100 -t 2 -tll 40 -tl 650 -tlr 0.1 "${colo_args[@]}"
    extract_ips "$TMP_CSV" | head -n "$SUBNET_KEEP" > "$TMP_IP"
    sleep 3

    # Stage 3: 统一执行后8位裂变（IPv4 /24 裂变8个，IPv6 /120 裂变8个，同时直通加载历史优质网段）
    echo -e "\n========== ${proto} Stage 3 (网段裂变扩充) ==========" >&2
    expand_subnets "$proto" "$TMP_IP" "$good_file" "$TMP_SRC" "$SUBNET_KEEP" "$EXPAND_PER_SUBNET"
    echo -e "已生成 $(wc -l < "$TMP_SRC") 个候选 IP" >&2
    sleep 3

    # Stage 4-A: 精细 HTTPing 排序 -> 取前 30✖️keepnum 个顶级 IP
    local top_n=$(( keep_num * 30 ))
    run_stage "${proto} Stage 4-A (精细HTTPing)" "$TMP_SRC" "$TMP_CSV" \
        -dd -httping -n 100 -t 4 -tll 40 -tl 650 -tlr 0.1 "${colo_args[@]}"
    extract_ips "$TMP_CSV" | head -n "$top_n" > "$TMP_IP"

    sleep 3

    # Stage 4-B: 下载压测（凑够 keep_num 个达标 IP 立刻结束，单 IP 测 5 秒）
    local top_n=$(( keep_num * 3 ))
    run_stage "${proto} Stage 4-B (下载压测)" "$TMP_IP" "$final_csv" \
        -n 50 -t 4 -dn "$top_n" -dt 5 -tll 40 -tl 650 -tlr 1 -sl 2

    local best_ips
    best_ips=$(extract_ips "$final_csv" | head -n "$keep_num")
    save_good_subnets "$proto" "$best_ips" "$good_file"
    echo "$best_ips"
}


# 执行测速
TOP_V4=$(speedtest_funnel "IPv4" "ipv4.txt" "$KEEP_V4" "result-v4.csv" "good_v4.txt")
TOP_V6=$(speedtest_funnel "IPv6" "ipv6.txt" "$KEEP_V6" "result-v6.csv" "good_v6.txt")

# 7. 展示结果并确认更新
for item in "IPv4 TOP${KEEP_V4}:$TOP_V4" "IPv6 TOP${KEEP_V6}:$TOP_V6"; do
    echo -e "\n======================================\n${item%%:*}\n======================================\n${item#*:}"
done

if [ -t 0 ]; then
    # 清空测速期间误触残留的输入缓冲
    while read -r -t 0.05 -n 100 _; do :; done 2>/dev/null || true

    echo -e "\n======================================\n10秒后自动更新 Cloudflare DNS（输入 n 取消）\n======================================"
    read -r -t 10 CONFIRM < /dev/tty || true
    CONFIRM="${CONFIRM//[[:space:]]/}"
    [[ "${CONFIRM,,}" == n* ]] && { echo -e "\n操作已取消"; exit 0; }
fi

# 8. 更新 Cloudflare DNS
update_dns() {
    local type="$1" ip_list="$2"
    [ -n "$ip_list" ] || return 0

    echo -e "\n删除旧 ${type} 记录..."
    local records res
    records=$(cf_api GET "zones/${ZONE_ID}/dns_records?type=${type}&name=${DOMAIN}" | grep -o '"id":"[^"]*"' | cut -d'"' -f4 || true)
    for id in $records; do
        cf_api DELETE "zones/${ZONE_ID}/dns_records/${id}" >/dev/null || true
    done

    for ip in $ip_list; do
        echo "${type} -> ${ip}"
        res=$(cf_api POST "zones/${ZONE_ID}/dns_records" \
            "{\"type\":\"${type}\",\"name\":\"${DOMAIN}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":${PROXY}}")
        echo "$res" | grep -q '"success":true' || die "添加 ${type} (${ip}) 失败：$res"
    done
}

update_dns "A" "$TOP_V4"
update_dns "AAAA" "$TOP_V6"

echo -e "\n✅ DNS 更新完成\n"
