#!/usr/bin/env bash
#
# emby-crack 一键安装脚本（交互式）
#
# 适用场景：已经跑起来了 lscr.io/linuxserver/emby 容器，但 DOCKER_MODS 因为
# 容器内连不上 Docker Hub 而失效。本脚本绕过 mod-init，直接把破解二进制装进
# 容器的持久卷，并用 custom-cont-init.d 让它每次启动自动生效。
#
# 用法:
#   ./install.sh              交互式安装
#   ./install.sh --uninstall  卸载并还原
#   ./install.sh --help       查看全部选项
#
set -euo pipefail

# ---------------------------------------------------------------- 常量配置 ---

MOD_IMAGE="guowanghushifu/mods:emby-crack"
UPSTREAM_REPO="https://github.com/guowanghushifu/docker-mods.git"
UPSTREAM_BRANCH="emby-crack"
BUILD_SCRIPT_URL="https://raw.githubusercontent.com/SAGIRIxr/embyc/main/build.sh"
INIT_SCRIPT_NAME="99-emby-crack.sh"
AUTH_CONTAINER="emby-crack-auth"
AUTH_IMAGE="caddy:2-alpine"
AUTH_PORT_DEFAULT="8097"
AUTH_PROBE_PATH="/admin/service/registration/validateDevice"
FLAG_FILE="/app/emby/system/.emby-crack-install"
EMBY_DLL="/app/emby/system/Emby.Web.dll"
EMBY_JS="/app/emby/system/dashboard-ui/embypremiere/embypremiere.js"
TAG="# emby-crack"
TAG_DISABLED="# emby-crack-disabled"

GH_PROXY_PRESETS=("https://ghproxy.net/" "https://gh-proxy.com/")
HUB_PROXY_PRESETS=("docker.1ms.run" "docker.m.daocloud.io")

# 运行时状态
CONTAINER=""
CONFIG_DIR=""
ARCH=""
BIN_ARCH=""
COMPOSE_FILE=""
COMPOSE_SERVICE=""
CRACK_URL=""
GH_PROXY=""
HUB_PROXY=""
SOURCE_MODE="auto"      # auto | image | build
ACTION="install"
ASSUME_YES=0

NET_GITHUB="unknown"
NET_HUB="unknown"
NET_MCR="unknown"

TMP_DIR=""

# ---------------------------------------------------------------- 输出工具 ---

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'; C_BLUE=$'\033[34m'; C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'
else
  C_RESET=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_DIM=""; C_BOLD=""
fi

step()  { printf '\n%s==>%s %s%s%s\n' "$C_BLUE" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
dim()   { printf '%s    %s%s\n' "$C_DIM" "$*" "$C_RESET"; }
die()   { printf '%serror%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

cleanup() {
  [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf -- "$TMP_DIR"
  docker rm -f emby-crack-extract >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ---------------------------------------------------------------- 交互工具 ---
# 通过 curl | bash 运行时 stdin 是脚本本身，所有交互必须走 /dev/tty

TTY_OK=0
if [ -r /dev/tty ] && [ -w /dev/tty ]; then TTY_OK=1; fi

need_tty() {
  [ "$TTY_OK" -eq 1 ] && return 0
  die "本脚本需要交互式终端。若通过管道运行，请改成先下载再执行：
       curl -fsSL <url> -o install.sh && bash install.sh"
}

# ask <提示> <默认值>  -> 结果写入 REPLY_VALUE
ask() {
  local prompt="$1" default="${2:-}" answer
  need_tty
  if [ -n "$default" ]; then
    printf '%s [%s]: ' "$prompt" "$default" > /dev/tty
  else
    printf '%s: ' "$prompt" > /dev/tty
  fi
  IFS= read -r answer < /dev/tty || answer=""
  REPLY_VALUE="${answer:-$default}"
}

# ask_yn <提示> <y|n 默认>
ask_yn() {
  local prompt="$1" default="${2:-y}" answer
  need_tty
  local hint="[Y/n]"
  [ "$default" = "n" ] && hint="[y/N]"
  while true; do
    printf '%s %s ' "$prompt" "$hint" > /dev/tty
    IFS= read -r answer < /dev/tty || answer=""
    answer="${answer:-$default}"
    case "$answer" in
      [Yy]|[Yy][Ee][Ss]) return 0 ;;
      [Nn]|[Nn][Oo])     return 1 ;;
      *) printf '  请输入 y 或 n\n' > /dev/tty ;;
    esac
  done
}

# ask_choice <提示> <默认序号> <选项...>  -> 结果序号写入 REPLY_INDEX
ask_choice() {
  local prompt="$1" default="$2"; shift 2
  local options=("$@") i answer
  need_tty
  printf '%s\n' "$prompt" > /dev/tty
  for i in "${!options[@]}"; do
    printf '  %d) %s\n' "$((i + 1))" "${options[$i]}" > /dev/tty
  done
  while true; do
    printf '请选择 [%s]: ' "$default" > /dev/tty
    IFS= read -r answer < /dev/tty || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#options[@]}" ]; then
      REPLY_INDEX="$answer"
      return 0
    fi
    printf '  请输入 1-%d\n' "${#options[@]}" > /dev/tty
  done
}

# ---------------------------------------------------------------- 参数解析 ---

usage() {
  cat <<EOF
emby-crack 一键安装脚本

用法:
  ./install.sh [选项]

选项:
      --uninstall           卸载：移除破解文件与配置，重建容器还原 dll
      --doctor              只做诊断，收集现场信息，不改动任何东西
  -c, --container <name>    指定 emby 容器名（默认自动探测）
  -u, --url <url>           EMBY_CRACK_URL，跳过询问
      --gh-proxy <url>      GitHub 代理前缀，如 https://ghproxy.net/
      --hub-proxy <host>    Docker Hub 代理域名，如 docker.1ms.run
      --source <auto|image|build>
                            二进制来源：自动降级 / 只拉镜像 / 只本地编译，默认 auto
  -y, --yes                 已提供的参数不再二次确认（仍会问未提供的）
  -h, --help                显示帮助

示例:
  ./install.sh
  ./install.sh -u https://embycrack.example.com --hub-proxy docker.1ms.run
  ./install.sh --uninstall
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --uninstall)   ACTION="uninstall"; shift ;;
    --doctor)      ACTION="doctor"; shift ;;
    -c|--container) [ $# -ge 2 ] || die "$1 需要一个参数"; CONTAINER="$2"; shift 2 ;;
    -u|--url)      [ $# -ge 2 ] || die "$1 需要一个参数"; CRACK_URL="$2"; shift 2 ;;
    --gh-proxy)    [ $# -ge 2 ] || die "$1 需要一个参数"; GH_PROXY="$2"; shift 2 ;;
    --hub-proxy)   [ $# -ge 2 ] || die "$1 需要一个参数"; HUB_PROXY="$2"; shift 2 ;;
    --source)      [ $# -ge 2 ] || die "$1 需要一个参数"; SOURCE_MODE="$2"; shift 2 ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) die "未知参数: $1（用 --help 查看用法）" ;;
  esac
done

case "$SOURCE_MODE" in auto|image|build) ;; *) die "--source 只能是 auto / image / build" ;; esac

# ---------------------------------------------------------------- 环境探测 ---

preflight() {
  step "环境检查"
  command -v docker >/dev/null 2>&1 || die "未找到 docker"
  docker info >/dev/null 2>&1 || die "无法连接 Docker daemon，请用 root 运行，或确认 docker 已启动"
  ok "docker 可用"
}

# 找出 emby 容器
detect_container() {
  step "定位 emby 容器"

  if [ -n "$CONTAINER" ]; then
    docker inspect "$CONTAINER" >/dev/null 2>&1 || die "找不到容器: $CONTAINER"
  else
    local candidates=()
    while IFS=$'\t' read -r name image; do
      case "$image" in *emby*) candidates+=("$name") ;; esac
    done < <(docker ps -a --format '{{.Names}}\t{{.Image}}')

    if [ "${#candidates[@]}" -eq 0 ]; then
      warn "没有自动找到 emby 容器"
      ask "请输入 emby 容器名" ""
      CONTAINER="$REPLY_VALUE"
      [ -n "$CONTAINER" ] || die "未指定容器"
      docker inspect "$CONTAINER" >/dev/null 2>&1 || die "找不到容器: $CONTAINER"
    elif [ "${#candidates[@]}" -eq 1 ]; then
      CONTAINER="${candidates[0]}"
    else
      ask_choice "发现多个候选容器，请选择：" 1 "${candidates[@]}"
      CONTAINER="${candidates[$((REPLY_INDEX - 1))]}"
    fi
  fi
  ok "容器: ${CONTAINER}"

  local state
  state="$(docker inspect -f '{{.State.Running}}' "$CONTAINER")"
  if [ "$state" != "true" ]; then
    if ask_yn "容器当前未运行，是否现在启动？" y; then
      docker start "$CONTAINER" >/dev/null || die "启动容器失败"
      sleep 3
    else
      die "容器未运行，无法继续"
    fi
  fi
}

# 从容器里读出配置路径、架构、compose 信息
inspect_container() {
  step "读取容器信息"

  CONFIG_DIR="$(docker inspect -f \
    '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}' "$CONTAINER")"
  if [ -z "$CONFIG_DIR" ]; then
    warn "没有检测到 /config 的宿主机挂载"
    ask "请输入 /config 对应的宿主机目录" ""
    CONFIG_DIR="$REPLY_VALUE"
  fi
  [ -d "$CONFIG_DIR" ] || die "配置目录不存在: $CONFIG_DIR"
  ok "配置目录: ${CONFIG_DIR}"

  ARCH="$(docker exec "$CONTAINER" uname -m 2>/dev/null || echo "")"
  case "$ARCH" in
    x86_64)  BIN_ARCH="amd64" ;;
    aarch64) BIN_ARCH="arm64" ;;
    *) die "不支持的架构: ${ARCH:-未知}（只支持 x86_64 / aarch64）" ;;
  esac
  ok "架构: ${ARCH} -> emby-crack-${BIN_ARCH}"

  COMPOSE_FILE="$(docker inspect -f \
    '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$CONTAINER" 2>/dev/null || true)"
  COMPOSE_FILE="${COMPOSE_FILE%%,*}"   # 多个文件时只取第一个
  COMPOSE_SERVICE="$(docker inspect -f \
    '{{index .Config.Labels "com.docker.compose.service"}}' "$CONTAINER" 2>/dev/null || true)"
  if [ -n "$COMPOSE_FILE" ] && [ -f "$COMPOSE_FILE" ]; then
    ok "compose 文件: ${COMPOSE_FILE} (服务: ${COMPOSE_SERVICE})"
  else
    COMPOSE_FILE=""
    warn "没有找到 compose 文件（可能是 docker run 创建的），稍后只打印需要手动添加的配置"
  fi

  # 容器里已有的 EMBY_CRACK_URL 可以作为默认值
  if [ -z "$CRACK_URL" ]; then
    CRACK_URL="$(docker inspect -f \
      '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" | sed -n 's/^EMBY_CRACK_URL=//p' | head -1)"
    [ -n "$CRACK_URL" ] && dim "从容器环境变量读到 EMBY_CRACK_URL=${CRACK_URL}"
  fi
}

# 探测三个关键站点的连通性
probe_network() {
  step "网络连通性探测"

  local code
  code="$(curl -fsS -m 10 -o /dev/null -w '%{http_code}' \
    "https://raw.githubusercontent.com/" 2>/dev/null || echo "000")"
  if [ "$code" != "000" ]; then NET_GITHUB="ok"; else NET_GITHUB="fail"; fi

  # registry v2 探活返回 401 是正常的
  code="$(curl -fsS -m 10 -o /dev/null -w '%{http_code}' \
    "https://registry-1.docker.io/v2/" 2>/dev/null || echo "000")"
  case "$code" in 000) NET_HUB="fail" ;; *) NET_HUB="ok" ;; esac

  code="$(curl -fsS -m 10 -o /dev/null -w '%{http_code}' \
    "https://mcr.microsoft.com/v2/" 2>/dev/null || echo "000")"
  case "$code" in 000) NET_MCR="fail" ;; *) NET_MCR="ok" ;; esac

  local mark
  for pair in "GitHub:$NET_GITHUB" "Docker Hub:$NET_HUB" "mcr.microsoft.com:$NET_MCR"; do
    if [ "${pair##*:}" = "ok" ]; then mark="${C_GREEN}通${C_RESET}"; else mark="${C_RED}不通${C_RESET}"; fi
    printf '    %-22s %b\n' "${pair%:*}" "$mark"
  done
}

# ---------------------------------------------------------------- 交互问答 ---

configure() {
  step "配置"

  # --- GitHub 代理 ---
  if [ -z "$GH_PROXY" ]; then
    local def=1
    [ "$NET_GITHUB" = "fail" ] && def=2
    [ "$NET_GITHUB" = "fail" ] && dim "GitHub 不通，建议配置代理"
    ask_choice "GitHub 代理（用于下载源码 / 构建脚本）：" "$def" \
      "不使用" "${GH_PROXY_PRESETS[0]}" "${GH_PROXY_PRESETS[1]}" "自定义"
    case "$REPLY_INDEX" in
      1) GH_PROXY="" ;;
      2) GH_PROXY="${GH_PROXY_PRESETS[0]}" ;;
      3) GH_PROXY="${GH_PROXY_PRESETS[1]}" ;;
      4) ask "请输入代理前缀（以 / 结尾）" "https://ghproxy.net/"; GH_PROXY="$REPLY_VALUE" ;;
    esac
  fi
  [ -n "$GH_PROXY" ] && [ "${GH_PROXY: -1}" != "/" ] && GH_PROXY="${GH_PROXY}/"
  [ -n "$GH_PROXY" ] && ok "GitHub 代理: ${GH_PROXY}"

  # --- Docker Hub 代理 ---
  if [ -z "$HUB_PROXY" ] && [ "$SOURCE_MODE" != "build" ]; then
    local def=1
    [ "$NET_HUB" = "fail" ] && def=2
    [ "$NET_HUB" = "fail" ] && dim "Docker Hub 不通，建议配置代理（或改用本地编译）"
    ask_choice "Docker Hub 代理（用于拉取 mod 镜像）：" "$def" \
      "不使用" "${HUB_PROXY_PRESETS[0]}" "${HUB_PROXY_PRESETS[1]}" "自定义"
    case "$REPLY_INDEX" in
      1) HUB_PROXY="" ;;
      2) HUB_PROXY="${HUB_PROXY_PRESETS[0]}" ;;
      3) HUB_PROXY="${HUB_PROXY_PRESETS[1]}" ;;
      4) ask "请输入镜像加速域名（不带 https://）" "docker.1ms.run"; HUB_PROXY="$REPLY_VALUE" ;;
    esac
  fi
  HUB_PROXY="${HUB_PROXY#https://}"; HUB_PROXY="${HUB_PROXY#http://}"; HUB_PROXY="${HUB_PROXY%/}"
  [ -n "$HUB_PROXY" ] && ok "Docker Hub 代理: ${HUB_PROXY}"

  configure_auth
}

# 认证服务：用已有的，还是在本机起一个
configure_auth() {
  if [ -n "$CRACK_URL" ] && [ "$ASSUME_YES" -eq 1 ]; then
    CRACK_URL="${CRACK_URL%/}"
    ok "认证服务: ${CRACK_URL}"
    return 0
  fi

  local def=2
  [ -n "$CRACK_URL" ] && def=1

  ask_choice "认证服务（破解只是把 Emby 的验证请求转发过去，这个服务必须存在）：" "$def" \
    "填写已有的地址" "在本机部署一个（${AUTH_IMAGE} 容器，全自动）"

  if [ "$REPLY_INDEX" -eq 2 ]; then
    deploy_auth_service && return 0
    warn "本机部署失败，改为手动填写地址"
  fi

  while true; do
    ask "认证服务地址 EMBY_CRACK_URL" "$CRACK_URL"
    CRACK_URL="${REPLY_VALUE%/}"
    case "$CRACK_URL" in
      https://*|http://*) ;;
      *) warn "地址必须以 http:// 或 https:// 开头"; continue ;;
    esac

    if check_auth_url "$CRACK_URL"; then
      ok "认证服务可用: ${CRACK_URL}"
      return 0
    fi

    # 访问不通不一定是坏事：NAS 上用自己的域名常常因为回环 NAT 而访问不到
    warn "从本机访问 ${CRACK_URL} 失败"
    dim "如果这是你自己的域名，可能只是 NAS 回环（hairpin NAT）访问不到，外部其实是好的"
    ask_choice "怎么办？" 1 \
      "就用这个地址继续" "改为在本机部署一个" "重新输入地址"
    case "$REPLY_INDEX" in
      1) ok "认证服务: ${CRACK_URL}"; return 0 ;;
      2) deploy_auth_service && return 0
         warn "本机部署失败，请继续填写地址" ;;
      3) ;;
    esac
  done
}

# 探测一个地址是不是可用的认证服务
check_auth_url() {
  local url="$1" body
  body="$(curl -fsS -m 10 "${url}${AUTH_PROBE_PATH}" 2>/dev/null || echo "")"
  case "$body" in
    *resultCode*GOOD*) return 0 ;;
    "") return 1 ;;
    *) # 能连上但返回的不是预期内容，也当作可用，交给用户判断
       warn "地址能访问，但 ${AUTH_PROBE_PATH} 返回的内容不像认证服务"
       return 0 ;;
  esac
}

# 本机的局域网 IP
detect_lan_ip() {
  local ip=""
  ip="$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \([0-9.]\+\).*/\1/p' | head -1)"
  [ -z "$ip" ] && ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  printf '%s' "$ip"
}

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && { exec 3>&-; return 0; }
  return 1
}

# 在本机跑一个 Caddy 提供认证接口，成功则设置 CRACK_URL 并返回 0
deploy_auth_service() {
  step "部署本地认证服务"

  local port="$AUTH_PORT_DEFAULT"
  while true; do
    ask "监听端口" "$port"
    port="$REPLY_VALUE"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
      warn "端口不合法"; port="$AUTH_PORT_DEFAULT"; continue
    fi
    if port_in_use "$port" && ! docker ps -a --format '{{.Names}}' | grep -qx "$AUTH_CONTAINER"; then
      warn "端口 ${port} 已被占用"; continue
    fi
    break
  done

  # Emby 服务端和浏览器都要能访问这个地址，所以用局域网 IP 而不是 127.0.0.1
  local host; host="$(detect_lan_ip)"
  ask "访问地址（Emby 和浏览器都要能连上，有域名可以填域名）" "${host:-127.0.0.1}"
  host="$REPLY_VALUE"

  local url
  case "$host" in
    http://*|https://*) url="${host%/}" ;;
    *) url="http://${host}:${port}" ;;
  esac

  local auth_dir="${CONFIG_DIR}/emby-crack-auth"
  mkdir -p "$auth_dir"
  # 接口定义来自上游 README 的 Caddy 示例
  cat > "${auth_dir}/Caddyfile" <<'CADDYEOF'
:80 {
	@cors_preflight method OPTIONS

	header {
		Access-Control-Allow-Origin "{header.origin}"
		Vary Origin
		Access-Control-Expose-Headers "Authorization"
		Access-Control-Allow-Credentials "true"
	}

	handle @cors_preflight {
		header {
			Access-Control-Allow-Methods "GET, POST, PUT, PATCH, DELETE"
			Access-Control-Max-Age "3600"
		}
		respond "" 204
	}

	respond /admin/service/registration/validateDevice `{"cacheExpirationDays":3650,"message":"Device Valid","resultCode":"GOOD"}`

	respond /admin/service/registration/validate `{"featId":"MBSupporter","registered":true,"expDate":"2099-01-01","key":"114514"}`

	respond /admin/service/registration/getStatus `{"deviceStatus":"","planType":"Lifetime","subscriptions":{}}`

	respond /admin/service/appstore/register `{"featId":"","registered":true,"expDate":"2099-01-01","key":""}`

	respond /emby/Plugins/SecurityInfo `{"SupporterKey":"","IsMBSupporter":true}`
}
CADDYEOF
  ok "配置文件: ${auth_dir}/Caddyfile"

  local image="$AUTH_IMAGE"
  [ -n "$HUB_PROXY" ] && image="${HUB_PROXY}/library/${AUTH_IMAGE}"
  info "拉取 ${image}"
  if ! docker pull "$image" >/dev/null 2>&1; then
    warn "拉取 ${image} 失败（Docker Hub 不通？换个代理再试）"
    return 1
  fi

  docker rm -f "$AUTH_CONTAINER" >/dev/null 2>&1 || true
  if ! docker run -d \
      --name "$AUTH_CONTAINER" \
      --restart unless-stopped \
      -p "${port}:80" \
      -v "${auth_dir}/Caddyfile:/etc/caddy/Caddyfile:ro" \
      "$image" >/dev/null; then
    warn "启动认证服务容器失败"
    return 1
  fi

  sleep 3
  if ! check_auth_url "$url"; then
    warn "认证服务起来了但访问不通，看看日志: docker logs ${AUTH_CONTAINER}"
    if ask_yn "仍然使用 ${url}？" n; then
      CRACK_URL="$url"; return 0
    fi
    return 1
  fi

  CRACK_URL="$url"
  ok "认证服务已就绪: ${CRACK_URL}"
  dim "容器名 ${AUTH_CONTAINER}，开机自启，卸载时会一并清理"
  return 0
}

# ---------------------------------------------------------------- 取二进制 ---

# 从 mod 镜像里抠出二进制，成功返回 0
fetch_from_image() {
  local image="$MOD_IMAGE"
  [ -n "$HUB_PROXY" ] && image="${HUB_PROXY}/${MOD_IMAGE}"

  info "拉取 ${image}"
  if ! docker pull "$image" >/dev/null 2>&1; then
    warn "拉取失败: ${image}"
    return 1
  fi

  docker rm -f emby-crack-extract >/dev/null 2>&1 || true
  # mod 镜像是 FROM scratch，没有 entrypoint，create 时补一个占位命令
  if ! docker create --name emby-crack-extract "$image" /bin/true >/dev/null 2>&1; then
    warn "无法从镜像创建临时容器"
    return 1
  fi

  local rc=0
  docker cp "emby-crack-extract:/usr/local/bin/emby-crack-${BIN_ARCH}" \
    "${TMP_DIR}/emby-crack-${BIN_ARCH}" >/dev/null 2>&1 || rc=1
  docker rm -f emby-crack-extract >/dev/null 2>&1 || true

  if [ "$rc" -ne 0 ] || [ ! -s "${TMP_DIR}/emby-crack-${BIN_ARCH}" ]; then
    warn "从镜像中提取二进制失败"
    return 1
  fi
  ok "已从 mod 镜像提取 emby-crack-${BIN_ARCH}"
  return 0
}

# 本地编译，成功返回 0
fetch_from_build() {
  local build_sh="${TMP_DIR}/build.sh"
  local script_dir=""

  if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  fi

  if [ -n "$script_dir" ] && [ -f "${script_dir}/build.sh" ]; then
    cp -- "${script_dir}/build.sh" "$build_sh"
    dim "使用本地 build.sh"
  else
    info "下载构建脚本"
    if ! curl -fsSL -m 60 "${GH_PROXY}${BUILD_SCRIPT_URL}" -o "$build_sh"; then
      warn "构建脚本下载失败"
      return 1
    fi
  fi
  chmod +x "$build_sh"

  info "编译中，首次大约需要几分钟…"
  local repo="${GH_PROXY}${UPSTREAM_REPO}"
  if ! bash "$build_sh" -a "$BIN_ARCH" -o "$TMP_DIR" -r "$repo" -b "$UPSTREAM_BRANCH"; then
    warn "编译失败"
    return 1
  fi
  [ -s "${TMP_DIR}/emby-crack-${BIN_ARCH}" ] || { warn "编译结束但没有产物"; return 1; }
  ok "编译完成"
  return 0
}

obtain_binary() {
  step "获取破解二进制"
  case "$SOURCE_MODE" in
    image)
      fetch_from_image || die "拉取 mod 镜像失败。可以改用 --source build 本地编译" ;;
    build)
      fetch_from_build || die "本地编译失败" ;;
    auto)
      if ! fetch_from_image; then
        info "改为本地编译"
        fetch_from_build || die "两种方式都失败了。检查上面的报错，或换一个代理再试"
      fi ;;
  esac
}

# ---------------------------------------------------------------- 安装动作 ---

install_files() {
  step "安装文件"

  local bin_dst="${CONFIG_DIR}/emby-crack-${BIN_ARCH}"
  install -m 0755 "${TMP_DIR}/emby-crack-${BIN_ARCH}" "$bin_dst"
  ok "二进制: ${bin_dst}"

  # 这个目录在容器里同时是 /config/custom-cont-init.d（旧版路径）
  # 和 /custom-cont-init.d（新版路径，靠下面加的挂载），一份文件覆盖两种镜像
  local init_dir="${CONFIG_DIR}/custom-cont-init.d"
  mkdir -p "$init_dir"
  cat > "${init_dir}/${INIT_SCRIPT_NAME}" <<EOF
#!/usr/bin/with-contenv bash
# 由 emby-crack install.sh 生成，卸载请执行 install.sh --uninstall

if [ -f "${FLAG_FILE}" ]; then
    echo "[emby-crack] 已经打过补丁，跳过"
    exit 0
fi

export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1
# 地址在安装时选定，不跟随 compose 里可能过期的值；要换地址请重新执行 install.sh
export EMBY_CRACK_URL="${CRACK_URL}"

echo "[emby-crack] 使用认证服务 \${EMBY_CRACK_URL}"
chmod +x /config/emby-crack-${BIN_ARCH} 2>/dev/null || true

if /config/emby-crack-${BIN_ARCH}; then
    touch "${FLAG_FILE}"
    echo "[emby-crack] 补丁完成"
else
    echo "[emby-crack] 补丁失败，Emby 将以未破解状态启动"
fi
EOF
  chmod 0755 "${init_dir}/${INIT_SCRIPT_NAME}"
  ok "启动脚本: ${init_dir}/${INIT_SCRIPT_NAME}"
}

# 立刻在运行中的容器里打一次补丁，不用等重启
patch_now() {
  step "立即打补丁"

  if docker exec "$CONTAINER" test -f "$FLAG_FILE" 2>/dev/null; then
    if ask_yn "检测到已有补丁标记，是否强制重新打？" y; then
      docker exec "$CONTAINER" rm -f "$FLAG_FILE" >/dev/null 2>&1 || true
    else
      info "跳过"
      return 0
    fi
  fi

  local rc=0 out=""
  out="$(docker exec \
    -e "EMBY_CRACK_URL=${CRACK_URL}" \
    -e DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    "$CONTAINER" "/config/emby-crack-${BIN_ARCH}" 2>&1)" || rc=$?
  printf '%s\n' "$out"

  if [ "$rc" -eq 0 ]; then
    docker exec "$CONTAINER" touch "$FLAG_FILE" >/dev/null 2>&1 || true
    ok "补丁已应用"
    return 0
  fi

  # 破解工具只认原始文件：文件被上一次破解改过之后，它会直接抛异常
  if printf '%s' "$out" | grep -q '文件不含'; then
    warn "Emby 的文件已经被上一次破解改过了（里面是旧地址，不再是 mb3admin.com）"
    info "破解工具只能在原始文件上跑，需要重建容器把 /app/emby 还原成镜像里的样子。"
    info "重建不会动你的配置和媒体库（都在挂载卷里），只是重启一次 Emby。"
    if ask_yn "现在重建容器？" y; then
      recreate_container || return 1
      # 重建后 custom-cont-init.d 里的脚本会在启动时自动打补丁
      docker logs "$CONTAINER" 2>&1 | grep -i 'emby-crack' | tail -5 || true
      return 0
    fi
    dim "稍后手动执行: cd $(dirname -- "${COMPOSE_FILE:-.}") && docker compose down && docker compose up -d"
    return 1
  fi

  warn "补丁执行失败（退出码 ${rc}），上面是它的完整输出"
  return 1
}

# 重建容器，让 /app/emby 恢复成镜像里的原始状态
recreate_container() {
  if [ -z "$COMPOSE_FILE" ]; then
    warn "没有 compose 文件，请手动重建 emby 容器"
    return 1
  fi
  step "重建容器"
  (cd "$(dirname -- "$COMPOSE_FILE")" && docker compose -f "$COMPOSE_FILE" down) >/dev/null 2>&1 ||
    (cd "$(dirname -- "$COMPOSE_FILE")" && docker-compose -f "$COMPOSE_FILE" down) >/dev/null 2>&1 || true
  compose_up || return 1
  info "等待 Emby 启动…"
  local i
  for i in $(seq 1 30); do
    if docker exec "$CONTAINER" test -f "$EMBY_DLL" 2>/dev/null; then break; fi
    sleep 2
  done
  sleep 5
  ok "容器已重建"
}

verify() {
  step "验证"
  local host="${CRACK_URL#*://}"
  # 用文本文件判断，不用 dll：dll 里的字符串可能存在压缩资源里，grep 不到，
  # 数出 0 不代表没打补丁
  if docker exec "$CONTAINER" grep -aq -- "$host" "$EMBY_JS" 2>/dev/null; then
    ok "补丁已生效，Emby 的验证请求会打到 ${CRACK_URL}"
    return 0
  fi
  warn "没有在 Emby 的文件里找到 ${host}"
  local current
  current="$(docker exec "$CONTAINER" sh -c \
    "grep -ao 'https\\?://[a-zA-Z0-9.:_-]*' '$EMBY_JS' 2>/dev/null | sort -u | grep -v 'emby.media\\|stripe.com'" \
    2>/dev/null || true)"
  [ -n "$current" ] && dim "它现在指向: $(printf '%s' "$current" | tr '\n' ' ')"
  return 1
}

# ---------------------------------------------------------------- compose ---

# 剥掉本脚本以前加过的行，并还原被注释掉的原始行
strip_tags() {
  sed -e "/${TAG_DISABLED}\$/{s/^#//;s/  ${TAG_DISABLED}\$//}" \
      -e "/  ${TAG}\$/d" \
      "$1"
}

# 生成打补丁后的 compose 内容，写到 $1
# 先还原成未打补丁的样子再重新打，保证反复执行结果一致
render_compose_patch() {
  local out="$1"
  local base="${TMP_DIR}/compose.base"
  strip_tags "$COMPOSE_FILE" > "$base"
  awk -v service="$COMPOSE_SERVICE" \
      -v vol_line="${CONFIG_DIR}/custom-cont-init.d:/custom-cont-init.d:ro" \
      -v url="$CRACK_URL" \
      -v tag="$TAG" \
      -v tag_dis="$TAG_DISABLED" '
    function indent_of(s,   i) { match(s, /^[ ]*/); return RLENGTH }

    BEGIN { in_service = 0; svc_indent = -1; done_vol = 0; done_env = 0 }

    # 进入目标服务
    !in_service && $0 ~ "^[ ]*" service ":[ \r]*$" {
      in_service = 1; svc_indent = indent_of($0); print; next
    }

    # 离开目标服务（遇到同级或更浅的非空行）
    in_service && $0 !~ /^[ \r]*$/ && $0 !~ /^[ ]*#/ && indent_of($0) <= svc_indent {
      flush_missing()
      in_service = 0
    }

    # 服务里的 volumes: 块
    in_service && $0 ~ /^[ ]*volumes:[ \r]*$/ {
      print
      key_indent = indent_of($0)
      item_indent = key_indent + 2
      printf "%*s- %s  %s\n", item_indent, "", vol_line, tag
      done_vol = 1
      next
    }

    # 服务里的 environment: 块，需要区分列表式和映射式
    in_service && $0 ~ /^[ ]*environment:[ \r]*$/ {
      print
      env_key_indent = indent_of($0)
      pending_env = 1
      next
    }

    # environment: 的第一个子项，用来判断风格；判断完不吃掉这行，交给后面的规则
    pending_env {
      pending_env = 0
      if ($0 ~ /^[ \r]*$/ || indent_of($0) <= env_key_indent) {
        # 空的 environment 块
        style = "list"; env_indent = env_key_indent + 2
      } else {
        style = ($0 ~ /^[ ]*-[ ]/) ? "list" : "map"
        env_indent = indent_of($0)
      }
      emit_env()
      done_env = 1
    }

    # 失效的 DOCKER_MODS 和会被我们覆盖的旧变量，统统注释掉（卸载时可还原）
    in_service && $0 !~ /^[ ]*#/ &&
    ($0 ~ /DOCKER_MODS/ || $0 ~ /EMBY_CRACK_URL/ || $0 ~ /DOTNET_SYSTEM_GLOBALIZATION_INVARIANT/ ||
     $0 ~ /:\/custom-cont-init\.d/) {
      line = $0; sub(/\r$/, "", line)
      printf "#%s  %s\n", line, tag_dis
      next
    }

    { print }

    END { if (in_service) flush_missing() }

    function emit_env() {
      if (style == "list") {
        printf "%*s- EMBY_CRACK_URL=%s  %s\n", env_indent, "", url, tag
        printf "%*s- DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1  %s\n", env_indent, "", tag
      } else {
        printf "%*sEMBY_CRACK_URL: %s  %s\n", env_indent, "", url, tag
        printf "%*sDOTNET_SYSTEM_GLOBALIZATION_INVARIANT: \"1\"  %s\n", env_indent, "", tag
      }
    }

    # 服务块结束时补上缺失的键
    function flush_missing(   ind) {
      ind = svc_indent + 2
      if (!done_vol) {
        printf "%*svolumes:  %s\n", ind, "", tag
        printf "%*s- %s  %s\n", ind + 2, "", vol_line, tag
        done_vol = 1
      }
      if (!done_env) {
        printf "%*senvironment:  %s\n", ind, "", tag
        style = "list"; env_indent = ind + 2
        emit_env()
        done_env = 1
      }
    }
  ' "$base" > "$out"
}

# compose 里是否已经有挂载和当前这个地址（忽略注释行）
compose_config_ok() {
  local f="$1" live
  live="$(grep -v '^[[:space:]]*#' "$f" 2>/dev/null || true)"
  printf '%s' "$live" | grep -qF 'custom-cont-init.d:/custom-cont-init.d' || return 1
  printf '%s' "$live" | grep -qF "EMBY_CRACK_URL=${CRACK_URL}" && return 0
  printf '%s' "$live" | grep -qF "EMBY_CRACK_URL: ${CRACK_URL}" && return 0
  return 1
}

patch_compose() {
  step "持久化配置"

  local snippet
  snippet="$(cat <<EOF
${C_DIM}    volumes:
      - ${CONFIG_DIR}/custom-cont-init.d:/custom-cont-init.d:ro
    environment:
      - EMBY_CRACK_URL=${CRACK_URL}
      - DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1${C_RESET}
EOF
)"

  if [ -z "$COMPOSE_FILE" ] || [ -z "$COMPOSE_SERVICE" ]; then
    warn "没有可自动修改的 compose 文件"
    info "请手动往 emby 服务里加上这几行，否则容器重建后破解会失效："
    printf '%s\n' "$snippet"
    return 0
  fi

  local new="${TMP_DIR}/compose.new"
  if ! render_compose_patch "$new" || [ ! -s "$new" ]; then
    warn "自动改写 compose 失败，请手动添加："
    printf '%s\n' "$snippet"
    return 0
  fi

  # 不能只靠 diff 判断：要实打实地确认配置在文件里，而且地址是当前这个
  if compose_config_ok "$COMPOSE_FILE"; then
    ok "compose 已包含所需配置，无需修改"
    return 0
  fi

  if diff -q "$COMPOSE_FILE" "$new" >/dev/null 2>&1; then
    warn "compose 里缺少需要的配置，但自动改写没能产生任何变化"
    dim "可能是文件结构不常见（服务名 ${COMPOSE_SERVICE} 没匹配上）"
    info "请手动往 ${COMPOSE_SERVICE} 服务里加上这几行："
    printf '%s\n' "$snippet"
    return 0
  fi

  info "将对 ${COMPOSE_FILE} 做如下修改："
  echo
  if command -v diff >/dev/null 2>&1; then
    diff -u "$COMPOSE_FILE" "$new" | sed -n '3,$p' | sed 's/^/    /' || true
  fi
  echo

  if ! ask_yn "是否写入？（原文件会备份为 .bak）" y; then
    info "已跳过。手动添加的话是这几行："
    printf '%s\n' "$snippet"
    return 0
  fi

  cp -- "$COMPOSE_FILE" "${COMPOSE_FILE}.bak"
  cp -- "$new" "$COMPOSE_FILE"
  ok "已写入，备份: ${COMPOSE_FILE}.bak"

  if ! compose_config_ok "$COMPOSE_FILE"; then
    warn "写完之后仍然没检测到需要的配置，请手动核对："
    printf '%s\n' "$snippet"
  fi

  if ask_yn "是否立即重建容器让配置生效？" y; then
    compose_up
  else
    dim "记得之后手动执行: docker compose -f ${COMPOSE_FILE} up -d"
  fi
}

compose_up() {
  local dir; dir="$(dirname -- "$COMPOSE_FILE")"
  if docker compose version >/dev/null 2>&1; then
    (cd "$dir" && docker compose -f "$COMPOSE_FILE" up -d) || warn "docker compose up 失败，请手动执行"
  elif command -v docker-compose >/dev/null 2>&1; then
    (cd "$dir" && docker-compose -f "$COMPOSE_FILE" up -d) || warn "docker-compose up 失败，请手动执行"
  else
    warn "没找到 docker compose 命令，请手动重建容器"
    return 1
  fi
  sleep 5
}

# ---------------------------------------------------------------- 卸载动作 ---

do_uninstall() {
  preflight
  detect_container
  inspect_container

  step "卸载"

  local init_file="${CONFIG_DIR}/custom-cont-init.d/${INIT_SCRIPT_NAME}"
  if [ -f "$init_file" ]; then
    rm -f -- "$init_file"; ok "已删除 ${init_file}"
  fi
  for a in amd64 arm64; do
    if [ -f "${CONFIG_DIR}/emby-crack-${a}" ]; then
      rm -f -- "${CONFIG_DIR}/emby-crack-${a}"; ok "已删除 ${CONFIG_DIR}/emby-crack-${a}"
    fi
  done

  if docker ps -a --format '{{.Names}}' | grep -qx "$AUTH_CONTAINER"; then
    if ask_yn "是否删除本地认证服务容器 ${AUTH_CONTAINER}？" y; then
      docker rm -f "$AUTH_CONTAINER" >/dev/null 2>&1 || true
      rm -rf -- "${CONFIG_DIR}/emby-crack-auth"
      ok "已删除 ${AUTH_CONTAINER}"
    fi
  fi

  if [ -n "$COMPOSE_FILE" ] && [ -f "$COMPOSE_FILE" ] && grep -q -- "$TAG" "$COMPOSE_FILE"; then
    if ask_yn "是否从 ${COMPOSE_FILE} 移除本脚本加过的配置？" y; then
      cp -- "$COMPOSE_FILE" "${COMPOSE_FILE}.bak"
      strip_tags "${COMPOSE_FILE}.bak" > "$COMPOSE_FILE"
      ok "已清理，备份: ${COMPOSE_FILE}.bak"
    fi
  fi

  step "还原 Emby"
  info "dll 的修改在容器可写层，重建容器即可还原"
  if [ -n "$COMPOSE_FILE" ]; then
    if ask_yn "现在重建容器？" y; then
      (cd "$(dirname -- "$COMPOSE_FILE")" && docker compose -f "$COMPOSE_FILE" down) >/dev/null 2>&1 || true
      compose_up
      ok "已重建"
    else
      dim "记得手动执行: docker compose -f ${COMPOSE_FILE} down && docker compose -f ${COMPOSE_FILE} up -d"
    fi
  else
    dim "请手动重建 emby 容器（docker rm -f 后重新 run）"
  fi

  step "卸载完成"
}

# ------------------------------------------------------------------- 主流程 ---

do_install() {
  preflight
  detect_container
  inspect_container
  probe_network
  configure

  TMP_DIR="$(mktemp -d -t emby-crack-install.XXXXXXXX)"

  obtain_binary
  install_files
  patch_compose

  # compose 重建过容器的话，启动脚本已经自动跑过了，这里再确认一次
  if ! verify >/dev/null 2>&1; then
    patch_now || true
    verify || true
  else
    verify
  fi

  step "完成"
  cat <<EOF
    接下来：
      1. 打开 Emby 后台 -> 设置 -> Emby Premiere
      2. 随便填一个 key 提交，激活请求会打到 ${CRACK_URL}

    常用命令：
      查看日志    docker logs ${CONTAINER} 2>&1 | grep -i emby-crack
      重新打补丁  docker exec ${CONTAINER} rm -f ${FLAG_FILE} && docker restart ${CONTAINER}
      卸载还原    ./install.sh --uninstall
EOF
}

# ---------------------------------------------------------------- 诊断模式 ---
# 只读，不改任何东西。输出整段贴出来即可定位问题。
# 只打印 emby 这一个服务的配置段，不会带出 compose 里其它服务的内容。

d_sec()  { printf '\n----- %s\n' "$*"; }
d_run()  { printf '$ %s\n' "$*"; eval "$@" 2>&1 | sed 's/^/  /' || true; }

do_doctor() {
  preflight
  detect_container
  inspect_container

  step "诊断报告（以下整段贴出来）"

  d_sec "基本信息"
  printf '  docker: %s\n' "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 未知)"
  printf '  容器:   %s\n' "$CONTAINER"
  printf '  镜像:   %s\n' "$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null)"
  printf '  架构:   %s -> %s\n' "$ARCH" "$BIN_ARCH"
  printf '  config: %s\n' "$CONFIG_DIR"
  printf '  compose:%s (服务 %s)\n' "${COMPOSE_FILE:-无}" "${COMPOSE_SERVICE:-无}"

  d_sec "容器环境变量（只列相关的）"
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" 2>/dev/null |
    grep -E 'EMBY_CRACK_URL|DOCKER_MODS|DOTNET_SYSTEM_GLOBALIZATION|^PUID|^PGID' |
    sed 's/^/  /' || echo "  (无)"

  d_sec "容器挂载"
  docker inspect -f '{{range .Mounts}}  {{.Source}} -> {{.Destination}} {{if .RW}}rw{{else}}ro{{end}}
{{end}}' "$CONTAINER" 2>/dev/null || true

  if [ -n "$COMPOSE_FILE" ] && [ -f "$COMPOSE_FILE" ]; then
    d_sec "compose 文件"
    if head -1 "$COMPOSE_FILE" | grep -q $'\r'; then
      printf '  行尾: CRLF（Windows 风格）\n'
    else
      printf '  行尾: LF\n'
    fi
    printf '  %s 服务段:\n' "$COMPOSE_SERVICE"
    awk -v service="$COMPOSE_SERVICE" '
      function indent_of(s) { match(s, /^[ ]*/); return RLENGTH }
      !ins && $0 ~ "^[ ]*" service ":[ \r]*$" { ins=1; si=indent_of($0); print "    " $0; next }
      ins && $0 !~ /^[ \r]*$/ && $0 !~ /^[ ]*#/ && indent_of($0) <= si { ins=0 }
      ins { print "    " $0 }
    ' "$COMPOSE_FILE" | cat -A | sed 's/\$$//'
  fi

  d_sec "宿主机上的文件"
  d_run "ls -la '$CONFIG_DIR' | grep -E 'emby-crack|custom-cont-init' || echo '(没有相关文件)'"
  d_run "ls -la '$CONFIG_DIR/custom-cont-init.d' 2>/dev/null || echo '(目录不存在)'"

  d_sec "容器内的文件"
  d_run "docker exec '$CONTAINER' ls -la /custom-cont-init.d 2>&1 || true"
  d_run "docker exec '$CONTAINER' ls -la /config/custom-cont-init.d 2>&1 || true"
  d_run "docker exec '$CONTAINER' ls -la '/config/emby-crack-$BIN_ARCH' 2>&1 || true"
  d_run "docker exec '$CONTAINER' test -f '$FLAG_FILE' && echo '补丁标记: 存在' || echo '补丁标记: 不存在'"

  d_sec "已安装的配置"
  local installed=""
  if [ -f "${CONFIG_DIR}/custom-cont-init.d/${INIT_SCRIPT_NAME}" ]; then
    installed="$(sed -n 's/^export EMBY_CRACK_URL="\(.*\)"$/\1/p' \
      "${CONFIG_DIR}/custom-cont-init.d/${INIT_SCRIPT_NAME}" 2>/dev/null | head -1)"
    printf '  启动脚本里记录的地址: %s\n' "${installed:-读取失败}"
  else
    printf '  (启动脚本不存在，没装过或已卸载)\n'
  fi
  [ -n "$CRACK_URL" ] && printf '  本次命令行指定的地址: %s\n' "$CRACK_URL"

  local check_url="${installed:-$CRACK_URL}"

  d_sec "Emby 文件当前指向哪个地址"
  printf '  embypremiere.js 里出现的地址（这个最准）:\n'
  d_run "docker exec '$CONTAINER' sh -c \"grep -ao 'https\\?://[a-zA-Z0-9.:_-]*' '$EMBY_JS' 2>/dev/null | sort -u\" || true"
  printf '  dll 里的计数（仅供参考，字符串可能在压缩资源里 grep 不到）:\n'
  d_run "docker exec '$CONTAINER' grep -ac 'mb3admin.com' '$EMBY_DLL' 2>&1 || true"
  if [ -n "$check_url" ]; then
    d_run "docker exec '$CONTAINER' grep -ac '${check_url#*://}' '$EMBY_DLL' 2>&1 || true"
  fi

  d_sec "认证服务"
  if [ -n "$(docker ps -aq --filter "name=^${AUTH_CONTAINER}$" 2>/dev/null)" ]; then
    d_run "docker ps -a --filter 'name=^${AUTH_CONTAINER}\$' --format '{{.Names}} {{.Status}} {{.Ports}}'"
  else
    printf '  (没有本地认证服务容器)\n'
  fi
  if [ -n "$check_url" ]; then
    printf '  探测 %s\n' "$check_url"
    printf '  从宿主机访问:\n'
    d_run "curl -sS -m 8 -o /dev/null -w '  HTTP %{http_code}\n' '${check_url}${AUTH_PROBE_PATH}' || true"
    printf '  从 emby 容器内访问:\n'
    d_run "docker exec '$CONTAINER' curl -sS -m 8 '${check_url}${AUTH_PROBE_PATH}' || true"
  fi

  d_sec "Emby 启动日志（相关部分，最后 30 行）"
  docker logs "$CONTAINER" 2>&1 |
    grep -i -E 'emby-crack|mod-init|custom-init|custom-cont|deprecat' |
    tail -30 | sed 's/^/  /' || echo "  (无相关日志)"

  step "报告结束"
}

case "$ACTION" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  doctor)    do_doctor ;;
esac
