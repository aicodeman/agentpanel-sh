#!/bin/sh
# ============================================================================
# AgentPanel.sh — 单文件 Shell 服务器运维 Agent
#
# 一个 .sh 文件即一个可独立运行的 7x24 服务器运维助手：
#   * 只读巡检：CPU / 内存 / 磁盘 / 负载 / 服务 / 端口 / 登录失败 / 证书 / 挖矿进程
#   * 规则引擎：异常本地判定，正常巡检零 Token（不调用大模型）
#   * 统一模型接口：任意 OpenAI 兼容端点（云 API / 自建网关 / 本地 Ollama 等）
#                   预设一键切换，也支持完全自定义，不绑定任何厂商
#   * 变更审批：所有写操作先生成审批单，人工放行才执行；硬红线不可绕过
#   * 全量审计：所有采集、对话、审批写入 audit.jsonl
#
# 设计参考：ServerGuard（零依赖自愈巡检）、mdserver-web（一键脚本范式）、
#           Saki-Panel（风险分级 + 审批 + 预算）、1Panel（安全默认值）
#
# 许可：MIT  Copyright (c) 2026 aicodeman
# ============================================================================

set -u
VERSION="1.1.0"

# 先记录哪些变量确实来自进程环境（用于区分"显式设置"与"下方默认值"）
_ENV_SET_BASE=${AGENTPANEL_API_BASE:+1}
_ENV_SET_MODEL=${AGENTPANEL_MODEL:+1}
_ENV_SET_KEY=${AGENTPANEL_API_KEY:+1}
_ENV_SET_KEY_ENV=${AGENTPANEL_API_KEY_ENV:+1}
_ENV_SET_PROFILE=${AGENTPANEL_PROFILE:+1}
_ENV_SET_AUTH=${AGENTPANEL_AUTH_HEADER:+1}
_ENV_SET_EXTRA=${AGENTPANEL_EXTRA_HEADERS:+1}
_ENV_SET_NOAUTH=${AGENTPANEL_NO_AUTH:+1}
_ENV_SET_COST=${AGENTPANEL_COST_PER_CALL:+1}
_ENV_SET_BUDGET=${AGENTPANEL_DAILY_BUDGET:+1}
_ENV_SET_SERVICES=${AGENTPANEL_SERVICES:+1}
_ENV_SET_TIMEOUT=${AGENTPANEL_TIMEOUT:+1}

# ---------- 可配置默认值（均可用环境变量覆盖） ------------------------------
AGENTPANEL_DATA_DIR="${AGENTPANEL_DATA_DIR:-}"
AGENTPANEL_PROFILE="${AGENTPANEL_PROFILE:-custom}"
AGENTPANEL_API_BASE="${AGENTPANEL_API_BASE:-https://tokenhub.tencentmaas.com/v1}"
AGENTPANEL_MODEL="${AGENTPANEL_MODEL:-hy4}"
AGENTPANEL_API_KEY="${AGENTPANEL_API_KEY:-}"
AGENTPANEL_API_KEY_ENV="${AGENTPANEL_API_KEY_ENV:-}"    # 从指定环境变量名读 Key
AGENTPANEL_AUTH_HEADER="${AGENTPANEL_AUTH_HEADER:-Authorization: Bearer __KEY__}"
AGENTPANEL_EXTRA_HEADERS="${AGENTPANEL_EXTRA_HEADERS:-}"  # 用 | 分隔多个自定义头
AGENTPANEL_NO_AUTH="${AGENTPANEL_NO_AUTH:-0}"             # 本地模型无需鉴权时设 1
AGENTPANEL_MAX_TOKENS="${AGENTPANEL_MAX_TOKENS:-1200}"
AGENTPANEL_TEMPERATURE="${AGENTPANEL_TEMPERATURE:-0.2}"
AGENTPANEL_COST_PER_CALL="${AGENTPANEL_COST_PER_CALL:-0.01}"  # 单次估算费用(元)
AGENTPANEL_TIMEOUT="${AGENTPANEL_TIMEOUT:-45}"
AGENTPANEL_DAILY_BUDGET="${AGENTPANEL_DAILY_BUDGET:-5}"   # 人民币，0 表示不限
AGENTPANEL_DISK_WARN="${AGENTPANEL_DISK_WARN:-85}"
AGENTPANEL_MEM_WARN="${AGENTPANEL_MEM_WARN:-85}"
AGENTPANEL_LOAD_FACTOR="${AGENTPANEL_LOAD_FACTOR:-2.0}"
AGENTPANEL_CERT_DAYS="${AGENTPANEL_CERT_DAYS:-30}"
# 允许通过审批放行的服务白名单（空格分隔）
AGENTPANEL_SERVICES="${AGENTPANEL_SERVICES:-nginx httpd mariadb mysql redis-server sshd docker}"

# ---------- 基础输出 --------------------------------------------------------
if [ -t 1 ]; then
    C_RED=$(printf '\033[31m'); C_GRN=$(printf '\033[32m'); C_YEL=$(printf '\033[33m')
    C_BLU=$(printf '\033[36m'); C_DIM=$(printf '\033[90m'); C_BLD=$(printf '\033[1m')
    C_RST=$(printf '\033[0m')
else
    C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_DIM=''; C_BLD=''; C_RST=''
fi

say()  { printf '%s\n' "$*"; }
info() { printf '%s[INFO]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }
hr()   { printf '%s------------------------------------------------------------%s\n' "$C_DIM" "$C_RST"; }

# ---------- 路径与配置加载 --------------------------------------------------
detect_data_dir() {
    if [ -n "$AGENTPANEL_DATA_DIR" ]; then
        printf '%s' "$AGENTPANEL_DATA_DIR"
    elif [ "$(id -u)" = "0" ]; then
        printf '%s' "/var/lib/agentpanel-sh"
    else
        printf '%s' "${HOME:-/tmp}/.agentpanel-sh"
    fi
}

# 白名单式赋值，避免 eval 与任意变量注入
cfg_set() {
    case "$1" in
        AGENTPANEL_API_KEY)        if [ "$3" = "1" ] || [ -z "$AGENTPANEL_API_KEY" ]; then AGENTPANEL_API_KEY="$2"; fi ;;
        AGENTPANEL_API_KEY_ENV)    if [ "$3" = "1" ] || [ -z "$AGENTPANEL_API_KEY_ENV" ]; then AGENTPANEL_API_KEY_ENV="$2"; fi ;;
        AGENTPANEL_API_BASE)       if [ "$3" = "1" ] || [ -z "$AGENTPANEL_API_BASE" ]; then AGENTPANEL_API_BASE="$2"; fi ;;
        AGENTPANEL_MODEL)          if [ "$3" = "1" ] || [ -z "$AGENTPANEL_MODEL" ]; then AGENTPANEL_MODEL="$2"; fi ;;
        AGENTPANEL_PROFILE)        if [ "$3" = "1" ] || [ -z "$AGENTPANEL_PROFILE" ]; then AGENTPANEL_PROFILE="$2"; fi ;;
        AGENTPANEL_AUTH_HEADER)    if [ "$3" = "1" ] || [ -z "$AGENTPANEL_AUTH_HEADER" ]; then AGENTPANEL_AUTH_HEADER="$2"; fi ;;
        AGENTPANEL_EXTRA_HEADERS)  if [ "$3" = "1" ] || [ -z "$AGENTPANEL_EXTRA_HEADERS" ]; then AGENTPANEL_EXTRA_HEADERS="$2"; fi ;;
        AGENTPANEL_NO_AUTH)        if [ "$3" = "1" ] || [ -z "$AGENTPANEL_NO_AUTH" ]; then AGENTPANEL_NO_AUTH="$2"; fi ;;
        AGENTPANEL_MAX_TOKENS)     if [ "$3" = "1" ] || [ -z "$AGENTPANEL_MAX_TOKENS" ]; then AGENTPANEL_MAX_TOKENS="$2"; fi ;;
        AGENTPANEL_TEMPERATURE)    if [ "$3" = "1" ] || [ -z "$AGENTPANEL_TEMPERATURE" ]; then AGENTPANEL_TEMPERATURE="$2"; fi ;;
        AGENTPANEL_COST_PER_CALL)  if [ "$3" = "1" ] || [ -z "$AGENTPANEL_COST_PER_CALL" ]; then AGENTPANEL_COST_PER_CALL="$2"; fi ;;
        AGENTPANEL_TIMEOUT)        if [ "$3" = "1" ] || [ -z "$AGENTPANEL_TIMEOUT" ]; then AGENTPANEL_TIMEOUT="$2"; fi ;;
        AGENTPANEL_DAILY_BUDGET)   if [ "$3" = "1" ] || [ -z "$AGENTPANEL_DAILY_BUDGET" ]; then AGENTPANEL_DAILY_BUDGET="$2"; fi ;;
        AGENTPANEL_SERVICES)       if [ "$3" = "1" ] || [ -z "$AGENTPANEL_SERVICES" ]; then AGENTPANEL_SERVICES="$2"; fi ;;
    esac
}

# 只从受信任的本地环境文件读取白名单键，绝不打印内容
load_env_file() {
    _f="$1"; _force="${2:-0}"
    [ -r "$_f" ] || return 0
    while IFS='=' read -r _k _v || [ -n "$_k" ]; do
        case "$_k" in ''|\#*) continue ;; esac
        _v=$(printf '%s' "$_v" | sed -e 's/^["'"'"']//' -e 's/["'"'"']$//')
        cfg_set "$_k" "$_v" "$_force"
    done < "$_f"
}

init_paths() {
    DATA_DIR=$(detect_data_dir)
    APPROVAL_DIR="$DATA_DIR/approvals"
    mkdir -p "$DATA_DIR" "$APPROVAL_DIR" 2>/dev/null || die "无法创建数据目录: $DATA_DIR"
    chmod 700 "$DATA_DIR" "$APPROVAL_DIR" 2>/dev/null || true
    AUDIT_LOG="$DATA_DIR/audit.jsonl"
    COST_LOG="$DATA_DIR/cost.jsonl"
    MODEL_CONF="$DATA_DIR/model.env"

    # 进程环境变量快照（仅记录确实来自进程环境的）
    _ENV_API_BASE="$AGENTPANEL_API_BASE"; _ENV_MODEL="$AGENTPANEL_MODEL"
    _ENV_API_KEY="$AGENTPANEL_API_KEY"; _ENV_KEY_ENV="$AGENTPANEL_API_KEY_ENV"
    _ENV_PROFILE="$AGENTPANEL_PROFILE"; _ENV_AUTH="$AGENTPANEL_AUTH_HEADER"
    _ENV_EXTRA="$AGENTPANEL_EXTRA_HEADERS"; _ENV_NOAUTH="$AGENTPANEL_NO_AUTH"
    _ENV_BUDGET="$AGENTPANEL_DAILY_BUDGET"; _ENV_SERVICES="$AGENTPANEL_SERVICES"
    _ENV_COST="$AGENTPANEL_COST_PER_CALL"; _ENV_TIMEOUT="$AGENTPANEL_TIMEOUT"

    # 全局配置（低） -> 用户自定义 model.env（中，强制覆盖全局） -> 环境变量（高）
    load_env_file "/etc/agentpanel/env" 0
    load_env_file "$MODEL_CONF" 1
    [ -n "${_ENV_SET_BASE:-}" ] && AGENTPANEL_API_BASE="$_ENV_API_BASE"
    [ -n "${_ENV_SET_MODEL:-}" ] && AGENTPANEL_MODEL="$_ENV_MODEL"
    [ -n "${_ENV_SET_KEY:-}" ] && AGENTPANEL_API_KEY="$_ENV_API_KEY"
    [ -n "${_ENV_SET_KEY_ENV:-}" ] && AGENTPANEL_API_KEY_ENV="$_ENV_KEY_ENV"
    [ -n "${_ENV_SET_PROFILE:-}" ] && AGENTPANEL_PROFILE="$_ENV_PROFILE"
    [ -n "${_ENV_SET_AUTH:-}" ] && AGENTPANEL_AUTH_HEADER="$_ENV_AUTH"
    [ -n "${_ENV_SET_EXTRA:-}" ] && AGENTPANEL_EXTRA_HEADERS="$_ENV_EXTRA"
    [ -n "${_ENV_SET_NOAUTH:-}" ] && AGENTPANEL_NO_AUTH="$_ENV_NOAUTH"
    [ -n "${_ENV_SET_BUDGET:-}" ] && AGENTPANEL_DAILY_BUDGET="$_ENV_BUDGET"
    [ -n "${_ENV_SET_SERVICES:-}" ] && AGENTPANEL_SERVICES="$_ENV_SERVICES"
    [ -n "${_ENV_SET_COST:-}" ] && AGENTPANEL_COST_PER_CALL="$_ENV_COST"
    [ -n "${_ENV_SET_TIMEOUT:-}" ] && AGENTPANEL_TIMEOUT="$_ENV_TIMEOUT"
}

# ---------- 模型预设：仅作便利模板，全部走统一 OpenAI 兼容接口 ---------------
# 列格式：名称|说明|Base URL|默认模型|是否需要 Key
preset_list() {
    cat <<'EOF'
hy4|腾讯混元 TokenHub|https://tokenhub.tencentmaas.com/v1|hy4|yes
hy4-flash|腾讯混元轻量档|https://tokenhub.tencentmaas.com/v1|hy4-flash|yes
deepseek|DeepSeek 官方|https://api.deepseek.com/v1|deepseek-chat|yes
deepseek-reasoner|DeepSeek 推理模型|https://api.deepseek.com/v1|deepseek-reasoner|yes
openai|OpenAI 官方|https://api.openai.com/v1|gpt-4o-mini|yes
qwen|通义千问 DashScope|https://dashscope.aliyuncs.com/compatible-mode/v1|qwen-plus|yes
glm|智谱 GLM BigModel|https://open.bigmodel.cn/api/paas/v4|glm-4-flash|yes
kimi|月之暗面 Kimi|https://api.moonshot.cn/v1|moonshot-v1-8k|yes
doubao|火山方舟豆包|https://ark.cn-beijing.volces.com/api/v3|doubao-seed-1-6-250615|yes
siliconflow|硅基流动|https://api.siliconflow.cn/v1|Qwen/Qwen2.5-7B-Instruct|yes
ollama|Ollama 本地|http://127.0.0.1:11434/v1|qwen2.5:7b|no
lmstudio|LM Studio 本地|http://127.0.0.1:1234/v1|local-model|no
vllm|vLLM 本地|http://127.0.0.1:8000/v1|auto|no
custom|完全自定义|--|--|--
EOF
}

preset_field() {
    # preset_field <名称> <列号 1..5>
    preset_list | awk -F'|' -v n="$1" -v c="$2" '$1==n {print $c; exit}'
}

# 解析实际 Key：直接变量 > 指定环境变量名
resolve_api_key() {
    RESOLVED_KEY="$AGENTPANEL_API_KEY"
    if [ -z "$RESOLVED_KEY" ] && [ -n "$AGENTPANEL_API_KEY_ENV" ]; then
        case "$AGENTPANEL_API_KEY_ENV" in
            ''|*[!A-Za-z0-9_]*) RESOLVED_KEY='' ;;
            *) RESOLVED_KEY=$(eval "printf '%s' \"\${$AGENTPANEL_API_KEY_ENV:-}\"") ;;
        esac
    fi
}

has_llm() {
    [ "$AGENTPANEL_NO_AUTH" = "1" ] && return 0
    resolve_api_key
    [ -n "$RESOLVED_KEY" ] && return 0
    return 1
}

# ---------- 审计与计费（绝不记录 Key） --------------------------------------
json_str() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/	/ /g' | tr '\n' ' '
}

audit() {
    _action=$(json_str "$1")
    _detail=$(json_str "$2")
    printf '{"ts":"%s","action":"%s","detail":"%s","pid":%s}\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$_action" "$_detail" "$$" >> "$AUDIT_LOG" 2>/dev/null || true
}

cost_today() {
    [ -f "$COST_LOG" ] || { printf '0'; return; }
    _today=$(date '+%Y-%m-%d')
    awk -F'\t' -v d="$_today" '$1==d {s+=$2} END {printf "%.4f", s+0}' "$COST_LOG" 2>/dev/null || printf '0'
}

cost_add() {
    printf '%s\t%s\n' "$(date '+%Y-%m-%d')" "$1" >> "$COST_LOG" 2>/dev/null || true
}

# ---------- 系统采集（全部只读） --------------------------------------------
cpu_percent() {
    read -r _lbl _a _b _c _d _e _f _g _h _rest < /proc/stat 2>/dev/null || { printf '0.0'; return; }
    _idle1=$((_d + ${_e:-0}))
    _tot1=$((_a + _b + _c + _d + ${_e:-0} + ${_f:-0} + ${_g:-0} + ${_h:-0}))
    sleep 0.2
    read -r _lbl _a _b _c _d _e _f _g _h _rest < /proc/stat 2>/dev/null || { printf '0.0'; return; }
    _idle2=$((_d + ${_e:-0}))
    _tot2=$((_a + _b + _c + _d + ${_e:-0} + ${_f:-0} + ${_g:-0} + ${_h:-0}))
    _di=$((_idle2 - _idle1)); _dt=$((_tot2 - _tot1))
    if [ "$_dt" -gt 0 ]; then
        awk -v i="$_di" -v t="$_dt" 'BEGIN{printf "%.1f", (1 - i/t) * 100}'
    else
        printf '0.0'
    fi
}

mem_info() {
    awk '
        /^MemTotal:/ {t=$2}
        /^MemAvailable:/ {a=$2}
        /^MemFree:/ {if(!a) a=$2}
        END {
            if(t>0){ printf "%d %d %.1f", t/1024, a/1024, (t-a)*100/t }
            else print "0 0 0.0"
        }' /proc/meminfo 2>/dev/null || printf '0 0 0.0'
}

load_avg() {
    read -r _l1 _l2 _l3 _rest < /proc/loadavg 2>/dev/null || { printf '0 0 0'; return; }
    printf '%s %s %s' "$_l1" "$_l2" "$_l3"
}

cpu_cores() {
    getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || printf '1'
}

disk_list() {
    df -P -x tmpfs -x devtmpfs -x squashfs 2>/dev/null | awk 'NR>1 && $2>0 {gsub("%","",$5); printf "%s %s %s %s\n",$6,$5,$3,$2}'
}

running_services() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null | awk '{print $1}'
    else
        ps -eo comm= 2>/dev/null | sort -u
    fi
}

listen_ports() {
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | awk 'NR>1 {split($4,a,":"); print a[length(a)]}' | sort -n -u
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk 'NR>2 {split($4,a,":"); print a[length(a)]}' | sort -n -u
    fi
}

ssh_fail_count() {
    _n=""
    if command -v journalctl >/dev/null 2>&1; then
        _n=$(journalctl -u sshd -u ssh --since "24 hours ago" --no-pager 2>/dev/null | grep -ci 'failed password\|invalid user' || true)
    elif [ -r /var/log/auth.log ]; then
        _n=$(grep -ci 'failed password\|invalid user' /var/log/auth.log 2>/dev/null || true)
    elif [ -r /var/log/secure ]; then
        _n=$(grep -ci 'failed password\|invalid user' /var/log/secure 2>/dev/null || true)
    fi
    printf '%s' "${_n:-0}"
}

miner_processes() {
    ps -eo pid,comm,args 2>/dev/null |
        grep -Ei 'xmrig|kthreaddk|kinsing|cpuminer|ethminer|minerd|/tmp/\.sshd|/dev/shm/.*' |
        grep -v grep || true
}

cert_expiring() {
    command -v openssl >/dev/null 2>&1 || return 0
    _pems=""
    for _p in /etc/letsencrypt/live/*/fullchain.pem; do
        [ -r "$_p" ] && _pems="$_pems $_p"
    done
    for _p in $_pems; do
        _end=$(openssl x509 -in "$_p" -noout -enddate 2>/dev/null | cut -d= -f2)
        [ -n "$_end" ] || continue
        _ep=$(date -d "$_end" +%s 2>/dev/null) || continue
        _days=$(( (_ep - $(date +%s)) / 86400 ))
        if [ "$_days" -le "$AGENTPANEL_CERT_DAYS" ]; then
            printf '%s %s\n' "$_p" "$_days"
        fi
    done
}

# ---------- 规则引擎：本地判定，零 Token ------------------------------------
ALERTS=""
add_alert() { ALERTS="$ALERTS$1|$2|$3\n"; }

evaluate() {
    ALERTS=""
    _cpu=$(cpu_percent)
    set -- $(mem_info); _mem_total=$1; _mem_avail=$2; _mem_used=$3
    _l1=$(load_avg | awk '{print $1}'); _cores=$(cpu_cores)
    _load_ratio=$(awk -v l="$_l1" -v c="$_cores" 'BEGIN{printf "%.2f", (c>0? l/c : 0)}')

    ALERTS=$(awk -v c="$_cpu" -v w="$AGENTPANEL_MEM_WARN" -v m="$_mem_used" \
        -v lr="$_load_ratio" -v lf="$AGENTPANEL_LOAD_FACTOR" \
        -v dw="$AGENTPANEL_DISK_WARN" -v cd="$AGENTPANEL_CERT_DAYS" \
        -v disk="$(disk_list | tr '\n' ';')" \
        -v fails="$(ssh_fail_count)" \
        -v miner="$(miner_processes | tr '\n' ';')" \
        -v cert="$(cert_expiring | tr '\n' ';')" '
        function add(lv, msg, tip) { printf "%s|%s|%s\n", lv, msg, tip }
        BEGIN {
            if (c + 0 >= 85) add("WARN", "CPU 使用率 " c "% 偏高", "检查高占用进程: ps aux --sort=-%cpu | head");
            if (m + 0 >= w + 0) add("WARN", "内存使用率 " m "% 偏高", "检查内存占用: ps aux --sort=-%mem | head");
            if (lr + 0 >= lf + 0) add("WARN", "1 分钟负载 " lr " 核比超过阈值 " lf, "排查 I/O 等待或进程阻塞: top / iostat");
            n = split(disk, arr, ";");
            for (i = 1; i <= n; i++) {
                if (arr[i] == "") continue;
                split(arr[i], d, " ");
                if (d[2] + 0 >= dw + 0) add("WARN", "挂载点 " d[1] " 使用率 " d[2] "%", "清理日志或扩容: du -sh " d[1] "/* | sort -rh | head");
            }
            if (fails + 0 >= 20) add("WARN", "近 24 小时 SSH 失败 " fails " 次", "疑似暴力破解，建议 fail2ban/封禁来源 IP");
            if (miner != "") add("CRIT", "发现疑似挖矿进程", "立即隔离并核查进程路径与定时任务");
            if (cert != "") add("WARN", "存在 " cd " 天内到期证书", "续期证书并 reload Web 服务");
        }')
    _alerts_nl=$(printf '%s' "$ALERTS" | sed 's/$/\\n/')
    ALERTS="$_alerts_nl"
}

# ---------- 报告 ------------------------------------------------------------
cmd_check() {
    _quiet=0
    [ "${1:-}" = "--quiet" ] && _quiet=1
    evaluate
    if [ "$_quiet" = "1" ]; then
        if [ -n "$ALERTS" ]; then
            printf '%b' "$ALERTS" | while IFS='|' read -r _lv _msg _tip; do
                err "[$_lv] $_msg"
            done
        fi
        return 0
    fi

    set -- $(mem_info); _mt=$1; _ma=$2; _mu=$3
    printf '%s%s AgentPanel 巡检报告 %s\n' "$C_BLD" "$C_BLU" "$C_RST"
    hr
    printf '  主机     : %s (%s)\n' "$(hostname 2>/dev/null || printf 'unknown')" "$(uname -srm)"
    printf '  时间     : %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf '  CPU      : %s%%  (%s 核)\n' "$(cpu_percent)" "$(cpu_cores)"
    printf '  内存     : %s%%  (可用 %s MB / 共 %s MB)\n' "$_mu" "$_ma" "$_mt"
    printf '  负载     : %s  (1/5/15 分钟)\n' "$(load_avg)"
    hr
    say "  磁盘使用："
    disk_list | awk '{printf "    %-40s %5s%%  已用 %s / 共 %s\n",$1,$2,$3,$4}'
    hr
    say "  关键服务："
    _run=$(running_services | tr '\n' ' ')
    for _s in $AGENTPANEL_SERVICES; do
        case " $_run " in
            *" $_s "*) printf '    %s[运行中]%s %s\n' "$C_GRN" "$C_RST" "$_s" ;;
            *)          printf '    %s[未运行]%s %s\n' "$C_DIM" "$C_RST" "$_s" ;;
        esac
    done
    hr
    say "  监听端口：$(listen_ports | tr '\n' ' ')"
    printf '  24h SSH 失败：%s 次\n' "$(ssh_fail_count)"
    hr
    if [ -z "$ALERTS" ]; then
        ok "规则引擎判定：一切正常（本次巡检未调用大模型，Token 消耗 0）"
    else
        warn "规则引擎判定：发现 $(printf '%b' "$ALERTS" | grep -c '|') 项异常"
        printf '%b' "$ALERTS" | while IFS='|' read -r _lv _msg _tip; do
            [ -z "$_lv" ] && continue
            printf '    %s[%s]%s %s\n      %s建议：%s%s\n' "$C_YEL" "$_lv" "$C_RST" "$_msg" "$C_DIM" "$_tip" "$C_RST"
        done
    fi
    audit "check" "alerts=$(printf '%b' "$ALERTS" | grep -c '|')"
}

# ---------- 统一模型接口：OpenAI 兼容 /chat/completions ----------------------
# api_call <payload> <是否记账 0|1>；输出模型文本到 stdout
api_call() {
    _payload="$1"; _bill="$2"
    _budget=$(cost_today)
    if [ "$AGENTPANEL_DAILY_BUDGET" != "0" ] && \
       awk -v a="$_budget" -v b="$AGENTPANEL_DAILY_BUDGET" 'BEGIN{exit !(a>=b)}'; then
        die "今日估算费用已达上限 ¥$_budget / ¥$AGENTPANEL_DAILY_BUDGET，已触发预算熔断"
    fi
    command -v curl >/dev/null 2>&1 || die "缺少 curl，无法调用模型接口"

    resolve_api_key
    # 使用位置参数累积 curl 选项（POSIX sh 无数组）
    set -- -sS --max-time "$AGENTPANEL_TIMEOUT" -H "Content-Type: application/json"
    if [ "$AGENTPANEL_NO_AUTH" != "1" ] && [ -n "$RESOLVED_KEY" ]; then
        _hdr=$(printf '%s' "$AGENTPANEL_AUTH_HEADER" | sed "s|__KEY__|$RESOLVED_KEY|g")
        set -- "$@" -H "$_hdr"
    fi
    if [ -n "$AGENTPANEL_EXTRA_HEADERS" ]; then
        _old_ifs="$IFS"; IFS='|'
        for _eh in $AGENTPANEL_EXTRA_HEADERS; do
            [ -n "$_eh" ] && set -- "$@" -H "$_eh"
        done
        IFS="$_old_ifs"
    fi
    set -- "$@" -X POST -d "$_payload"

    _tmp=$(mktemp "${TMPDIR:-/tmp}/ap-resp.XXXXXX") || die "无法创建临时文件"
    _url="${AGENTPANEL_API_BASE%/}/chat/completions"
    _code=$(curl "$@" -o "$_tmp" -w '%{http_code}' "$_url" 2>/dev/null) || {
        rm -f "$_tmp"; die "模型请求失败或超时（${AGENTPANEL_TIMEOUT}s）: $_url"
    }
    if [ "$_code" != "200" ]; then
        _body=$(head -c 300 "$_tmp" 2>/dev/null)
        rm -f "$_tmp"
        die "模型接口返回 HTTP $_code: $_body"
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$_tmp" <<'PYEOF'
import json, sys, re
try:
    d = json.load(open(sys.argv[1], encoding='utf-8'))
    ch = (d.get('choices') or [])
    if not ch:
        print('[响应无 choices] ' + json.dumps(d, ensure_ascii=False)[:300]); sys.exit(0)
    msg = ch[0].get('message') or {}
    c = msg.get('content')
    if c is None:
        c = msg.get('reasoning_content') or ''
    if isinstance(c, list):
        c = ''.join(x.get('text', '') for x in c if isinstance(x, dict))
    print(str(c).strip())
except Exception as e:
    print('[解析响应失败] ' + str(e))
PYEOF
    else
        sed -n 's/.*"content"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_tmp" | head -1
    fi
    rm -f "$_tmp"
    [ "$_bill" = "1" ] && cost_add "$AGENTPANEL_COST_PER_CALL"
    return 0
}

llm_answer() {
    _q="$1"
    _ctx="主机名=$(hostname 2>/dev/null); CPU=$(cpu_percent)%; 内存=$(mem_info | awk '{print $3}')%; 负载=$(load_avg); 磁盘=$(disk_list | tr '\n' ';'); 监听端口=$(listen_ports | tr '\n' ','); 24h SSH失败=$(ssh_fail_count); 告警=$(printf '%b' "$ALERTS" | tr '\n' ';')"
    _payload=$(printf '{"model":"%s","temperature":%s,"max_tokens":%s,"messages":[{"role":"system","content":"你是 Linux 服务器运维助手。只基于给定只读指标诊断并给出建议，禁止要求用户执行破坏性命令；所有变更需人工审批。用简洁中文回答。"},{"role":"user","content":"服务器指标：%s\\n\\n用户问题：%s"}]}' \
        "$(json_str "$AGENTPANEL_MODEL")" "$AGENTPANEL_TEMPERATURE" "$AGENTPANEL_MAX_TOKENS" \
        "$(json_str "$_ctx")" "$(json_str "$_q")")
    api_call "$_payload" 1
    audit "ask" "mode=llm profile=$AGENTPANEL_PROFILE model=$AGENTPANEL_MODEL"
}

local_answer() {
    _q="$1"
    case "$_q" in
        *体检*|*健康*|*巡检*|*检查*) cmd_check ;;
        *磁盘*|*空间*|*容量*)
            say "磁盘使用情况："
            disk_list | awk '{printf "  %-40s %5s%%\n",$1,$2}' ;;
        *内存*|*RAM*)
            set -- $(mem_info)
            say "内存：已用 $3%，可用 $2 MB / 共 $1 MB" ;;
        *负载*|*CPU*|*卡顿*)
            say "CPU $(cpu_percent)%，负载 $(load_avg)（$(cpu_cores) 核）" ;;
        *服务*|*进程*)
            say "运行中服务：$(running_services | tr '\n' ' ' | cut -c1-400)" ;;
        *端口*|*防火墙*)
            say "监听端口：$(listen_ports | tr '\n' ' ')" ;;
        *日志*|*登录*|*安全*)
            say "近 24 小时 SSH 失败 $(ssh_fail_count) 次"
            _m=$(miner_processes)
            [ -n "$_m" ] && warn "发现疑似挖矿进程：$_m" || ok "未发现常见挖矿进程特征" ;;
        *证书*|*SSL*)
            _c=$(cert_expiring)
            [ -n "$_c" ] && warn "即将到期证书：$_c" || ok "未发现 $AGENTPANEL_CERT_DAYS 天内到期的 Let's Encrypt 证书" ;;
        *)
            say "我是本地规则模式的运维助手（未配置模型 Key / 未启用本地模型），可回答：体检、磁盘、内存、负载、服务、端口、日志安全、证书。"
            say "用 'model list' 查看预设，'model use <名称>' 或 'model set' 接入任意 OpenAI 兼容大模型。"
            say "提示：所有变更类操作一律先生成审批单，不会直接改动系统。" ;;
    esac
}

cmd_ask() {
    [ $# -ge 1 ] || die "用法: $0 ask \"<你的问题>\""
    _q="$*"
    evaluate >/dev/null
    if has_llm; then
        _reply=$(llm_answer "$_q") || exit 1
        say "$_reply"
    else
        audit "ask" "mode=local"
        local_answer "$_q"
    fi
}

# ---------- 模型管理：预设切换 + 完全自定义 ----------------------------------
cmd_model_list() {
    printf '%s%s 内置模型预设（仅便利模板，任意 OpenAI 兼容接口均支持）%s\n' "$C_BLD" "$C_BLU" "$C_RST"
    hr
    printf '  %-18s %-24s %-46s %-22s %s\n' "名称" "说明" "Base URL" "默认模型" "Key"
    preset_list | awk -F'|' '{printf "  %-18s %-24s %-46s %-22s %s\n",$1,$2,$3,$4,$5}'
    hr
    say "  切换预设：     $0 model use <名称> [--model <模型名>]"
    say "  完全自定义：   $0 model set --base <URL> --model <模型名> [选项]"
    say "  查看当前：     $0 model show   |   连通性测试： $0 model test"
}

write_model_conf() {
    # 将当前内存中的配置持久化到 $MODEL_CONF（权限 600，绝不含其他文件里的 Key）
    umask 077
    {
        printf 'AGENTPANEL_PROFILE=%s\n' "$AGENTPANEL_PROFILE"
        printf 'AGENTPANEL_API_BASE=%s\n' "$AGENTPANEL_API_BASE"
        printf 'AGENTPANEL_MODEL=%s\n' "$AGENTPANEL_MODEL"
        printf 'AGENTPANEL_NO_AUTH=%s\n' "$AGENTPANEL_NO_AUTH"
        printf 'AGENTPANEL_AUTH_HEADER=%s\n' "$AGENTPANEL_AUTH_HEADER"
        [ -n "$AGENTPANEL_API_KEY" ] && printf 'AGENTPANEL_API_KEY=%s\n' "$AGENTPANEL_API_KEY"
        [ -n "$AGENTPANEL_API_KEY_ENV" ] && printf 'AGENTPANEL_API_KEY_ENV=%s\n' "$AGENTPANEL_API_KEY_ENV"
        [ -n "$AGENTPANEL_EXTRA_HEADERS" ] && printf 'AGENTPANEL_EXTRA_HEADERS=%s\n' "$AGENTPANEL_EXTRA_HEADERS"
        [ -n "$AGENTPANEL_COST_PER_CALL" ] && printf 'AGENTPANEL_COST_PER_CALL=%s\n' "$AGENTPANEL_COST_PER_CALL"
    } > "$MODEL_CONF"
    chmod 600 "$MODEL_CONF"
}

cmd_model_use() {
    [ $# -ge 1 ] || die "用法: $0 model use <预设名> [--model <模型名>]"
    _preset="$1"; shift
    _base=$(preset_field "$_preset" 3) || die "未知预设: $_preset（用 '$0 model list' 查看）"
    [ -n "$_base" ] || die "未知预设: $_preset（用 '$0 model list' 查看）"
    if [ "$_preset" = "custom" ]; then
        die "custom 请用 '$0 model set --base <URL> --model <模型名>' 完整自定义"
    fi
    _def_model=$(preset_field "$_preset" 4)
    _need_key=$(preset_field "$_preset" 5)

    AGENTPANEL_PROFILE="$_preset"
    AGENTPANEL_API_BASE="$_base"
    AGENTPANEL_MODEL="$_def_model"
    if [ "$_need_key" = "no" ]; then AGENTPANEL_NO_AUTH=1
    else AGENTPANEL_NO_AUTH=0; fi
    AGENTPANEL_AUTH_HEADER="Authorization: Bearer __KEY__"

    # 支持 --model 覆盖默认模型名
    while [ $# -gt 0 ]; do
        case "$1" in
            --model) [ $# -ge 2 ] || die "--model 缺少参数"; AGENTPANEL_MODEL="$2"; shift 2 ;;
            *) die "未知选项: $1" ;;
        esac
    done
    write_model_conf
    ok "已切换到预设 $_preset（$AGENTPANEL_MODEL @ $AGENTPANEL_API_BASE）"
    if [ "$_need_key" != "no" ]; then
        say "  接下来设置密钥（任选其一，不会写入 model.env）："
        say "    export AGENTPANEL_API_KEY=你的密钥"
        say "    或 AGENTPANEL_API_KEY_ENV=你的环境变量名"
        say "    或写入 /etc/agentpanel/env"
    fi
    audit "model_use" "profile=$_preset model=$AGENTPANEL_MODEL"
}

cmd_model_set() {
    [ $# -ge 1 ] || die "用法: $0 model set --base <URL> --model <模型名> [选项]"
    _new_base=""; _new_model=""; _new_key=""; _new_key_env=""
    _new_auth=""; _new_extra=""; _new_noauth=""; _new_cost=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --base)          [ $# -ge 2 ] || die "--base 缺少参数"; _new_base="$2"; shift 2 ;;
            --model)         [ $# -ge 2 ] || die "--model 缺少参数"; _new_model="$2"; shift 2 ;;
            --key)           [ $# -ge 2 ] || die "--key 缺少参数"; _new_key="$2"; shift 2 ;;
            --key-env)       [ $# -ge 2 ] || die "--key-env 缺少参数"; _new_key_env="$2"; shift 2 ;;
            --auth-header)   [ $# -ge 2 ] || die "--auth-header 缺少参数"; _new_auth="$2"; shift 2 ;;
            --extra-headers) [ $# -ge 2 ] || die "--extra-headers 缺少参数"; _new_extra="$2"; shift 2 ;;
            --cost)          [ $# -ge 2 ] || die "--cost 缺少参数"; _new_cost="$2"; shift 2 ;;
            --no-auth)       _new_noauth="1"; shift ;;
            *) die "未知选项: $1" ;;
        esac
    done
    [ -n "$_new_base" ] || [ -n "$_new_model" ] || die "至少指定 --base 或 --model"
    case "$_new_base" in
        http://*|https://*) ;;
        "") ;;
        *) die "--base 须以 http:// 或 https:// 开头" ;;
    esac
    case "$_new_key_env" in
        ''|*[!A-Za-z0-9_]*) [ -z "$_new_key_env" ] || die "--key-env 只能包含字母数字下划线" ;;
    esac

    AGENTPANEL_PROFILE="custom"
    [ -n "$_new_base" ] && AGENTPANEL_API_BASE="$_new_base"
    [ -n "$_new_model" ] && AGENTPANEL_MODEL="$_new_model"
    [ -n "$_new_auth" ] && AGENTPANEL_AUTH_HEADER="$_new_auth"
    [ -n "$_new_extra" ] && AGENTPANEL_EXTRA_HEADERS="$_new_extra"
    [ -n "$_new_cost" ] && AGENTPANEL_COST_PER_CALL="$_new_cost"
    [ -n "$_new_noauth" ] && AGENTPANEL_NO_AUTH="1"
    if [ -n "$_new_key" ]; then
        AGENTPANEL_API_KEY="$_new_key"; AGENTPANEL_API_KEY_ENV=""; AGENTPANEL_NO_AUTH="0"
        warn "密钥已存入本地 $MODEL_CONF(600, 不进日志/仓库)，但命令行会留 shell 历史；更推荐 --key-env 或环境变量"
    fi
    [ -n "$_new_key_env" ] && { AGENTPANEL_API_KEY_ENV="$_new_key_env"; AGENTPANEL_NO_AUTH="0"; }
    write_model_conf
    ok "自定义模型已保存：$AGENTPANEL_MODEL @ $AGENTPANEL_API_BASE"
    say "  用 '$0 model test' 验证连通性"
    audit "model_set" "base=$AGENTPANEL_API_BASE model=$AGENTPANEL_MODEL"
}

cmd_model_show() {
    resolve_api_key
    say "当前模型配置（来源优先级：环境变量 > $MODEL_CONF > /etc/agentpanel/env > 内置默认）"
    hr
    printf '  预设     : %s\n' "$AGENTPANEL_PROFILE"
    printf '  Base URL : %s\n' "$AGENTPANEL_API_BASE"
    printf '  模型名   : %s\n' "$AGENTPANEL_MODEL"
    printf '  鉴权头   : %s\n' "$(printf '%s' "$AGENTPANEL_AUTH_HEADER" | sed 's/__KEY__/<KEY>/g')"
    [ -n "$AGENTPANEL_EXTRA_HEADERS" ] && printf '  附加头   : %s\n' "$AGENTPANEL_EXTRA_HEADERS"
    printf '  免鉴权   : %s\n' "$AGENTPANEL_NO_AUTH"
    printf '  单次估算 : ¥%s  |  日预算 ¥%s  |  今日 ¥%s\n' "$AGENTPANEL_COST_PER_CALL" "$AGENTPANEL_DAILY_BUDGET" "$(cost_today)"
    if [ "$AGENTPANEL_NO_AUTH" = "1" ]; then
        ok "本地免鉴权模式，可直接对话"
    elif [ -n "$RESOLVED_KEY" ]; then
        ok "密钥已配置（长度 ${#RESOLVED_KEY}，不显示明文）"
    else
        warn "未配置密钥，当前为本地规则模式（零 Token）"
    fi
    [ -f "$MODEL_CONF" ] && printf '  配置文件 : %s (600)\n' "$MODEL_CONF"
}

cmd_model_test() {
    has_llm || die "尚未配置密钥或免鉴权模式，无法测试（见 '$0 model show'）"
    _payload=$(printf '{"model":"%s","max_tokens":32,"messages":[{"role":"user","content":"只回复两个字：正常"}]}' \
        "$(json_str "$AGENTPANEL_MODEL")")
    info "测试 $AGENTPANEL_MODEL @ ${AGENTPANEL_API_BASE%/}/chat/completions ..."
    say "响应：$(api_call "$_payload" 0)"
    audit "model_test" "profile=$AGENTPANEL_PROFILE model=$AGENTPANEL_MODEL"
}

cmd_model() {
    [ $# -ge 1 ] || { cmd_model_show; return; }
    _sub="$1"; shift
    case "$_sub" in
        list) cmd_model_list ;;
        use)  cmd_model_use "$@" ;;
        set)  cmd_model_set "$@" ;;
        show) cmd_model_show ;;
        test) cmd_model_test ;;
        *) die "未知 model 子命令: $_sub（允许: list/use/set/show/test）" ;;
    esac
}

# ---------- 审批单：所有写操作先提单，人工放行才执行 -------------------------
is_forbidden() {
    case "$1" in
        *'rm -rf /'*|*'rm -fr /'*|*'mkfs'*|*'dd if='*|*'/etc/shadow'*|*'id_rsa'*|*'chmod 777 /'*|*'|sh'*|*'|bash'*|*'> /etc/'*) return 0 ;;
    esac
    printf '%s' "$1" | grep -Eiq '(curl|wget)[^;|]*\|[[:space:]]*(sh|bash)' && return 0
    return 1
}

cmd_propose() {
    [ $# -ge 2 ] || die "用法: $0 propose <restart-service|clean-logs> <参数>"
    _action="$1"; shift
    _arg="$*"
    if is_forbidden "$_arg"; then die "命中硬红线，拒绝生成审批单（该操作不可通过审批放行）"; fi
    _id="AP-$(date +%Y%m%d%H%M%S)-$$"
    case "$_action" in
        restart-service)
            _ok=0
            for _s in $AGENTPANEL_SERVICES; do [ "$_s" = "$_arg" ] && _ok=1; done
            [ "$_ok" = "1" ] || die "服务不在白名单: $_arg（白名单: $AGENTPANEL_SERVICES）"
            _risk="write" ;;
        clean-logs)
            valid_log_path "$_arg" || die "清理路径须在 /var/log 或 ./log 下，且不得包含 .."
            _risk="write" ;;
        *) die "不支持的审批动作: $_action（允许: restart-service, clean-logs）" ;;
    esac
    printf '{"id":"%s","action":"%s","arg":"%s","risk":"%s","status":"pending","created":"%s"}\n' \
        "$_id" "$_action" "$(json_str "$_arg")" "$_risk" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        > "$APPROVAL_DIR/$_id.json"
    chmod 600 "$APPROVAL_DIR/$_id.json"
    ok "已生成审批单 $_id（未执行）"
    say "  查看： $0 pending  |  放行： $0 approve $_id  |  拒绝： $0 deny $_id"
    audit "propose" "id=$_id action=$_action arg=$_arg"
}

list_approvals() {
    _want="${1:-pending}"
    _found=0
    for _f in "$APPROVAL_DIR"/*.json; do
        [ -f "$_f" ] || continue
        grep -q '"status":"'"$_want"'"' "$_f" || continue
        _found=1
        sed -n 's/.*"id":"\([^"]*\)".*"action":"\([^"]*\)","arg":"\([^"]*\)".*/  \1  \2  \3/p' "$_f"
    done
    [ "$_found" = "1" ] || say "  无 $_want 审批单"
}

approval_field() {
    sed -n 's/.*"'"$2"'":"\([^"]*\)".*/\1/p' "$1" | head -1
}

set_approval_status() {
    _f="$1"; _st="$2"
    sed -i "s/\"status\":\"[^\"]*\"/\"status\":\"$_st\"/" "$_f"
}

valid_log_path() {
    case "$1" in
        /var/log|/var/log/*|./log|./log/*) ;;
        *) return 1 ;;
    esac
    case "$1" in *'..'*) return 1 ;; esac
    return 0
}

cmd_approve() {
    [ $# -ge 1 ] || die "用法: $0 approve <审批单ID>"
    _f="$APPROVAL_DIR/$1.json"
    [ -f "$_f" ] || die "审批单不存在: $1"
    [ "$(approval_field "$_f" status)" = "pending" ] || die "审批单已处理: $1"
    _act=$(approval_field "$_f" action)
    _arg=$(approval_field "$_f" arg)
    if is_forbidden "$_arg"; then die "命中硬红线，拒绝执行"; fi
    case "$_act" in
        restart-service)
            _ok=0
            for _s in $AGENTPANEL_SERVICES; do [ "$_s" = "$_arg" ] && _ok=1; done
            [ "$_ok" = "1" ] || die "服务不在白名单"
            info "执行：systemctl restart $_arg"
            systemctl restart "$_arg" || err "重启失败: $_arg"
            ;;
        clean-logs)
            valid_log_path "$_arg" || die "路径不合法"
            info "执行：清理 $_arg 下 30 天前的普通日志"
            find "$_arg" -maxdepth 2 -type f -name '*.log' -mtime +30 -print -delete 2>/dev/null | head -20
            ;;
        *) die "未知动作" ;;
    esac
    set_approval_status "$_f" "approved"
    ok "审批单 $1 已放行"
    audit "approve" "id=$1 action=$_act arg=$_arg"
}

cmd_deny() {
    [ $# -ge 1 ] || die "用法: $0 deny <审批单ID>"
    _f="$APPROVAL_DIR/$1.json"
    [ -f "$_f" ] || die "审批单不存在: $1"
    set_approval_status "$_f" "denied"
    ok "审批单 $1 已拒绝"
    audit "deny" "id=$1"
}

# ---------- 诊断与部署 ------------------------------------------------------
cmd_doctor() {
    printf '%s%s AgentPanel 环境自检 %s\n' "$C_BLD" "$C_BLU" "$C_RST"
    hr
    cmd_model_show
    printf '  数据目录 : %s\n' "$DATA_DIR"
    printf '  运行身份 : %s (uid=%s)\n' "$(id -un)" "$(id -u)"
    printf '  超时     : %ss  |  每次最大 token: %s\n' "$AGENTPANEL_TIMEOUT" "$AGENTPANEL_MAX_TOKENS"
    for _c in curl openssl systemctl ss python3; do
        command -v "$_c" >/dev/null 2>&1 && printf '  %s[具备]%s %s\n' "$C_GRN" "$C_RST" "$_c" \
            || printf '  %s[缺失]%s %s\n' "$C_DIM" "$C_RST" "$_c"
    done
    hr
    if [ "${1:-}" = "--live" ]; then
        cmd_model_test
    fi
}

UNIT_FILE="/etc/systemd/system/agentpanel-check.service"
TIMER_FILE="/etc/systemd/system/agentpanel-check.timer"

cmd_install() {
    [ "$(id -u)" = "0" ] || die "install 需要 root 权限"
    command -v systemctl >/dev/null 2>&1 || die "未检测到 systemd，无法安装常驻巡检"
    _self=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
    chmod 755 "$_self"
    mkdir -p /usr/local/bin /etc/agentpanel
    cp "$_self" /usr/local/bin/agentpanel.sh
    chmod 755 /usr/local/bin/agentpanel.sh
    [ -f /etc/agentpanel/env ] || {
        cat > /etc/agentpanel/env <<'EOF'
# 任意 OpenAI 兼容大模型配置；留空则为零 Token 本地规则模式
# 可用 'agentpanel.sh model list' 查看预设，'model use/set' 一键生成配置
AGENTPANEL_API_KEY=
AGENTPANEL_API_BASE=https://tokenhub.tencentmaas.com/v1
AGENTPANEL_MODEL=hy4
EOF
        chmod 600 /etc/agentpanel/env
    }
    cat > "$UNIT_FILE" <<EOF
[Unit]
Description=AgentPanel.sh lightweight server check
After=network-online.target

[Service]
Type=oneshot
User=root
EnvironmentFile=-/etc/agentpanel/env
ExecStart=/usr/local/bin/agentpanel.sh check --quiet
EOF
    cat > "$TIMER_FILE" <<EOF
[Unit]
Description=Run AgentPanel.sh check every 30 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    ok "已安装 /usr/local/bin/agentpanel.sh 与 systemd timer（默认不启动）"
    say "  1) agentpanel.sh model list / model use <名称> / model set ... 选择任意大模型"
    say "  2) 编辑 /etc/agentpanel/env 填入密钥（可选，留空为零 Token 规则模式）"
    say "  3) systemctl enable --now agentpanel-check.timer"
    say "  4) agentpanel.sh model test && agentpanel.sh ask \"检查磁盘\""
    audit "install" "path=/usr/local/bin/agentpanel.sh"
}

cmd_uninstall() {
    [ "$(id -u)" = "0" ] || die "uninstall 需要 root 权限"
    systemctl stop agentpanel-check.timer 2>/dev/null || true
    systemctl disable agentpanel-check.timer 2>/dev/null || true
    rm -f "$UNIT_FILE" "$TIMER_FILE" /usr/local/bin/agentpanel.sh
    systemctl daemon-reload
    ok "已卸载服务与脚本（数据目录 $DATA_DIR 已保留，如需清除请手动删除）"
}

cmd_audit() {
    [ -f "$AUDIT_LOG" ] || { say "  暂无审计记录"; return; }
    tail -n "${1:-30}" "$AUDIT_LOG"
}

usage() {
    cat <<EOF
${C_BLD}AgentPanel.sh v$VERSION${C_RST} — 单文件 Shell 服务器运维 Agent

用法: $0 <命令> [参数]

  check [--quiet]          只读巡检并输出报告（--quiet 仅异常时输出）
  ask "<问题>"             对话问诊（配置了模型走大模型，否则本地规则）
  model list               列出内置模型预设（仅模板，支持任意自定义）
  model use <名称>         切换预设，可用 --model 覆盖模型名
  model set --base U ...   完全自定义接口（见下方示例）
  model show               查看当前模型配置（密钥脱敏）
  model test               实测当前模型连通性
  doctor [--live]          环境自检（--live 实测模型连通性）
  propose <动作> <参数>     生成变更审批单，不直接执行
  pending                  列出待审批单
  approve <ID>             人工放行审批单并执行白名单动作
  deny <ID>                拒绝审批单
  audit [行数]             查看审计日志（默认 30 行）
  install                  安装为 systemd 常驻巡检（需 root，默认不启动）
  uninstall                卸载常驻巡检（需 root，保留数据）
  help                     显示本帮助

自定义示例（任意 OpenAI 兼容接口，含自建网关/本地模型）：
  $0 model set --base https://api.example.com/v1 --model my-model --key-env MY_API_KEY
  $0 model set --base http://127.0.0.1:11434/v1 --model qwen2.5:7b --no-auth
  $0 model set --base https://gateway.local/v1 --model m --auth-header 'x-api-key: __KEY__' \\
     --extra-headers 'X-Tenant: ops|HTTP-Referer: https://example.com'

配置优先级：进程环境变量 > \$AGENTPANEL_DATA_DIR/model.env > /etc/agentpanel/env > 内置默认
EOF
}

# ---------- 入口 ------------------------------------------------------------
init_paths
case "${1:-help}" in
    check)     shift; cmd_check "$@" ;;
    ask)       shift; cmd_ask "$@" ;;
    model)     shift; cmd_model "$@" ;;
    doctor)    shift; cmd_doctor "$@" ;;
    propose)   shift; cmd_propose "$@" ;;
    pending)   say "待审批单："; list_approvals pending ;;
    approved)  say "已放行："; list_approvals approved ;;
    approve)   shift; cmd_approve "$@" ;;
    deny)      shift; cmd_deny "$@" ;;
    audit)     shift; cmd_audit "$@" ;;
    install)   shift; cmd_install "$@" ;;
    uninstall) shift; cmd_uninstall "$@" ;;
    version)   say "AgentPanel.sh v$VERSION" ;;
    help|-h|--help) usage ;;
    *) err "未知命令: $1"; usage; exit 2 ;;
esac
