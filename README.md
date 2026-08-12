# emby-crack 工具脚本

两个脚本，各管一件事：

- **`install.sh`** — NAS 上一键安装（已有 linuxserver/emby 容器，DOCKER_MODS 拉不动时用）
- **`build.sh`** — 只构建 amd64 / arm64 二进制

---

# install.sh — 一键安装

交互式，会问 GitHub 代理、Docker Hub 代理、认证服务地址，自动探测容器、架构、配置目录和 compose 文件。

```bash
curl -fsSL https://raw.githubusercontent.com/SAGIRIxr/embyc/main/install.sh -o install.sh
bash install.sh
```

GitHub 不通就套代理下载脚本本身：

```bash
curl -fsSL https://ghproxy.net/https://raw.githubusercontent.com/SAGIRIxr/embyc/main/install.sh -o install.sh
bash install.sh
```

出问题时先收集现场信息（只读，不改任何东西），把输出整段贴出来：

```bash
bash install.sh --doctor
```

卸载还原：

```bash
bash install.sh --uninstall
```

## 它做了什么

1. 自动找 emby 容器，读出架构、`/config` 宿主机路径、compose 文件位置
2. 探测 GitHub / Docker Hub / mcr.microsoft.com 连通性，据此给出代理建议
3. **认证服务**：填已有地址，或让脚本在本机起一个（Caddy 容器，提供破解需要的 5 个接口）。
   填的地址访问不通时会再问一次——是继续用、改成本机部署、还是重填（NAS 上因为回环 NAT
   访问不到自己的域名是常事，不代表地址是坏的）
4. 取二进制：先试着从 mod 镜像里抠（走你选的 Docker Hub 代理），失败自动降级为本地编译（走 mcr.microsoft.com，跟 Docker Hub 是两条线）
5. 装到 `<config>/emby-crack-<arch>`，并生成 `custom-cont-init.d/99-emby-crack.sh` 让每次启动自动打补丁
6. 询问后改 compose（备份 `.bak`，加挂载和 `EMBY_CRACK_URL`，注释掉失效的 `DOCKER_MODS`）。
   不会往 compose 里加 `DOTNET_SYSTEM_GLOBALIZATION_INVARIANT`——那是容器级变量，Emby
   自己也是 .NET 程序，会被一起拖进 invariant 模式导致 `zh-CN` 之类的 culture 非法而崩溃；
   破解程序需要它时由启动脚本在自己进程里 export
7. 补丁没生效的话立即在运行中的容器里打一次，最后验证 Emby 的文件确实指向了你的认证服务

## 常用参数

```bash
bash install.sh -u https://embycrack.example.com   # 直接指定认证服务地址
bash install.sh --hub-proxy docker.1ms.run         # 指定 Docker Hub 代理
bash install.sh --gh-proxy https://ghproxy.net/    # 指定 GitHub 代理
bash install.sh --source build                     # 强制本地编译
bash install.sh -c emby                            # 指定容器名
bash install.sh --help
```

装完去 Emby 后台 → 设置 → Emby Premiere，随便填个 key 提交。

---

# build.sh — 只构建二进制

宿主机不需要装 .NET SDK，只要有 Docker 和 git。产物在 `dist/`。

## Linux / macOS

```bash
curl -fsSL https://raw.githubusercontent.com/SAGIRIxr/embyc/main/build.sh | bash
```

带参数用 `bash -s --`：

```bash
curl -fsSL https://raw.githubusercontent.com/SAGIRIxr/embyc/main/build.sh | bash -s -- -a arm64 -o .
```

## Windows (PowerShell)

```powershell
irm https://raw.githubusercontent.com/SAGIRIxr/embyc/main/build.ps1 -OutFile build.ps1; powershell -ExecutionPolicy Bypass -File .\build.ps1
```

## 参数对照

| 作用 | Linux / macOS | Windows |
| --- | --- | --- |
| 只构建 arm64 | `./build.sh -a arm64` | `.\build.ps1 -Arch arm64` |
| 产物放当前目录 | `./build.sh -o .` | `.\build.ps1 -Output .` |
| 用本地已有源码 | `./build.sh -s <目录>` | `.\build.ps1 -Src <目录>` |
| 换仓库 / 分支 | `./build.sh -r <url> -b <branch>` | `.\build.ps1 -Repo <url> -Branch <branch>` |
| 跳过 docker pull | `./build.sh --no-pull` | `.\build.ps1 -NoPull` |
| 只打印命令不执行 | `./build.sh -n` | `.\build.ps1 -DryRun` |
| 全部选项 | `./build.sh -h` | `Get-Help .\build.ps1 -Full` |

---

源码来自 [guowanghushifu/docker-mods (emby-crack)](https://github.com/guowanghushifu/docker-mods/tree/emby-crack)，
本仓库只提供脚本，不包含也不分发任何二进制。
