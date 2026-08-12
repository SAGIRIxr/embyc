# emby-crack 一键构建脚本

在 Docker 里编译出 amd64 / arm64 两个单文件二进制，宿主机不需要装 .NET SDK，只要有 Docker 和 git。

## Linux / macOS（一条命令）

```bash
curl -fsSL https://raw.githubusercontent.com/SAGIRIxr/embyc/claude/emby-crack-build-script-0896hs/build.sh | bash
```

产物出现在当前目录的 `dist/` 下。要加参数就用 `bash -s --`：

```bash
curl -fsSL https://raw.githubusercontent.com/SAGIRIxr/embyc/claude/emby-crack-build-script-0896hs/build.sh | bash -s -- -a arm64 -o .
```

也可以先克隆再跑：

```bash
git clone https://github.com/SAGIRIxr/embyc.git
cd embyc
chmod +x build.sh
./build.sh
```

## Windows（PowerShell，一条命令）

```powershell
irm https://raw.githubusercontent.com/SAGIRIxr/embyc/claude/emby-crack-build-script-0896hs/build.ps1 -OutFile build.ps1; powershell -ExecutionPolicy Bypass -File .\build.ps1
```

也可以先克隆再跑：

```powershell
git clone https://github.com/SAGIRIxr/embyc.git
cd embyc
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

产物：

```
dist/emby-crack-amd64
dist/emby-crack-arm64
```

## 常用参数

| 作用 | Linux / macOS | Windows |
| --- | --- | --- |
| 只构建 arm64 | `./build.sh -a arm64` | `.\build.ps1 -Arch arm64` |
| 只构建 amd64 | `./build.sh -a amd64` | `.\build.ps1 -Arch amd64` |
| 产物放当前目录 | `./build.sh -o .` | `.\build.ps1 -Output .` |
| 用本地已有源码 | `./build.sh -s <目录>` | `.\build.ps1 -Src <目录>` |
| 换仓库 / 分支 | `./build.sh -r <url> -b <branch>` | `.\build.ps1 -Repo <url> -Branch <branch>` |
| 保留克隆的源码 | `./build.sh -k` | `.\build.ps1 -Keep` |
| 跳过 docker pull | `./build.sh --no-pull` | `.\build.ps1 -NoPull` |
| 只打印命令不执行 | `./build.sh -n` | `.\build.ps1 -DryRun` |
| 查看全部选项 | `./build.sh -h` | `Get-Help .\build.ps1 -Full` |

## 说明

源码来自 [guowanghushifu/docker-mods (emby-crack)](https://github.com/guowanghushifu/docker-mods/tree/emby-crack)，
本仓库只提供构建脚本，不包含也不分发任何二进制。arm64 为交叉编译，x86 机器无需 qemu。
