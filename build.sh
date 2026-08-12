#!/usr/bin/env bash
#
# emby-crack 一键构建脚本
#
# 使用 Docker 中的 .NET SDK 交叉编译 emby-crack 的 amd64 / arm64 单文件二进制，
# 全程不需要在宿主机安装 .NET SDK，只需要一个可用的 Docker。
#
# 用法: ./build.sh [选项]
# 详见: ./build.sh --help
#
set -euo pipefail

# ---------------------------------------------------------------- 默认配置 ---

REPO_URL="https://github.com/guowanghushifu/docker-mods.git"
BRANCH="emby-crack"
SDK_IMAGE="mcr.microsoft.com/dotnet/sdk:9.0"
PROJECT_FILE="emby-crack.csproj"   # 用于校验源码目录是否正确
BINARY_NAME="emby-crack"           # publish 产物的文件名

# 通过 curl | bash 运行时没有脚本文件，退回当前目录
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
else
  SCRIPT_DIR="$(pwd)"
fi
OUTPUT_DIR="${SCRIPT_DIR}/dist"
NUGET_CACHE="${SCRIPT_DIR}/.cache/nuget"

SRC_DIR=""            # 留空表示从 REPO_URL 克隆
WORK_DIR=""           # 克隆目录，留空表示使用临时目录
ARCHES=()             # 留空表示 amd64 + arm64
KEEP_SRC=0
USE_CACHE=1
PULL_IMAGE=1
DRY_RUN=0

# amd64 / arm64 -> .NET RID
rid_for_arch() {
  case "$1" in
    amd64|x64|x86_64) echo "linux-x64" ;;
    arm64|aarch64)    echo "linux-arm64" ;;
    *) return 1 ;;
  esac
}

# 归一化架构名，产物文件名以此为后缀
normalize_arch() {
  case "$1" in
    amd64|x64|x86_64) echo "amd64" ;;
    arm64|aarch64)    echo "arm64" ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- 工具函数 ---

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'; C_BLUE=$'\033[34m'; C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_DIM=$'\033[2m'
else
  C_RESET=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_DIM=""
fi

log()   { printf '%s==>%s %s\n' "$C_BLUE"   "$C_RESET" "$*"; }
ok()    { printf '%s ok%s %s\n' "$C_GREEN"  "$C_RESET" "$*"; }
warn()  { printf '%s warn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()   { printf '%serror%s %s\n' "$C_RED"  "$C_RESET" "$*" >&2; exit 1; }
run_log() { printf '%s  $ %s%s\n' "$C_DIM" "$*" "$C_RESET"; }

usage() {
  cat <<EOF
emby-crack 一键构建脚本

用法:
  ./build.sh [选项]

选项:
  -a, --arch <amd64|arm64|all>  要构建的架构，可重复指定，默认 all
  -o, --output <dir>            产物输出目录，默认 ${OUTPUT_DIR}
  -s, --src <dir>               使用已有的源码目录（跳过 git clone）
  -w, --work-dir <dir>          克隆源码的目录，默认使用临时目录
  -r, --repo <url>              源码仓库地址，默认 ${REPO_URL}
  -b, --branch <name>           源码分支，默认 ${BRANCH}
  -i, --image <image>           构建用的 .NET SDK 镜像，默认 ${SDK_IMAGE}
  -k, --keep                    构建结束后保留克隆下来的源码
      --no-cache                不复用 NuGet 缓存目录
      --no-pull                 不执行 docker pull（离线 / 已有镜像时使用）
  -n, --dry-run                 只打印将要执行的命令，不实际构建
  -h, --help                    显示本帮助

示例:
  ./build.sh                          # 构建 amd64 和 arm64，产物在 ./dist
  ./build.sh -a arm64                 # 只构建 arm64
  ./build.sh -o .                     # 产物直接放在当前目录（与官方文档一致）
  ./build.sh -s /path/to/docker-mods  # 用本地已有源码构建

产物:
  <输出目录>/${BINARY_NAME}-amd64
  <输出目录>/${BINARY_NAME}-arm64
EOF
}

# 把路径转成绝对路径，不要求路径已存在
abspath() {
  case "$1" in
    .|./) pwd ;;
    /*)   printf '%s\n' "${1%/}" ;;
    *)    printf '%s\n' "$(pwd)/${1#./}" ;;
  esac
}

# 创建目录并返回绝对路径；--dry-run 时只算路径，不落盘
ensure_dir() {
  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p -- "$1" || die "无法创建目录: $1"
    (cd -- "$1" && pwd)
  else
    abspath "$1"
  fi
}

# 带指数退避的重试：retry <次数> <命令...>
retry() {
  local -i max=$1; shift
  local -i attempt=1 delay=2
  while true; do
    if "$@"; then return 0; fi
    if [ "$attempt" -ge "$max" ]; then
      return 1
    fi
    warn "命令失败，${delay}s 后重试（第 $((attempt + 1))/$max 次）: $*"
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
}

# 容器内以 root 运行会把产物写成 root 所有，这里统一改回当前用户
fix_ownership() {
  local target="$1"
  [ -e "$target" ] || return 0
  [ "$DRY_RUN" -eq 1 ] && return 0
  [ "$(id -u)" -eq 0 ] && return 0
  # 已经是当前用户就不用折腾
  if [ -O "$target" ] && [ -w "$target" ]; then
    local stray
    stray="$(find "$target" ! -user "$(id -u)" -print -quit 2>/dev/null || true)"
    [ -z "$stray" ] && return 0
  fi
  docker run --rm -v "${target}:/fixperm" --entrypoint /bin/sh "$SDK_IMAGE" \
    -c "chown -R $(id -u):$(id -g) /fixperm" >/dev/null 2>&1 ||
    warn "无法修正 ${target} 的文件属主，可能需要手动 sudo chown"
}

# ---------------------------------------------------------------- 参数解析 ---

while [ $# -gt 0 ]; do
  case "$1" in
    -a|--arch)
      [ $# -ge 2 ] || die "$1 需要一个参数"
      if [ "$2" = "all" ]; then
        ARCHES+=("amd64" "arm64")
      else
        normalize_arch "$2" >/dev/null || die "不支持的架构: $2（可选 amd64 / arm64 / all）"
        ARCHES+=("$(normalize_arch "$2")")
      fi
      shift 2 ;;
    -o|--output)    [ $# -ge 2 ] || die "$1 需要一个参数"; OUTPUT_DIR="$2"; shift 2 ;;
    -s|--src)       [ $# -ge 2 ] || die "$1 需要一个参数"; SRC_DIR="$2"; shift 2 ;;
    -w|--work-dir)  [ $# -ge 2 ] || die "$1 需要一个参数"; WORK_DIR="$2"; shift 2 ;;
    -r|--repo)      [ $# -ge 2 ] || die "$1 需要一个参数"; REPO_URL="$2"; shift 2 ;;
    -b|--branch)    [ $# -ge 2 ] || die "$1 需要一个参数"; BRANCH="$2"; shift 2 ;;
    -i|--image)     [ $# -ge 2 ] || die "$1 需要一个参数"; SDK_IMAGE="$2"; shift 2 ;;
    -k|--keep)      KEEP_SRC=1; shift ;;
    --no-cache)     USE_CACHE=0; shift ;;
    --no-pull)      PULL_IMAGE=0; shift ;;
    -n|--dry-run)   DRY_RUN=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) die "未知参数: $1（用 --help 查看用法）" ;;
  esac
done

[ ${#ARCHES[@]} -eq 0 ] && ARCHES=("amd64" "arm64")

# 去重，保持顺序
declare -a UNIQUE_ARCHES=()
for a in "${ARCHES[@]}"; do
  seen=0
  for u in "${UNIQUE_ARCHES[@]:-}"; do [ "$u" = "$a" ] && seen=1; done
  [ "$seen" -eq 0 ] && UNIQUE_ARCHES+=("$a")
done
ARCHES=("${UNIQUE_ARCHES[@]}")

# ---------------------------------------------------------------- 环境检查 ---

command -v docker >/dev/null 2>&1 || die "未找到 docker，请先安装 Docker: https://docs.docker.com/engine/install/"
if [ "$DRY_RUN" -eq 0 ] && ! docker info >/dev/null 2>&1; then
  die "无法连接 Docker daemon。请确认 Docker 已启动，且当前用户有权限（可尝试 sudo ./build.sh 或将用户加入 docker 组）"
fi

if [ -z "$SRC_DIR" ]; then
  command -v git >/dev/null 2>&1 || die "未找到 git，请先安装 git，或用 --src 指定已有源码目录"
fi

# ---------------------------------------------------------------- 准备源码 ---

CLONED=0
CLEANUP_DIR=""
SKIP_SRC_CHECK=0

cleanup() {
  if [ -n "$CLEANUP_DIR" ] && [ "$KEEP_SRC" -eq 0 ] && [ -d "$CLEANUP_DIR" ]; then
    fix_ownership "$CLEANUP_DIR"
    rm -rf -- "$CLEANUP_DIR"
  fi
}
trap cleanup EXIT

if [ -n "$SRC_DIR" ]; then
  [ -d "$SRC_DIR" ] || die "源码目录不存在: $SRC_DIR"
  SRC_DIR="$(cd -- "$SRC_DIR" && pwd)"
  log "使用本地源码: ${SRC_DIR}"
else
  if [ -n "$WORK_DIR" ]; then
    WORK_DIR="$(ensure_dir "$WORK_DIR")"
    SRC_DIR="${WORK_DIR}/docker-mods-${BRANCH}"
    [ -e "$SRC_DIR" ] && die "目标目录已存在: ${SRC_DIR}（请先删除，或改用 --src 直接使用它）"
  else
    SRC_DIR="$(mktemp -d -t emby-crack-src.XXXXXXXX)"
    rmdir -- "$SRC_DIR"
    CLEANUP_DIR="$SRC_DIR"
  fi

  log "克隆源码: ${REPO_URL} (分支 ${BRANCH}) -> ${SRC_DIR}"
  if [ "$DRY_RUN" -eq 1 ]; then
    run_log "git clone --depth 1 --branch ${BRANCH} ${REPO_URL} ${SRC_DIR}"
    SKIP_SRC_CHECK=1
  else
    retry 5 git clone --depth 1 --branch "$BRANCH" -- "$REPO_URL" "$SRC_DIR" ||
      die "克隆失败，请检查网络后重试"
  fi
  CLONED=1
fi

if [ "$SKIP_SRC_CHECK" -eq 0 ] && [ ! -f "${SRC_DIR}/${PROJECT_FILE}" ]; then
  die "在 ${SRC_DIR} 中没有找到 ${PROJECT_FILE}，这似乎不是 emby-crack 的源码目录"
fi

OUTPUT_DIR="$(ensure_dir "$OUTPUT_DIR")"

DOCKER_ENV=(-e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e DOTNET_NOLOGO=1 -e DOTNET_CLI_HOME=/tmp)
DOCKER_MOUNTS=(-v "${SRC_DIR}:/src")
if [ "$USE_CACHE" -eq 1 ]; then
  NUGET_CACHE="$(ensure_dir "$NUGET_CACHE")"
  DOCKER_MOUNTS+=(-v "${NUGET_CACHE}:/nuget")
  DOCKER_ENV+=(-e NUGET_PACKAGES=/nuget)
fi

# ------------------------------------------------------------------- 构建 ---

if [ "$PULL_IMAGE" -eq 1 ]; then
  log "拉取构建镜像: ${SDK_IMAGE}"
  if [ "$DRY_RUN" -eq 1 ]; then
    run_log "docker pull ${SDK_IMAGE}"
  else
    retry 4 docker pull "$SDK_IMAGE" || warn "镜像拉取失败，尝试使用本地已有镜像继续"
  fi
fi

declare -a BUILT=()

for arch in "${ARCHES[@]}"; do
  rid="$(rid_for_arch "$arch")"
  out_rel="output/${rid}"
  log "构建 ${arch} (${rid}) ..."

  docker_cmd=(docker run --rm "${DOCKER_MOUNTS[@]}" "${DOCKER_ENV[@]}" -w /src "$SDK_IMAGE"
    dotnet publish "$PROJECT_FILE" -c Release -r "$rid"
    --self-contained true
    -p:PublishSingleFile=true
    -p:EnableCompressionInSingleFile=true
    -o "$out_rel")

  if [ "$DRY_RUN" -eq 1 ]; then
    run_log "${docker_cmd[*]}"
    run_log "mv ${SRC_DIR}/${out_rel}/${BINARY_NAME} ${OUTPUT_DIR}/${BINARY_NAME}-${arch}"
    BUILT+=("${OUTPUT_DIR}/${BINARY_NAME}-${arch}")
    continue
  fi

  "${docker_cmd[@]}" || die "${arch} 构建失败"

  # 容器里是 root 写的文件，先把属主改回来再搬运
  fix_ownership "$SRC_DIR"

  produced="${SRC_DIR}/${out_rel}/${BINARY_NAME}"
  [ -f "$produced" ] || die "构建结束但没有找到产物: ${produced}"

  dest="${OUTPUT_DIR}/${BINARY_NAME}-${arch}"
  mv -f -- "$produced" "$dest"
  chmod +x -- "$dest"
  BUILT+=("$dest")
  ok "${arch} -> ${dest}"
done

# 源码目录里残留的 obj/bin/output 会让下次构建变慢也变脏，克隆模式下顺手清掉
if [ "$CLONED" -eq 1 ] && [ "$KEEP_SRC" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  rm -rf -- "${SRC_DIR}/output" "${SRC_DIR}/obj" "${SRC_DIR}/bin"
fi

# ------------------------------------------------------------------- 汇总 ---

echo
log "构建完成，产物如下:"
for f in "${BUILT[@]}"; do
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  %s\n' "$f"
    continue
  fi
  size="$(du -h -- "$f" | cut -f1)"
  printf '  %s  (%s)\n' "$f" "$size"
  if command -v file >/dev/null 2>&1; then
    printf '    %s%s%s\n' "$C_DIM" "$(file -b -- "$f")" "$C_RESET"
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    printf '    %ssha256: %s%s\n' "$C_DIM" "$(sha256sum -- "$f" | cut -d' ' -f1)" "$C_RESET"
  fi
done

if [ "$DRY_RUN" -eq 1 ]; then
  echo
  warn "以上为 --dry-run 输出，未实际执行构建"
fi

if [ "$KEEP_SRC" -eq 1 ] && [ "$CLONED" -eq 1 ]; then
  echo
  log "源码已保留: ${SRC_DIR}"
fi
