# emby-crack 一键构建脚本

用一条命令，把 [guowanghushifu/docker-mods (emby-crack 分支)](https://github.com/guowanghushifu/docker-mods/tree/emby-crack)
的源码拉下来，在 Docker 里交叉编译出 **amd64** 和 **arm64** 两个自包含单文件二进制。

宿主机不需要安装 .NET SDK，只要有 Docker 和 git 即可；arm64 版本是交叉编译产出的，
**不需要 qemu / binfmt**，在 x86 机器上也能直接构建。

## 快速开始

```bash
git clone https://github.com/SAGIRIxr/embyc.git
cd embyc
./build.sh
```

产物：

```
dist/emby-crack-amd64
dist/emby-crack-arm64
```

## 常用用法

```bash
./build.sh                          # 构建 amd64 + arm64，产物在 ./dist
./build.sh -a arm64                 # 只构建 arm64
./build.sh -a amd64 -o .            # 只构建 amd64，产物直接放当前目录（同官方文档）
./build.sh -s /path/to/docker-mods  # 用本地已有源码构建，跳过 clone
./build.sh -k -w ./src              # 把源码克隆到 ./src 并保留
./build.sh --dry-run                # 只打印将要执行的命令，不实际构建
```

## 全部选项

| 选项 | 说明 |
| --- | --- |
| `-a, --arch <amd64\|arm64\|all>` | 要构建的架构，可重复指定，默认 `all` |
| `-o, --output <dir>` | 产物输出目录，默认 `./dist` |
| `-s, --src <dir>` | 使用已有源码目录，跳过 `git clone` |
| `-w, --work-dir <dir>` | 克隆源码的目录，默认用临时目录（构建完自动删除） |
| `-r, --repo <url>` | 源码仓库地址，默认上游 `docker-mods` |
| `-b, --branch <name>` | 源码分支，默认 `emby-crack` |
| `-i, --image <image>` | 构建镜像，默认 `mcr.microsoft.com/dotnet/sdk:9.0` |
| `-k, --keep` | 构建后保留克隆下来的源码 |
| `--no-cache` | 不复用 NuGet 缓存目录（默认缓存在 `./.cache/nuget`，二次构建更快） |
| `--no-pull` | 跳过 `docker pull`，用本地已有镜像（离线可用） |
| `-n, --dry-run` | 只打印命令不执行 |
| `-h, --help` | 帮助 |

## 脚本做了什么

对应官方文档里的手工步骤，逐条自动化：

1. 检查 `docker` / `git` 是否可用，Docker daemon 是否连得上；
2. 浅克隆 `emby-crack` 分支源码（网络失败自动重试 5 次，2/4/8/16s 退避）；
3. 校验目录里确实有 `emby-crack.csproj`，避免在错误目录里空跑；
4. 对每个架构执行：

   ```bash
   docker run --rm -v $(pwd):/src -w /src mcr.microsoft.com/dotnet/sdk:9.0 \
     dotnet publish -c Release -r <linux-x64|linux-arm64> --self-contained true \
     -p:PublishSingleFile=true -p:EnableCompressionInSingleFile=true -o output/<rid>
   ```

   两个架构分别输出到独立的 `output/<rid>` 子目录，不会互相覆盖；
5. 容器里是 root 在写文件，构建完自动把源码 / 产物的属主改回当前用户，
   避免留下一堆 root 所有、删不掉的中间文件；
6. 把产物重命名为 `emby-crack-amd64` / `emby-crack-arm64`，加上可执行权限，
   最后打印体积、`file` 信息和 sha256。

## 常见问题

**提示无法连接 Docker daemon**
确认 Docker 已启动；当前用户不在 `docker` 组时，用 `sudo ./build.sh`，
或者 `sudo usermod -aG docker $USER` 后重新登录。

**镜像拉不动 / 构建时 NuGet 还原失败**
多为网络问题。可以先手工 `docker pull mcr.microsoft.com/dotnet/sdk:9.0`（或换用镜像加速地址
配合 `-i` 指定），再加 `--no-pull` 跑构建。NuGet 还原走的是容器内网络，必要时给 Docker 配好代理。

**想构建自己 fork 的代码**
`./build.sh -r https://github.com/you/your-fork.git -b your-branch`，
或者直接 `./build.sh -s /本地/源码目录`。

## 免责声明

本仓库只提供构建脚本，不包含也不分发任何破解代码或二进制。源码来自上游项目，
请自行判断用途并遵守当地法律法规及 Emby 的相关条款，仅供学习与研究使用。
