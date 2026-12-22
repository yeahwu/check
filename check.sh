#!/usr/bin/env bash
#
# 流媒体 / AI 服务 IP 解锁检测
# 用法:  bash check.sh
#        LOG_FILE=check.log bash check.sh    # 同时把结果(无颜色)追加到日志

if [ -z "${BASH_VERSION:-}" ]; then
    echo "请使用 bash 运行: bash $0" >&2
    exit 1
fi

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
PLAIN='\033[0m'

BrowserUA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
LOG_FILE="${LOG_FILE:-}"
TIMEOUT=10

# Claude 不支持的国家/地区, 由官方支持列表反推 (2026-11-12 生效版)
# 官方列表中国家的属地(如波多黎各 PR)同样支持, 所以这里只列不支持的, 避免误判
# https://www.anthropic.com/legal/supported-regions
CLAUDE_UNSUPPORTED=" AF BY CN CU HK IR KP MM MO RU SY VE XK YE "

# Gemini 不支持的国家/地区, 同样由官方支持列表反推 (2026-12-22 核对), 页面用的是三位国家码
# 网页版和 API 的范围不同: 例如香港/澳门可以用网页版, 但不能用 AI Studio 和 API
# https://support.google.com/gemini/answer/13575153
# https://ai.google.dev/gemini-api/docs/available-regions
GEMINI_UNSUPPORTED=" AFG BLR BVT CHN CUB IRN PRK RUS SYR "
GEMINI_API_UNSUPPORTED=" AFG ATF BLR BVT CHN CUB GLP HKG IRN MAC MAF MMR MTQ MYT PRK PYF RUS SJM SXM "

# Copilot 官方只说明不支持中国大陆和受制裁市场, 没有给出完整名单
# https://support.microsoft.com/microsoft-copilot/supported-regions-and-languages-in-microsoft-copilot
COPILOT_UNSUPPORTED=" CN CU IR KP SY "

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/check.XXXXXX") || exit 1
trap 'rm -rf "$WORKDIR"' EXIT
trap 'exit 130' INT TERM
BODY="$WORKDIR/body"
HEAD="$WORKDIR/head"

# ---------- 公共函数 ----------

# report <名称> <颜色> <结果>
report() {
    printf " %-21s: %b%s%b\n" "$1" "$2" "$3" "$PLAIN"
    if [ -n "$LOG_FILE" ]; then
        printf " %-21s: %s\n" "$1" "$3" >> "$LOG_FILE"
    fi
}

# fetch <url> [额外 curl 参数...]
# 响应体写入 $BODY, 响应头写入 $HEAD, 并设置 HTTP_CODE / FINAL_URL / REDIRECT_URL
# 网络失败时返回非 0
fetch() {
    local url="$1" out rc
    shift
    : > "$BODY"
    : > "$HEAD"
    out=$(curl -s --max-time "$TIMEOUT" -A "$BrowserUA" -D "$HEAD" -o "$BODY" \
        -w '%{http_code}|%{url_effective}|%{redirect_url}' "$@" "$url" 2>/dev/null)
    rc=$?
    IFS='|' read -r HTTP_CODE FINAL_URL REDIRECT_URL <<< "$out"
    [ "$rc" -eq 0 ] && [ "$HTTP_CODE" != "000" ]
}

# trace_value <字段>: 从 Cloudflare /cdn-cgi/trace 的响应里取值
trace_value() {
    sed -n "s/^$1=//p" "$BODY" | tr -d '\r' | head -n 1
}

# Cloudflare 人机验证: 浏览器可以通过, 不代表 IP 被封
is_cf_challenge() {
    grep -qi '^cf-mitigated: *challenge' "$HEAD"
}

Next() {
    printf '%60s\n' '' | tr ' ' '-'
}

About() {
    echo ""
    echo " ========================================================= "
    echo " \                 Check.sh  Script                      / "
    echo " \                 v1.3.0 (2026-12-22)                   / "
    echo " \                 https://1024.day                      / "
    echo " ========================================================= "
    echo ""
}

# 只依赖 curl, 缺少时才安装
Install_dep() {
    command -v curl >/dev/null 2>&1 && return 0

    if [ "$(id -u)" -ne 0 ]; then
        echo "缺少 curl, 请先安装或使用 root 运行本脚本" >&2
        exit 1
    fi
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y && apt-get install -y curl ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache curl ca-certificates
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo "curl 安装失败, 请手动安装" >&2
        exit 1
    fi
}

# ---------- 检测项 ----------

# netflix_title <id>: 0=可观看 1=不可观看 2=网络失败 3=IP 被拒 4=其他异常
netflix_title() {
    fetch "https://www.netflix.com/title/$1" -L || return 2
    case "$HTTP_CODE" in
        200) grep -q 'og:video' "$BODY" && return 0; return 1 ;;
        404) return 1 ;;
        403) return 3 ;;
        *)   return 4 ;;
    esac
}

UnlockNetflixTest() {
    local name="Netflix" original licensed region

    netflix_title 81280792      # 自制剧
    original=$?
    case "$original" in
        2) report "$name" "$RED" "Network connection failed"; return ;;
        3) report "$name" "$RED" "No"; return ;;
        4) report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"; return ;;
    esac

    netflix_title 70143836      # 非自制剧
    licensed=$?
    case "$licensed" in
        2) report "$name" "$RED" "Network connection failed"; return ;;
        3|4) report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"; return ;;
    esac

    region=$(grep -oE '"requestCountry":\{[^}]*"id":"[A-Z]{2}"' "$BODY" | head -n 1 | sed 's/.*"id":"//; s/"//')
    region="${region:-Unknown}"

    if [ "$licensed" -eq 0 ]; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    elif [ "$original" -eq 0 ]; then
        report "$name" "$YELLOW" "Originals Only (Region: $region)"
    else
        report "$name" "$RED" "No"
    fi
}

UnlockYouTubePremiumTest() {
    local name="YouTube Premium" region

    # SOCS=CAI: 跳过欧盟地区的 Cookie 同意页
    if ! fetch "https://www.youtube.com/premium" -L -H "Accept-Language: en" -b "SOCS=CAI"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi

    region=$(grep -oE '"(countryCode|INNERTUBE_CONTEXT_GL)":"[A-Z]{2}"' "$BODY" | head -n 1 | cut -d'"' -f4)
    if [ -z "$region" ] && grep -q 'www\.google\.cn' "$BODY"; then
        region="CN"
    fi
    region="${region:-Unknown}"

    if [ "$region" = "CN" ] || grep -qi 'Premium is not available in your country' "$BODY"; then
        report "$name" "$RED" "No (Region: $region)"
    elif grep -qi 'ad-free' "$BODY"; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    else
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
    fi
}

# YouTube 视频实际由哪个缓存节点提供, 位置用机场码表示 (HKG=香港, KIX=大阪 ...)
# 响应首行形如 "<IP> => <节点名> ...", 只取节点名, 不输出 IP
YouTubeCDNTest() {
    local name="YouTube CDN" node isp="" iata=""

    if ! fetch "https://redirector.googlevideo.com/report_mapping?di=no"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi

    node=$(sed -n 's/^[^ ]* => \([A-Za-z0-9_-]*\).*/\1/p' "$BODY" | head -n 1)
    if [ -z "$node" ]; then
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
        return
    fi

    if [[ "$node" =~ ^nc([a-z]{3})[a-z]-[a-z]{2}$ ]]; then          # nchkga-as
        iata="${BASH_REMATCH[1]}"
    elif [[ "$node" =~ ^([a-z]{3})[0-9]+[a-z][0-9]+$ ]]; then       # lhr22s28
        iata="${BASH_REMATCH[1]}"
    elif [[ "$node" =~ ^(.+)-([a-z]{3})[0-9]+$ ]]; then             # 运营商缓存: ispname-abc1
        isp="${BASH_REMATCH[1]}"
        iata="${BASH_REMATCH[2]}"
    fi

    iata=$(printf '%s' "$iata" | tr '[:lower:]' '[:upper:]')
    isp=$(printf '%s' "$isp" | tr '[:lower:]' '[:upper:]')
    if [ -z "$iata" ]; then
        report "$name" "$YELLOW" "Unknown (Node: $node)"
    elif [ -n "$isp" ]; then
        report "$name" "$GREEN" "$iata (ISP: $isp)"
    else
        report "$name" "$GREEN" "$iata"
    fi
}

# bilibili_code <查询参数>: 把接口返回码写入 BILI_CODE
bilibili_code() {
    local session
    session=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    BILI_CODE=""
    fetch "https://api.bilibili.com/pgc/player/web/playurl?$1&qn=0&type=&otype=json&fourk=1&fnver=0&fnval=16&session=${session}&module=bangumi" -L || return 1
    BILI_CODE=$(grep -oE '"code":-?[0-9]+' "$BODY" | head -n 1 | cut -d: -f2)
}

UnlockBilibiliTest() {
    local name="BiliBili China" item

    for item in \
        "Mainland Only|avid=82846771&ep_id=307247" \
        "HongKong/Macau/Taiwan Only|avid=18281381&cid=29892777&ep_id=183799" \
        "Taiwan Only|avid=50762638&cid=100279344&ep_id=268176"; do
        if ! bilibili_code "${item#*|}"; then
            report "$name" "$RED" "Network connection failed"
            return
        fi
        case "$BILI_CODE" in
            0)      report "$name" "$GREEN" "Yes (Region: ${item%%|*})"; return ;;
            -10403) ;;      # 该地区不可观看, 继续测下一个
            *)      report "$name" "$RED" "Failed (HTTP $HTTP_CODE, code ${BILI_CODE:-none})"; return ;;
        esac
    done
    report "$name" "$RED" "No"
}

UnlockTiktokTest() {
    local name="TikTok" region

    if ! fetch "https://www.tiktok.com/" -L; then
        report "$name" "$RED" "Network connection failed"
        return
    fi
    case "$FINAL_URL" in
        */notfound*) report "$name" "$RED" "No"; return ;;
    esac

    region=$(grep -oE '"region":"[A-Z]{2}"' "$BODY" | head -n 1 | cut -d'"' -f4)
    if [ -n "$region" ]; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    elif grep -q 'SlardarWAF' "$BODY"; then
        # TikTok 随机下发的人机验证页, 与是否解锁无关
        report "$name" "$YELLOW" "Unknown (bot check, try again later)"
    else
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
    fi
}

UnlockiQiyiIntlTest() {
    local name="iQIYI International" region

    if ! fetch "https://www.iq.com/"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi

    region=$(sed -n 's/^[Ss]et-[Cc]ookie: *mod=\([A-Za-z]*\).*/\1/p' "$HEAD" | head -n 1 | tr '[:lower:]' '[:upper:]')
    [ "$region" = "NTW" ] && region="TW"

    if [ -n "$region" ]; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    else
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
    fi
}

UnlockChatGPTTest() {
    local name="ChatGPT" region

    if ! fetch "https://chatgpt.com/cdn-cgi/trace"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi
    region=$(trace_value loc)
    region="${region:-Unknown}"

    # 由 OpenAI 自己的接口判断地区, 不用维护国家列表
    if ! fetch "https://api.openai.com/compliance/cookie_requirements"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi
    if grep -q 'unsupported_country' "$BODY"; then
        report "$name" "$RED" "No (Region: $region)"
        return
    fi

    if ! fetch "https://chatgpt.com/"; then
        report "$name" "$RED" "Network connection failed"
    elif [ "$HTTP_CODE" = "403" ] && ! is_cf_challenge; then
        report "$name" "$RED" "IP is BLOCKED (Region: $region)"
    elif [ "$HTTP_CODE" = "200" ] || is_cf_challenge; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    else
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
    fi
}

UnlockClaudeTest() {
    local region

    # 1. Claude 看到的出口地区 (不输出 IP, 方便截图分享)
    if ! fetch "https://claude.ai/cdn-cgi/trace"; then
        report "Claude" "$RED" "Network connection failed"
    else
        region=$(trace_value loc)
        case "$region" in
            ""|XX|T1) region="Unknown" ;;      # XX=未知, T1=Tor
        esac
        report "Claude IP" "$PLAIN" "Region: $region"

        # 2. 网页版 claude.ai (不跟随跳转, 以便识别地区限制页)
        if ! fetch "https://claude.ai/"; then
            report "Claude" "$RED" "Network connection failed"
        elif [[ "$REDIRECT_URL" == *unavailable-in-region* ]]; then
            report "Claude" "$RED" "No (Region: $region)"
        elif [ "$HTTP_CODE" = "403" ] && ! is_cf_challenge; then
            report "Claude" "$RED" "IP is BLOCKED (Region: $region)"
        elif [ "$region" = "Unknown" ]; then
            report "Claude" "$RED" "Failed (region unknown)"
        elif [[ "$CLAUDE_UNSUPPORTED" == *" $region "* ]]; then
            report "Claude" "$RED" "No (Region: $region)"
        elif is_cf_challenge || [[ "$HTTP_CODE" == [23]?? ]]; then
            report "Claude" "$GREEN" "Yes (Region: $region)"
        else
            report "Claude" "$RED" "Failed (HTTP $HTTP_CODE)"
        fi
    fi

    # 3. API: 不带 Key 请求, 401 = 已到达鉴权层, 403 = 被拒绝
    if ! fetch "https://api.anthropic.com/v1/models" -H "anthropic-version: 2023-06-01"; then
        report "Claude API" "$RED" "Network connection failed"
    else
        case "$HTTP_CODE" in
            401) report "Claude API" "$GREEN" "Yes" ;;
            403) report "Claude API" "$RED" "No (HTTP 403)" ;;
            *)   report "Claude API" "$RED" "Failed (HTTP $HTTP_CODE)" ;;
        esac
    fi
}

UnlockGeminiTest() {
    local region

    # SOCS=CAI: 跳过欧盟地区的 Cookie 同意页
    if ! fetch "https://gemini.google.com/" -L -b "SOCS=CAI"; then
        report "Gemini" "$RED" "Network connection failed"
        report "Gemini API/AI Studio" "$RED" "Network connection failed"
        return
    fi

    region=$(grep -oE ',2,1,200,"[A-Z]{3}"' "$BODY" | head -n 1 | cut -d'"' -f2)
    if [ -z "$region" ]; then
        report "Gemini" "$RED" "Failed (HTTP $HTTP_CODE, region unknown)"
        report "Gemini API/AI Studio" "$RED" "Failed (HTTP $HTTP_CODE, region unknown)"
        return
    fi

    if [[ "$GEMINI_UNSUPPORTED" == *" $region "* ]]; then
        report "Gemini" "$RED" "No (Region: $region)"
    else
        report "Gemini" "$GREEN" "Yes (Region: $region)"
    fi
    # 不带有效 Key 时 API 不会返回地区错误, 只能按地区判断
    if [[ "$GEMINI_API_UNSUPPORTED" == *" $region "* ]]; then
        report "Gemini API/AI Studio" "$RED" "No (Region: $region)"
    else
        report "Gemini API/AI Studio" "$GREEN" "Yes (Region: $region)"
    fi
}

UnlockNotebookLMTest() {
    local name="NotebookLM"

    # 不跟随跳转: 不支持的地区会跳到 ?location=unsupported, 支持的地区跳到登录页或介绍页
    if ! fetch "https://notebooklm.google.com/"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi
    case "$HTTP_CODE|$REDIRECT_URL" in
        *location=unsupported*) report "$name" "$RED" "No" ;;
        200\|*|30?\|https://accounts.google.com/*|30?\|https://notebook*)
            report "$name" "$GREEN" "Yes" ;;
        *) report "$name" "$RED" "Failed (HTTP $HTTP_CODE)" ;;
    esac
}

UnlockCopilotTest() {
    local name="Microsoft Copilot" region

    if ! fetch "https://copilot.microsoft.com/c/api/user"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi

    region=$(grep -oE '"regionCode":"[A-Z]{2}"' "$BODY" | head -n 1 | cut -d'"' -f4)
    if [ -z "$region" ]; then
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE, region unknown)"
    elif [[ "$COPILOT_UNSUPPORTED" == *" $region "* ]]; then
        report "$name" "$RED" "No (Region: $region)"
    else
        report "$name" "$GREEN" "Yes (Region: $region)"
    fi
}

# cf_site_test <名称> <域名>
# 用于没有公布地区名单、且使用 Cloudflare 的网站: 以网站是否拒绝当前 IP 为准
cf_site_test() {
    local name="$1" host="$2" region

    if ! fetch "https://$host/cdn-cgi/trace"; then
        report "$name" "$RED" "Network connection failed"
        return
    fi
    region=$(trace_value loc)
    region="${region:-Unknown}"

    if ! fetch "https://$host/"; then
        report "$name" "$RED" "Network connection failed"
    elif is_cf_challenge || [[ "$HTTP_CODE" == [23]?? ]]; then
        report "$name" "$GREEN" "Yes (Region: $region)"
    elif [ "$HTTP_CODE" = "451" ]; then
        report "$name" "$RED" "No (Region: $region)"
    elif [ "$HTTP_CODE" = "403" ]; then
        report "$name" "$RED" "IP is BLOCKED (Region: $region)"
    else
        report "$name" "$RED" "Failed (HTTP $HTTP_CODE)"
    fi
}

StreamingMediaUnlockTest() {
    Install_dep
    [ -t 1 ] && clear
    About
    UnlockNetflixTest
    UnlockYouTubePremiumTest
    YouTubeCDNTest
    UnlockBilibiliTest
    UnlockTiktokTest
    UnlockiQiyiIntlTest
    UnlockChatGPTTest
    UnlockClaudeTest
    UnlockGeminiTest
    UnlockNotebookLMTest
    UnlockCopilotTest
    cf_site_test "Grok" "grok.com"
    cf_site_test "Perplexity" "www.perplexity.ai"
    cf_site_test "Poe" "poe.com"
}

StreamingMediaUnlockTest
Next
