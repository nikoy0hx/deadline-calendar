param(
  [string]$Dest = (Join-Path $env:LOCALAPPDATA 'DeadlineCalendar'),
  [switch]$NoLaunch,    # 安装后不立即启动
  [switch]$NoStartup,   # 不设置开机自启
  [switch]$NoShortcut   # 不创建桌面快捷方式
)

$ErrorActionPreference = 'Stop'

# ============================================================
#  截稿日历 · 一键安装
#  用法：双击 install.bat（或右键本文件 -> 使用 PowerShell 运行）
#  功能：复制程序到本机安装目录 + 桌面快捷方式 + 开机自启 + 立即启动
#  说明：数据文件(data.json)不会被覆盖；程序通过 Gitee 云端自动更新
# ============================================================

$root = Split-Path -Parent $PSScriptRoot   # 仓库根目录（share/ 的上一级）
$files = @('deadline-calendar.ps1', 'deadline-launch.vbs', 'deadline.ico', 'version.txt')

Write-Host ''
Write-Host '======== 截稿日历 · 一键安装 ========' -ForegroundColor Cyan

# 1. 检查源文件
$missing = @($files | Where-Object { -not (Test-Path (Join-Path $root $_)) })
if ($missing.Count -gt 0) {
  Write-Host "[错误] 缺少文件: $($missing -join ', ')" -ForegroundColor Red
  Write-Host '请确认下载的是完整压缩包（需含程序全部文件），且 install.ps1 在 share/ 文件夹里。'
  exit 1
}

# 2. 复制程序文件到安装目录（已存在则覆盖程序本体，保留 data.json 等个人数据）
if (-not (Test-Path $Dest)) { New-Item -ItemType Directory -Path $Dest -Force | Out-Null }
foreach ($f in $files) {
  Copy-Item (Join-Path $root $f) (Join-Path $Dest $f) -Force
}
Write-Host "[1/3] 程序已安装到: $Dest"

# 3. 桌面快捷方式
if (-not $NoShortcut) {
  $vbs  = Join-Path $Dest 'deadline-launch.vbs'
  $desk = [Environment]::GetFolderPath('Desktop')
  $sh  = New-Object -ComObject WScript.Shell
  $lnk = $sh.CreateShortcut((Join-Path $desk '截稿日历.lnk'))
  $lnk.TargetPath = 'C:\Windows\System32\wscript.exe'
  $lnk.Arguments = "//nologo `"$vbs`""
  $lnk.IconLocation = (Join-Path $Dest 'deadline.ico') + ',0'
  $lnk.WorkingDirectory = $Dest
  $lnk.Description = '截稿日历'
  $lnk.Save()
  Write-Host '[2/3] 桌面快捷方式已创建: 截稿日历.lnk'
}

# 4. 开机自启（启动文件夹放一个小脚本，开机后直接是右下角小方块）
if (-not $NoStartup) {
  $vbs = Join-Path $Dest 'deadline-launch.vbs'
  $startup = [Environment]::GetFolderPath('Startup')
  $content = "CreateObject(""WScript.Shell"").Run ""wscript.exe //nologo """"$vbs"""" -Collapsed"", 0, False"
  # 用 UTF-16 写入，避免用户名含中文时 wscript 读错编码
  [System.IO.File]::WriteAllText((Join-Path $startup '截稿日历.vbs'), $content, [System.Text.Encoding]::Unicode)
  Write-Host '[3/3] 开机自启已设置（开机自动出现在右下角）'
}

# 5. 立即启动
if (-not $NoLaunch) {
  $vbs = Join-Path $Dest 'deadline-launch.vbs'
  Start-Process 'C:\Windows\System32\wscript.exe' -ArgumentList "//nologo `"$vbs`""
  Write-Host ''
  Write-Host '挂件已启动！右下角小方块就是它，点击可展开完整日历。' -ForegroundColor Green
}

$ver = (Get-Content (Join-Path $Dest 'version.txt') -Raw).Trim()
Write-Host ''
Write-Host "安装完成，当前版本 $ver" -ForegroundColor Cyan
Write-Host '- 以后每次开机会自动检查更新，有新版会在托盘弹气泡，点一下即完成更新'
Write-Host '- 如果杀毒软件（360/火绒等）拦截或快捷方式消失，请把本程序文件夹加入信任区'
Write-Host '- 你的任务数据保存在安装目录的 data.json，只在本机，不会上传'
