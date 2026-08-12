<#
.SYNOPSIS
  emby-crack 一键构建脚本（Windows / PowerShell 版）

.DESCRIPTION
  使用 Docker 中的 .NET SDK 交叉编译 emby-crack 的 amd64 / arm64 单文件二进制，
  宿主机不需要安装 .NET SDK，只要有 Docker Desktop 和 git。

.EXAMPLE
  .\build.ps1
  构建 amd64 和 arm64，产物在 .\dist

.EXAMPLE
  .\build.ps1 -Arch arm64 -Output .
  只构建 arm64，产物放在当前目录
#>
[CmdletBinding()]
param(
  [ValidateSet('amd64', 'arm64', 'all')]
  [string[]]$Arch = @('all'),
  [string]$Output = '',
  [string]$Src = '',
  [string]$WorkDir = '',
  [string]$Repo = 'https://github.com/guowanghushifu/docker-mods.git',
  [string]$Branch = 'emby-crack',
  [string]$Image = 'mcr.microsoft.com/dotnet/sdk:9.0',
  [switch]$Keep,
  [switch]$NoCache,
  [switch]$NoPull,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ProjectFile = 'emby-crack.csproj'
$BinaryName  = 'emby-crack'
$ScriptDir   = Split-Path -Parent $PSCommandPath
if (-not $Output) { $Output = Join-Path $ScriptDir 'dist' }
$NugetCache = Join-Path $ScriptDir '.cache\nuget'

# ---------------------------------------------------------------- 工具函数 ---

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Blue }
function Write-Ok   { param([string]$Message) Write-Host " ok $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host " warn $Message" -ForegroundColor Yellow }
function Write-Cmd  { param([string]$Message) Write-Host "  $ $Message" -ForegroundColor DarkGray }
function Die        { param([string]$Message) Write-Host "error $Message" -ForegroundColor Red; exit 1 }

function Get-Rid {
  param([string]$Name)
  switch ($Name) {
    'amd64' { 'linux-x64' }
    'arm64' { 'linux-arm64' }
    default { Die "不支持的架构: $Name" }
  }
}

# 带指数退避的重试
function Invoke-WithRetry {
  param([scriptblock]$Action, [int]$MaxAttempts = 4, [string]$What = '命令')
  $delay = 2
  for ($i = 1; $i -le $MaxAttempts; $i++) {
    & $Action
    if ($LASTEXITCODE -eq 0) { return $true }
    if ($i -eq $MaxAttempts) { return $false }
    Write-Warn "$What 失败，$delay 秒后重试（第 $($i + 1)/$MaxAttempts 次）"
    Start-Sleep -Seconds $delay
    $delay *= 2
  }
  return $false
}

# 创建目录并返回绝对路径；-DryRun 时只算路径，不落盘
function Resolve-OutDir {
  param([string]$Path)
  if ($DryRun) {
    # 相对路径按当前目录展开，绝对路径原样返回
    return [System.IO.Path]::GetFullPath($Path, (Get-Location).Path)
  }
  if (-not (Test-Path -LiteralPath $Path)) {
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
  }
  return (Resolve-Path -LiteralPath $Path).Path
}

# Docker 卷挂载在 Windows 下需要正斜杠路径
function ConvertTo-MountPath {
  param([string]$Path)
  return ($Path -replace '\\', '/')
}

# ---------------------------------------------------------------- 参数处理 ---

$targets = @()
foreach ($a in $Arch) {
  if ($a -eq 'all') { $targets += @('amd64', 'arm64') } else { $targets += $a }
}
$targets = $targets | Select-Object -Unique

# ---------------------------------------------------------------- 环境检查 ---

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
  Die '未找到 docker，请先安装 Docker Desktop: https://docs.docker.com/desktop/install/windows-install/'
}
if (-not $DryRun) {
  docker info *> $null
  if ($LASTEXITCODE -ne 0) { Die '无法连接 Docker daemon，请确认 Docker Desktop 已启动' }
}
if (-not $Src -and -not (Get-Command git -ErrorAction SilentlyContinue)) {
  Die '未找到 git，请先安装 git，或用 -Src 指定已有源码目录'
}

# ---------------------------------------------------------------- 准备源码 ---

$cloned = $false
$cleanupDir = ''
$skipSrcCheck = $false

try {
  if ($Src) {
    if (-not (Test-Path -LiteralPath $Src -PathType Container)) { Die "源码目录不存在: $Src" }
    $srcPath = (Resolve-Path -LiteralPath $Src).Path
    Write-Step "使用本地源码: $srcPath"
  }
  else {
    if ($WorkDir) {
      $workPath = Resolve-OutDir $WorkDir
      $srcPath = Join-Path $workPath "docker-mods-$Branch"
      if (Test-Path -LiteralPath $srcPath) {
        Die "目标目录已存在: $srcPath（请先删除，或改用 -Src 直接使用它）"
      }
    }
    else {
      $srcPath = Join-Path ([System.IO.Path]::GetTempPath()) "emby-crack-src-$([System.IO.Path]::GetRandomFileName())"
      $cleanupDir = $srcPath
    }

    Write-Step "克隆源码: $Repo (分支 $Branch) -> $srcPath"
    if ($DryRun) {
      Write-Cmd "git clone --depth 1 --branch $Branch $Repo $srcPath"
      $skipSrcCheck = $true
    }
    else {
      $okClone = Invoke-WithRetry -MaxAttempts 5 -What '克隆' -Action {
        git clone --depth 1 --branch $Branch -- $Repo $srcPath
      }
      if (-not $okClone) { Die '克隆失败，请检查网络后重试' }
    }
    $cloned = $true
  }

  if (-not $skipSrcCheck -and -not (Test-Path -LiteralPath (Join-Path $srcPath $ProjectFile))) {
    Die "在 $srcPath 中没有找到 $ProjectFile，这似乎不是 emby-crack 的源码目录"
  }

  $outPath = Resolve-OutDir $Output

  $dockerArgs = @('run', '--rm', '-v', "$(ConvertTo-MountPath $srcPath):/src")
  if (-not $NoCache) {
    $cachePath = Resolve-OutDir $NugetCache
    $dockerArgs += @('-v', "$(ConvertTo-MountPath $cachePath):/nuget", '-e', 'NUGET_PACKAGES=/nuget')
  }
  $dockerArgs += @(
    '-e', 'DOTNET_CLI_TELEMETRY_OPTOUT=1',
    '-e', 'DOTNET_NOLOGO=1',
    '-e', 'DOTNET_CLI_HOME=/tmp',
    '-w', '/src', $Image
  )

  # ----------------------------------------------------------------- 构建 ---

  if (-not $NoPull) {
    Write-Step "拉取构建镜像: $Image"
    if ($DryRun) {
      Write-Cmd "docker pull $Image"
    }
    elseif (-not (Invoke-WithRetry -What '镜像拉取' -Action { docker pull $Image })) {
      Write-Warn '镜像拉取失败，尝试使用本地已有镜像继续'
    }
  }

  $built = @()

  foreach ($arch in $targets) {
    $rid = Get-Rid $arch
    $outRel = "output/$rid"
    Write-Step "构建 $arch ($rid) ..."

    $publishArgs = $dockerArgs + @(
      'dotnet', 'publish', $ProjectFile,
      '-c', 'Release',
      '-r', $rid,
      '--self-contained', 'true',
      '-p:PublishSingleFile=true',
      '-p:EnableCompressionInSingleFile=true',
      '-o', $outRel
    )

    $dest = Join-Path $outPath "$BinaryName-$arch"
    $produced = Join-Path $srcPath 'output' $rid $BinaryName

    if ($DryRun) {
      Write-Cmd "docker $($publishArgs -join ' ')"
      Write-Cmd "move $produced $dest"
      $built += $dest
      continue
    }

    docker @publishArgs
    if ($LASTEXITCODE -ne 0) { Die "$arch 构建失败" }

    if (-not (Test-Path -LiteralPath $produced)) { Die "构建结束但没有找到产物: $produced" }

    Move-Item -LiteralPath $produced -Destination $dest -Force
    $built += $dest
    Write-Ok "$arch -> $dest"
  }

  # 克隆模式下顺手清掉中间目录
  if ($cloned -and -not $Keep -and -not $DryRun) {
    foreach ($d in @('output', 'obj', 'bin')) {
      $p = Join-Path $srcPath $d
      if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue }
    }
  }

  # ----------------------------------------------------------------- 汇总 ---

  Write-Host ''
  Write-Step '构建完成，产物如下:'
  foreach ($f in $built) {
    if ($DryRun) { Write-Host "  $f"; continue }
    $item = Get-Item -LiteralPath $f
    Write-Host ("  {0}  ({1:N1} MB)" -f $f, ($item.Length / 1MB))
    $hash = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
    Write-Host "    sha256: $hash" -ForegroundColor DarkGray
  }

  if ($DryRun) {
    Write-Host ''
    Write-Warn '以上为 -DryRun 输出，未实际执行构建'
  }
  if ($Keep -and $cloned) {
    Write-Host ''
    Write-Step "源码已保留: $srcPath"
  }
}
finally {
  if ($cleanupDir -and -not $Keep -and (Test-Path -LiteralPath $cleanupDir)) {
    Remove-Item -LiteralPath $cleanupDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}
