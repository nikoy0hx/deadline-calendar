param([switch]$Test, [switch]$Collapsed, [switch]$AnimTest, [switch]$CollapseTest, [switch]$MiniTest, [switch]$TipTest, [switch]$SunTest)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

# 一次性改窗口位置与尺寸（原子操作）。
# 若分别赋 Window.Width / Height，WPF 会分两帧下发，中间会出现 66x507 这种窄条 → 视觉上闪一下。
try {
  Add-Type -Namespace Native -Name Win -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)]
public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
'@
  $script:HasSetWindowPos = $true
} catch {
  $script:HasSetWindowPos = $false
}

# ======================= 路径与常量 =======================
$AppDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$ScriptFile = $MyInvocation.MyCommand.Path   # 脚本自身（云端更新的替换目标）
$DataFile = Join-Path $AppDir 'data.json'
$StateFile= Join-Path $AppDir 'state.json'
$LogFile  = Join-Path $AppDir 'run.log'
$StartupDir = [Environment]::GetFolderPath('Startup')
$AutoStartFile = Join-Path $StartupDir '截稿日历.vbs'
$LauncherVbs = Join-Path $AppDir 'deadline-launch.vbs'

$script:W  = 340.0; $script:H  = 507.0
$script:CW = 66.0;  $script:CH = 66.0

$script:Accent    = '#F2A14B'
$script:Txt       = '#E8EEFA'
$script:TxtDim    = '#66FFFFFF'
$script:TxtFaint  = '#4AFFFFFF'

function Br([string]$hex) {
  return [System.Windows.Media.BrushConverter]::new().ConvertFromString($hex)
}
function Log([string]$msg) {
  try {
    # 日志轮转：常驻进程防止 run.log 无限增长，超 256KB 就截断只留后半
    $fi = New-Object System.IO.FileInfo($LogFile)
    if ($fi.Exists -and $fi.Length -gt 256KB) {
      $raw = [System.IO.File]::ReadAllText($LogFile)
      [System.IO.File]::WriteAllText($LogFile, $raw.Substring([int]($raw.Length / 2)), (New-Object System.Text.UTF8Encoding $false))
    }
  } catch {}
  try { "$(Get-Date -Format 'HH:mm:ss') $msg" | Add-Content -Path $LogFile -Encoding UTF8 } catch {}
}

# 写前备份：数据文件写坏（断电/被拦截）还能从 .bak 救回
function Backup-File([string]$path) {
  try {
    if (Test-Path $path) { Copy-Item -LiteralPath $path -Destination "$path.bak" -Force }
  } catch {}
}

# ======================= 单实例 =======================
if (-not $Test -and -not $AnimTest -and -not $CollapseTest -and -not $MiniTest -and -not $TipTest) {
  $script:Mutex = New-Object System.Threading.Mutex($false, 'Local\DeadlineCalendarWidget')
  if (-not $script:Mutex.WaitOne(0)) { exit }
}

# ======================= 数据 =======================
$script:Data = @{}
# 条目归一化：把任意形态的条目统一转成 @{t=文字; done=是否完成}
# 兼容三种形态：纯字符串（旧格式）、{t,done} 对象（现行格式）、
# 以及历史污染产物 '@{done=True; t=xxx}' 字符串 / t 里嵌着这种串的对象
# （2026-11-24 事故：旧版 LoadData 把对象 [string] 化导致乱码写盘，这里加载时自动解包自愈）
function Convert-Item($v) {
  $t = $null; $done = $false
  if ($v -is [string]) {
    if ($v -match '^@\{done=(True|False); t=(.*)\}$') { $done = ($Matches[1] -eq 'True'); $t = $Matches[2] }
    else { $t = $v }
  } else {
    try {
      $t = [string]$v.t
      $done = [bool]$v.done
      if ($t -match '^@\{done=(True|False); t=(.*)\}$') { $t = $Matches[2] }   # 解包历史污染
    } catch { return $null }
  }
  if ($null -eq $t) { return $null }
  $t = $t.Trim()
  if (-not $t) { return $null }
  return @{ t = $t; done = [bool]$done }
}

function LoadData {
  # 主文件优先；解析失败（多半是写一半损坏）时回落到 .bak 备份
  foreach ($pf in @($DataFile, "$DataFile.bak")) {
    if (-not (Test-Path $pf)) { continue }
    try {
      $raw = Get-Content -Path $pf -Raw -Encoding UTF8
      if (-not ($raw -and $raw.Trim())) { break }
      $obj = $raw | ConvertFrom-Json
      foreach ($p in $obj.PSObject.Properties) {
        $arr = @()
        foreach ($v in @($p.Value)) {
          $it = Convert-Item $v
          if ($it) { $arr += $it }
        }
        if ($arr.Count -gt 0) { $script:Data[$p.Name] = $arr }
      }
      break
    } catch { Log "LoadData failed ($pf), fallback: $_" }
  }
}
function SaveData {
  try {
    $o = [ordered]@{}
    foreach ($k in ($script:Data.Keys | Sort-Object)) {
      if ($script:Data[$k] -and @($script:Data[$k]).Count -gt 0) { $o[$k] = @($script:Data[$k]) }
    }
    $json = if ($o.Count -eq 0) { '{}' } else { $o | ConvertTo-Json -Depth 5 }
    Backup-File $DataFile
    [System.IO.File]::WriteAllText($DataFile, $json, (New-Object System.Text.UTF8Encoding $false))
  } catch { Log "SaveData failed: $_" }
}

# ======================= 状态 =======================
# Geo*: 位置缓存。GeoManual=$true 表示用户在托盘里手动指定了城市，不再用 IP 定位。
# GeoDistrict: 手动选的区名（如「海珠区」），空=市级。显示时去掉「区」字尾（海珠区→海珠）。
$script:State = @{ Left = $null; Top = $null; Collapsed = $true; SunFirst = $false
                   GeoLat = $null; GeoLon = $null; GeoCity = ''; GeoDistrict = ''; GeoIp = ''; GeoAt = [datetime]::MinValue
                   GeoManual = $false; WxHost = '' }
function LoadStateFrom([string]$pf) {
  # 返回 $true=解析成功；失败让 LoadState 回落下一个文件
  try {
    $raw = Get-Content -Path $pf -Raw -Encoding UTF8
    if (-not ($raw -and $raw.Trim())) { return $true }
    $o = $raw | ConvertFrom-Json
    if ($null -ne $o.Left) { $script:State.Left = [double]$o.Left }
    if ($null -ne $o.Top)  { $script:State.Top  = [double]$o.Top }
    if ($null -ne $o.Collapsed) { $script:State.Collapsed = [bool]$o.Collapsed }
    if ($null -ne $o.SunFirst) { $script:State.SunFirst = [bool]$o.SunFirst }
    if ($null -ne $o.GeoLat) { $script:State.GeoLat = [double]$o.GeoLat }
    if ($null -ne $o.GeoLon) { $script:State.GeoLon = [double]$o.GeoLon }
    if ($null -ne $o.GeoCity) { $script:State.GeoCity = [string]$o.GeoCity }
    if ($null -ne $o.GeoDistrict) { $script:State.GeoDistrict = [string]$o.GeoDistrict }
    if ($null -ne $o.GeoIp) { $script:State.GeoIp = [string]$o.GeoIp }
    if ($null -ne $o.GeoManual) { $script:State.GeoManual = [bool]$o.GeoManual }
    if ($null -ne $o.WxHost) { $script:State.WxHost = [string]$o.WxHost }
    if ($null -ne $o.GeoAt) {
      $gAt = [datetime]::MinValue
      if ([datetime]::TryParse([string]$o.GeoAt, [ref]$gAt)) { $script:State.GeoAt = $gAt }
    }
    return $true
  } catch {
    Log "LoadState failed ($pf), fallback: $_"
    return $false
  }
}
function LoadState {
  # 主文件优先；损坏时回落到 .bak 备份
  foreach ($pf in @($StateFile, "$StateFile.bak")) {
    if (Test-Path $pf) { if (LoadStateFrom $pf) { break } }
  }
}
function SaveState {
  try {
    $o = @{ Left = $script:State.Left; Top = $script:State.Top; Collapsed = $script:State.Collapsed
            SunFirst = [bool]$script:State.SunFirst
            GeoLat = $script:State.GeoLat; GeoLon = $script:State.GeoLon
            GeoCity = [string]$script:State.GeoCity; GeoDistrict = [string]$script:State.GeoDistrict
            GeoIp = [string]$script:State.GeoIp
            GeoAt = $script:State.GeoAt.ToString('o'); GeoManual = [bool]$script:State.GeoManual
            WxHost = [string]$script:State.WxHost }
    Backup-File $StateFile
    [System.IO.File]::WriteAllText($StateFile, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding $false))
  } catch {}
}

# ======================= XAML =======================
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="截稿日历" Width="340" Height="507"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize"
        WindowStartupLocation="Manual" SnapsToDevicePixels="True"
        UseLayoutRounding="True" ShowActivated="True"
        FontFamily="Microsoft YaHei UI, Microsoft YaHei">
  <Window.Resources>
    <LinearGradientBrush x:Key="GlassBg" StartPoint="0,0" EndPoint="0.4,1">
      <GradientStop Color="#E62A3140" Offset="0"/>
      <GradientStop Color="#F2111419" Offset="0.55"/>
      <GradientStop Color="#F00D1015" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="TopGlow" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#1AFFFFFF" Offset="0"/>
      <GradientStop Color="#00FFFFFF" Offset="1"/>
    </LinearGradientBrush>
    <Style x:Key="NavBtn" TargetType="Border">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="CornerRadius" Value="7"/>
      <Setter Property="Width" Value="22"/>
      <Setter Property="Height" Value="22"/>
      <Setter Property="Margin" Value="1,0,0,0"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter Property="Background" Value="#22FFFFFF"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="InputBox" TargetType="Border">
      <Setter Property="CornerRadius" Value="9"/>
      <Setter Property="Background" Value="#0DFFFFFF"/>
      <Setter Property="BorderBrush" Value="#17FFFFFF"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="9,4,9,4"/>
      <Style.Triggers>
        <Trigger Property="IsKeyboardFocusWithin" Value="True">
          <Setter Property="BorderBrush" Value="#8CE8A350"/>
          <Setter Property="Background" Value="#16FFFFFF"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- ===== 小方块：玻璃渐变 + 天气轨迹 ===== -->
    <LinearGradientBrush x:Key="MiniGlass" StartPoint="0,0" EndPoint="0.38,0.93">
      <GradientStop Color="#80586680" Offset="0"/>
      <GradientStop Color="#8F2E3648" Offset="0.38"/>
      <GradientStop Color="#A8141821" Offset="0.72"/>
      <GradientStop Color="#BD0B0E14" Offset="1"/>
    </LinearGradientBrush>
    <RadialGradientBrush x:Key="MiniGloss" GradientOrigin="0.2,-0.06" Center="0.2,-0.06" RadiusX="1.18" RadiusY="0.66">
      <GradientStop Color="#24FFFFFF" Offset="0"/>
      <GradientStop Color="#00FFFFFF" Offset="0.62"/>
      <GradientStop Color="#00FFFFFF" Offset="1"/>
    </RadialGradientBrush>
    <RadialGradientBrush x:Key="SunGlowBrush">
      <GradientStop Color="#66FFCF8C" Offset="0"/>
      <GradientStop Color="#21FFB86B" Offset="0.58"/>
      <GradientStop Color="#00FFB86B" Offset="1"/>
    </RadialGradientBrush>
    <RadialGradientBrush x:Key="MoonGlowBrush">
      <GradientStop Color="#4DD9E4FA" Offset="0"/>
      <GradientStop Color="#00D9E4FA" Offset="1"/>
    </RadialGradientBrush>
    <LinearGradientBrush x:Key="CloudDayBrush" MappingMode="Absolute" StartPoint="0,30" EndPoint="0,35">
      <GradientStop Color="#FFFBFDFF" Offset="0"/>
      <GradientStop Color="#FFDFE9FA" Offset="0.52"/>
      <GradientStop Color="#FFAEC1DE" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="CloudNightBrush" MappingMode="Absolute" StartPoint="0,30" EndPoint="0,35">
      <GradientStop Color="#FFCBD7EA" Offset="0"/>
      <GradientStop Color="#FF96A5BF" Offset="0.55"/>
      <GradientStop Color="#FF6C7C97" Offset="1"/>
    </LinearGradientBrush>
  </Window.Resources>

  <Grid x:Name="Root">
    <!-- ========== 展开态 ========== -->
    <Border x:Name="FullView" Width="340" Height="507"
            HorizontalAlignment="Right" VerticalAlignment="Bottom"
            CornerRadius="20" BorderThickness="1" BorderBrush="#22FFFFFF" Background="{StaticResource GlassBg}">
      <Grid>
        <Border CornerRadius="20,20,0,0" Height="78" VerticalAlignment="Top" Background="{StaticResource TopGlow}" IsHitTestVisible="False"/>
        <Grid x:Name="ContentLayer" Width="340" Height="507"
              HorizontalAlignment="Right" VerticalAlignment="Bottom"
              RenderTransformOrigin="1,1">
          <Grid.RenderTransform>
            <ScaleTransform x:Name="ContentScale" ScaleX="1" ScaleY="1"/>
          </Grid.RenderTransform>
          <Grid Margin="14,15,14,11">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <!-- 头部（拖动把手） -->
          <Grid x:Name="HeaderRow" Grid.Row="0" Margin="4,0,4,9" Background="Transparent">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock x:Name="MonthText" Text="11月" FontSize="19" FontWeight="SemiBold" Foreground="#F2F6FF" VerticalAlignment="Center"/>
              <TextBlock x:Name="YearText" Text="2026" FontSize="10.5" Foreground="#59FFFFFF" Margin="7,0,0,4" VerticalAlignment="Bottom"/>
            </StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Border x:Name="PrevBtn" Style="{StaticResource NavBtn}">
                <TextBlock Text="‹" FontSize="15" Foreground="#73FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-2,0,0"/>
              </Border>
              <Border x:Name="NextBtn" Style="{StaticResource NavBtn}">
                <TextBlock Text="›" FontSize="15" Foreground="#73FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-2,0,0"/>
              </Border>
              <Border x:Name="CollapseBtn" Style="{StaticResource NavBtn}">
                <TextBlock Text="−" FontSize="16" FontWeight="SemiBold" Foreground="#73FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-3,0,0"/>
              </Border>
            </StackPanel>
          </Grid>

          <!-- 星期 -->
          <UniformGrid x:Name="WeekHeader" Grid.Row="1" Columns="7" Margin="0,0,0,3">
            <TextBlock Text="一" FontSize="10" Foreground="#47FFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="二" FontSize="10" Foreground="#47FFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="三" FontSize="10" Foreground="#47FFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="四" FontSize="10" Foreground="#47FFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="五" FontSize="10" Foreground="#47FFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="六" FontSize="10" Foreground="#2FFFFFFF" HorizontalAlignment="Center"/>
            <TextBlock Text="日" FontSize="10" Foreground="#2FFFFFFF" HorizontalAlignment="Center"/>
          </UniformGrid>

          <!-- 日期网格 -->
          <UniformGrid x:Name="CalGrid" Grid.Row="2" Columns="7" Rows="6" Height="228"/>

          <!-- 详情 -->
          <Grid x:Name="DetailBox" Grid.Row="3" Margin="0,9,0,0">
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="*"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Border Grid.Row="0" BorderBrush="#12FFFFFF" BorderThickness="0,1,0,0" Padding="0,9,0,0" Margin="2,0">
              <TextBlock x:Name="DetailHead" Text="点任意一天，写下截稿的事" FontSize="11" Foreground="#6BFFFFFF" Margin="3,0,0,0"/>
            </Border>
            <ScrollViewer Grid.Row="1" x:Name="ItemsScroll" VerticalScrollBarVisibility="Hidden" HorizontalScrollBarVisibility="Disabled" Margin="0,7,0,7">
              <StackPanel x:Name="ItemsPanel"/>
            </ScrollViewer>
            <Border x:Name="AddWrap" Grid.Row="2" Style="{StaticResource InputBox}" Visibility="Collapsed">
              <TextBox x:Name="AddBox" Background="Transparent" BorderThickness="0" Foreground="#EAF0FF"
                       CaretBrush="#F2A14B" FontSize="12.5" MaxLength="40" VerticalContentAlignment="Center"/>
            </Border>
          </Grid>

          <!-- 底部统计 -->
          <TextBlock x:Name="FootText" Grid.Row="4" FontSize="10.5" Foreground="#4DFFFFFF" Margin="4,0,4,0"/>
          </Grid>
        </Grid>
      </Grid>
    </Border>

    <!-- ========== 折叠态 ========== -->
    <Border x:Name="MiniView" Width="66" Height="66"
            HorizontalAlignment="Right" VerticalAlignment="Bottom"
            RenderTransformOrigin="1,1"
            CornerRadius="13" BorderThickness="1" BorderBrush="#1DFFFFFF"
            Background="{StaticResource MiniGlass}" Visibility="Collapsed" Cursor="Hand">
      <Border.RenderTransform>
        <ScaleTransform x:Name="MiniScale" ScaleX="1" ScaleY="1"/>
      </Border.RenderTransform>
      <Grid>
        <!-- 左侧小竖条：城市竖排 + 温度横排（2026-11-18 方案1 拍板）。放在 Grid 首位（最底层）：
             收回时向右滑进方块玻璃底下、同时淡出（玻璃是半透明的，只靠遮挡会透出来）；
             滑出时从方块底下抽出来、边抽边显现。没有天气数据时整个藏起来 -->
        <Border x:Name="MiniStrip" Width="16" Height="66" CornerRadius="5" BorderThickness="1"
                BorderBrush="#1DFFFFFF" Background="{StaticResource MiniGlass}"
                HorizontalAlignment="Left" VerticalAlignment="Bottom" Margin="-16,0,0,0"
                IsHitTestVisible="False" Visibility="Collapsed">
          <Border.RenderTransform>
            <TranslateTransform x:Name="StripShift" X="0"/>
          </Border.RenderTransform>
          <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
            <TextBlock x:Name="StripCity" FontSize="7.5" Foreground="#66FFFFFF" TextAlignment="Center"
                       LineHeight="10" LineStackingStrategy="BlockLineHeight"/>
            <TextBlock x:Name="StripTemp" FontSize="7.5" Foreground="#9EFFFFFF" TextAlignment="Center"
                       Margin="0,5,0,0"/>
            <TextBlock x:Name="StripUnit" Text="°C" FontSize="5.5" Foreground="#54FFFFFF" TextAlignment="Center"
                       Margin="0,2,0,0"/>
          </StackPanel>
        </Border>
        <Border CornerRadius="13" Background="{StaticResource MiniGloss}" IsHitTestVisible="False"/>
        <Canvas x:Name="DialLayer" Width="66" Height="66" IsHitTestVisible="False">
          <!-- 地平线虚线 -->
          <Path x:Name="ArcPath" Width="66" Height="66" Stretch="None"
                Data="M14,56 Q33,40 52,56" Stroke="#25FFFFFF" StrokeThickness="0.7"
                StrokeDashArray="1.57 3" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
          <!-- 晴：太阳 -->
          <Canvas x:Name="IconSun" Width="66" Height="66" Opacity="0" Visibility="Collapsed">
            <Ellipse Width="15.2" Height="15.2" Canvas.Left="25.4" Canvas.Top="25.4" Fill="{StaticResource SunGlowBrush}"/>
            <Path x:Name="SunRayPath" Width="66" Height="66" Stretch="None" Opacity="0.62"
                  Stroke="#F0B36A" StrokeThickness="0.7" StrokeStartLineCap="Round" StrokeEndLineCap="Round">
              <Path.RenderTransform>
                <RotateTransform x:Name="SunRotate" Angle="0" CenterX="33" CenterY="33"/>
              </Path.RenderTransform>
            </Path>
            <Ellipse Width="3.9" Height="3.9" Canvas.Left="31.05" Canvas.Top="31.05" Fill="#FFD292"/>
          </Canvas>
          <!-- 晴（夜）：月亮 -->
          <Canvas x:Name="IconMoon" Width="66" Height="66" Opacity="0" Visibility="Collapsed">
            <Ellipse Width="13.2" Height="13.2" Canvas.Left="26.4" Canvas.Top="26.4" Fill="{StaticResource MoonGlowBrush}"/>
            <Path x:Name="MoonPath" Width="66" Height="66" Stretch="None" Fill="#DCE5F8"/>
          </Canvas>
          <!-- 多云 / 雨：云（夜里云边挂细月牙） -->
          <Canvas x:Name="IconCloud" Width="66" Height="66" Opacity="0" Visibility="Collapsed">
            <Canvas x:Name="CloudDrift" Width="66" Height="66" Opacity="0.93">
              <Canvas.RenderTransform>
                <TranslateTransform x:Name="CloudShift" X="0" Y="0"/>
              </Canvas.RenderTransform>
              <Ellipse x:Name="CloudGlow" Width="7.8" Height="7.8" Canvas.Left="31.4" Canvas.Top="28.22"
                       Fill="{StaticResource MoonGlowBrush}" Visibility="Collapsed"/>
              <Path x:Name="CloudCrescent" Width="66" Height="66" Stretch="None" Fill="#E8EFFC" Visibility="Collapsed"/>
              <Path x:Name="CloudBody" Width="66" Height="66" Stretch="None" Fill="{StaticResource CloudDayBrush}"/>
              <Path x:Name="CloudDrop1" Width="66" Height="66" Stretch="None" Stroke="#9EC8F2" StrokeThickness="1.4"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round" Visibility="Collapsed">
                <Path.RenderTransform>
                  <TranslateTransform x:Name="DropShift1" X="0" Y="0"/>
                </Path.RenderTransform>
              </Path>
              <Path x:Name="CloudDrop2" Width="66" Height="66" Stretch="None" Stroke="#9EC8F2" StrokeThickness="1.4"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round" Visibility="Collapsed">
                <Path.RenderTransform>
                  <TranslateTransform x:Name="DropShift2" X="0" Y="0"/>
                </Path.RenderTransform>
              </Path>
              <Path x:Name="CloudDrop3" Width="66" Height="66" Stretch="None" Stroke="#9EC8F2" StrokeThickness="1.4"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round" Visibility="Collapsed">
                <Path.RenderTransform>
                  <TranslateTransform x:Name="DropShift3" X="0" Y="0"/>
                </Path.RenderTransform>
              </Path>
            </Canvas>
          </Canvas>
          <!-- 雪 -->
          <Canvas x:Name="IconSnow" Width="66" Height="66" Opacity="0" Visibility="Collapsed">
            <Path x:Name="SnowPath" Width="66" Height="66" Stretch="None" Stroke="#EAF2FF" StrokeThickness="0.72"
                  StrokeStartLineCap="Round" StrokeEndLineCap="Round">
              <Path.RenderTransform>
                <RotateTransform x:Name="SnowRotate" Angle="0" CenterX="33" CenterY="33"/>
              </Path.RenderTransform>
            </Path>
          </Canvas>
        </Canvas>
        <TextBlock x:Name="MiniDate" Text="10" FontSize="21" FontWeight="SemiBold" Foreground="#F1F5FD"
                   HorizontalAlignment="Center" VerticalAlignment="Top" Margin="0,9,0,0"
                   LineHeight="22" LineStackingStrategy="BlockLineHeight"/>
        <TextBlock x:Name="MiniWd" Text="周三" FontSize="9" Foreground="#66FFFFFF"
                   HorizontalAlignment="Center" VerticalAlignment="Top" Margin="0,33,0,0"/>
        <!-- 猫：趴在方块顶边上。Border 不裁剪圆角外的子元素，猫可以溢出到方块上方；
             y=21 是方块顶边（画布顶部向上偏移 21），腿和尾巴垂进方块前脸 -->
        <Canvas x:Name="CatLayer" Width="66" Height="44" HorizontalAlignment="Left" VerticalAlignment="Top"
                Margin="0,-21,0,0" IsHitTestVisible="False" Opacity="0.60">
          <Path Stretch="None" Width="66" Height="44" Fill="#DFE7F7"
                Data="M28.54 20.7Q29.7 20.65 29.91 20.77Q30.12 20.89 30.15 21.5Q30.17 22.11 30.39 22.96Q30.61 23.81 31.24 25.54Q31.88 27.26 31.88 27.88Q31.88 28.49 31.63 28.78Q31.39 29.08 31.02 29.08Q30.65 29.08 30.31 28.88Q29.97 28.68 29.32 27.71Q28.68 26.74 28.11 24.85Q27.53 22.96 27.45 21.85Q27.38 20.74 28.54 20.7Z"/>
          <Path Stretch="None" Width="66" Height="44" Fill="#DFE7F7"
                Data="M44.81 20.7Q49.49 20.65 49.67 20.73Q49.84 20.81 48.37 21.89Q46.9 22.98 45.25 24.63Q43.6 26.29 42.78 27.38Q41.97 28.48 41.34 28.81Q40.7 29.15 40.3 28.91Q39.89 28.67 39.98 27.99Q40.06 27.31 41.21 25.35Q42.36 23.39 41.67 22.81Q40.99 22.24 40.66 21.82Q40.33 21.41 40.23 21.07Q40.13 20.74 44.81 20.7Z"/>
          <Canvas x:Name="CatTailWrap" Width="66" Height="44">
            <Canvas.RenderTransform>
              <RotateTransform x:Name="CatTailRot" Angle="0" CenterX="51.5" CenterY="22"/>
            </Canvas.RenderTransform>
            <Path Stretch="None" Width="66" Height="44" Fill="#DFE7F7"
                  Data="M51.62 20.71Q52.77 20.67 53 21.09Q53.23 21.52 53.11 24.13Q52.99 26.74 52.01 31.67Q51.03 36.6 51.03 37.91Q51.03 39.22 51.36 40.64Q51.69 42.06 51.55 42.46Q51.4 42.86 51.2 43Q51.01 43.13 50.49 42.79Q49.98 42.45 49.55 41.78Q49.13 41.11 48.87 39.51Q48.61 37.91 48.73 35.73Q48.86 33.56 49.61 29.07Q50.37 24.58 50.42 22.66Q50.47 20.75 51.62 20.71Z"/>
          </Canvas>
          <Canvas x:Name="CatBodyWrap" Width="66" Height="44">
            <Canvas.RenderTransform>
              <ScaleTransform x:Name="CatBreath" ScaleX="1" ScaleY="1" CenterX="33" CenterY="22"/>
            </Canvas.RenderTransform>
            <Path Stretch="None" Width="66" Height="44" Fill="#DFE7F7"
                  Data="M38.31 5.42Q38.94 5.39 40.68 5.62Q42.43 5.85 43.95 6.32Q45.46 6.78 46.23 7.22Q47 7.66 47.89 8.42Q48.78 9.17 49.54 10.18Q50.3 11.18 51.31 13.46Q52.33 15.75 52.67 17.49Q53.01 19.24 52.96 21.5Q52.91 23.76 50.78 23.8Q48.64 23.83 47.64 23.19Q46.63 22.54 29.86 22.49Q13.09 22.44 13.09 21.88Q13.09 21.32 13.43 21.22Q13.77 21.12 13.95 20.76Q14.14 20.39 15.13 19.73Q16.12 19.07 16.2 18.83Q16.29 18.58 16.25 15.98Q16.21 13.38 14.65 12.52Q13.09 11.67 13.18 11.42Q13.28 11.18 14.89 11.14Q16.51 11.1 19.68 10.65Q22.86 10.2 24.92 9.52Q26.99 8.83 29.26 7.81Q31.53 6.78 33.16 6.32Q34.78 5.85 36.24 5.66Q37.69 5.46 38.31 5.42Z"/>
          </Canvas>
        </Canvas>
      </Grid>
    </Border>

    <!-- ========== 悬停提示气泡：本月还剩 N 项任务 ==========
         画在窗口内（方块上方是窗口的空透明区），窗口尺寸恒定所以气泡不会被裁；
         整体 IsHitTestVisible=False，不抢鼠标；位置每次显示前按小方块的屏幕位置算 -->
    <Canvas x:Name="TipLayer" Width="340" Height="507" IsHitTestVisible="False"
            Opacity="0" ClipToBounds="False">
      <Canvas x:Name="TipPanel" IsHitTestVisible="False">
        <Canvas.RenderTransform>
          <TranslateTransform x:Name="TipShift" X="0" Y="5"/>
        </Canvas.RenderTransform>
        <Border x:Name="TipBox" Background="#F00E121C" BorderBrush="#29FFFFFF" BorderThickness="1"
                CornerRadius="9" Padding="11,4,11,5">
          <StackPanel Orientation="Horizontal">
            <TextBlock x:Name="TipPre" Text="本月还剩" FontSize="12" Foreground="#DFE7F5" VerticalAlignment="Center"/>
            <TextBlock x:Name="TipNum" Text="3" FontSize="12" FontWeight="SemiBold" Foreground="#F2C089"
                       Margin="4,0,4,0" VerticalAlignment="Center"/>
            <TextBlock x:Name="TipPost" Text="项任务" FontSize="12" Foreground="#DFE7F5" VerticalAlignment="Center"/>
          </StackPanel>
        </Border>
        <!-- 向下箭头：顶边比气泡底边高 1px，盖住那一段边框线，视觉上敞口 -->
        <Path x:Name="TipArrowDown" Fill="#F00E121C" Stretch="None"
              Data="M0 0 L3.6 4.6 L7.2 0 Z"/>
        <!-- 向右箭头：小方块贴着屏幕上沿、上方放不下时改用 -->
        <Path x:Name="TipArrowRight" Fill="#F00E121C" Stretch="None" Visibility="Collapsed"
              Data="M0 0 L4.6 3.6 L0 7.2 Z"/>
      </Canvas>
    </Canvas>
  </Grid>
</Window>
'@

$xmlDoc = New-Object System.Xml.XmlDocument
$xmlDoc.LoadXml($xaml)
$win = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xmlDoc))

# ======================= 控件引用 =======================
$Root        = $win.FindName('Root')
$FullView    = $win.FindName('FullView')
$ContentLayer= $win.FindName('ContentLayer')
$ContentScale= $win.FindName('ContentScale')
$MiniView    = $win.FindName('MiniView')
$MiniScale   = $win.FindName('MiniScale')
$HeaderRow   = $win.FindName('HeaderRow')
$WeekHeader  = $win.FindName('WeekHeader')
$MonthText   = $win.FindName('MonthText')
$YearText    = $win.FindName('YearText')
$PrevBtn     = $win.FindName('PrevBtn')
$NextBtn     = $win.FindName('NextBtn')
$CollapseBtn = $win.FindName('CollapseBtn')
$CalGrid     = $win.FindName('CalGrid')
$DetailHead  = $win.FindName('DetailHead')
$ItemsPanel  = $win.FindName('ItemsPanel')
$AddWrap     = $win.FindName('AddWrap')
$AddBox      = $win.FindName('AddBox')
$FootText    = $win.FindName('FootText')
$MiniDate    = $win.FindName('MiniDate')
$MiniWd      = $win.FindName('MiniWd')
$MiniStrip   = $win.FindName('MiniStrip')
$StripShift  = $win.FindName('StripShift')
$StripCity   = $win.FindName('StripCity')
$StripTemp   = $win.FindName('StripTemp')
$StripUnit   = $win.FindName('StripUnit')
$CatLayer    = $win.FindName('CatLayer')
$CatTailRot  = $win.FindName('CatTailRot')
$TipLayer    = $win.FindName('TipLayer')
$TipPanel    = $win.FindName('TipPanel')
$TipShift    = $win.FindName('TipShift')
$TipBox      = $win.FindName('TipBox')
$TipPre      = $win.FindName('TipPre')
$TipNum      = $win.FindName('TipNum')
$TipPost     = $win.FindName('TipPost')
$TipArrowDown  = $win.FindName('TipArrowDown')
$TipArrowRight = $win.FindName('TipArrowRight')
$CatBreath   = $win.FindName('CatBreath')
$DialLayer   = $win.FindName('DialLayer')
$ArcPath     = $win.FindName('ArcPath')
$IconSun     = $win.FindName('IconSun')
$IconMoon    = $win.FindName('IconMoon')
$IconCloud   = $win.FindName('IconCloud')
$IconSnow    = $win.FindName('IconSnow')
$SunRotate   = $win.FindName('SunRotate')
$SunRayPath  = $win.FindName('SunRayPath')
$MoonPath    = $win.FindName('MoonPath')
$SnowPath    = $win.FindName('SnowPath')
$SnowRotate  = $win.FindName('SnowRotate')
$CloudDrift  = $win.FindName('CloudDrift')
$CloudShift  = $win.FindName('CloudShift')
$CloudGlow   = $win.FindName('CloudGlow')
$CloudCrescent = $win.FindName('CloudCrescent')
$CloudBody   = $win.FindName('CloudBody')
$CloudDrop1  = $win.FindName('CloudDrop1')
$CloudDrop2  = $win.FindName('CloudDrop2')
$CloudDrop3  = $win.FindName('CloudDrop3')
$DropShift1  = $win.FindName('DropShift1')
$DropShift2  = $win.FindName('DropShift2')
$DropShift3  = $win.FindName('DropShift3')

# ======================= 界面状态 =======================
$d0 = Get-Date
$script:ViewDate = [datetime]::new($d0.Year, $d0.Month, 1)
$script:Sel = $null
$script:IsMini = $false
$script:ItemPress = $null
$script:Editing = $false

function CellBg([string]$k) {
  if ($script:Sel -eq $k) { return Br '#1CFFFFFF' }
  return [System.Windows.Media.Brushes]::Transparent
}

# ======================= 渲染：星期表头 =======================
function Update-WeekHeader {
  $WeekHeader.Children.Clear()
  if ($script:State.SunFirst) {
    $order = @(
      @('日','#2FFFFFFF'), @('一','#47FFFFFF'), @('二','#47FFFFFF'), @('三','#47FFFFFF'),
      @('四','#47FFFFFF'), @('五','#47FFFFFF'), @('六','#2FFFFFFF'))
  } else {
    $order = @(
      @('一','#47FFFFFF'), @('二','#47FFFFFF'), @('三','#47FFFFFF'), @('四','#47FFFFFF'),
      @('五','#47FFFFFF'), @('六','#2FFFFFFF'), @('日','#2FFFFFFF'))
  }
  foreach ($it in $order) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $it[0]
    $tb.FontSize = 10
    $tb.Foreground = Br $it[1]
    $tb.HorizontalAlignment = 'Center'
    $WeekHeader.Children.Add($tb) | Out-Null
  }
}

# ======================= 渲染：日历 =======================
function RenderCalendar {
  $CalGrid.Children.Clear()
  Update-WeekHeader
  $y = $script:ViewDate.Year
  $m = $script:ViewDate.Month
  $MonthText.Text = "$m月"
  $YearText.Text = "$y"

  $first = [datetime]::new($y, $m, 1)
  # 周日在最前一列：直接用 DayOfWeek（日=0）；否则周一开头（偏移 +6 再取模）
  if ($script:State.SunFirst) { $offset = [int]$first.DayOfWeek }
  else { $offset = (([int]$first.DayOfWeek) + 6) % 7 }
  $dim = [datetime]::DaysInMonth($y, $m)
  $pm = $first.AddMonths(-1)
  $pdim = [datetime]::DaysInMonth($pm.Year, $pm.Month)
  $todayK = (Get-Date).ToString('yyyy-MM-dd')

  for ($i = 0; $i -lt 42; $i++) {
    $num = 0
    $k = $null
    $other = $false
    if ($i -lt $offset) {
      $num = $pdim - $offset + 1 + $i
      $other = $true
    } elseif ($i -lt ($offset + $dim)) {
      $num = $i - $offset + 1
      $k = ([datetime]::new($y, $m, $num)).ToString('yyyy-MM-dd')
    } else {
      $num = $i - $offset - $dim + 1
      $other = $true
    }

    $cell = New-Object System.Windows.Controls.Border
    $cell.CornerRadius = [System.Windows.CornerRadius]::new(11)
    $cell.Background = [System.Windows.Media.Brushes]::Transparent
    $cell.Margin = [System.Windows.Thickness]::new(1,0,1,0)

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.VerticalAlignment = 'Center'
    $sp.HorizontalAlignment = 'Center'

    $chip = New-Object System.Windows.Controls.Border
    $chip.Width = 22; $chip.Height = 22
    $chip.CornerRadius = [System.Windows.CornerRadius]::new(11)
    $chip.Background = [System.Windows.Media.Brushes]::Transparent

    $day = New-Object System.Windows.Controls.TextBlock
    $day.Text = "$num"
    $day.FontSize = 12
    $day.HorizontalAlignment = 'Center'
    $day.VerticalAlignment = 'Center'

    $items = @()
    if ($k -and $script:Data.ContainsKey($k)) { $items = @($script:Data[$k]) }
    $count = $items.Count

    # 周六日整体压暗一档，和工作日区分（周日在最前时压第 1、7 列，否则压第 6、7 列）
    if ($script:State.SunFirst) { $wkend = (($i % 7) -eq 0) -or (($i % 7) -eq 6) }
    else { $wkend = ($i % 7) -ge 5 }

    if ($other) {
      $day.Foreground = Br $(if ($wkend) { '#2EFFFFFF' } else { '#3DFFFFFF' })
      $sp.Opacity = 1
    } elseif ($k -eq $todayK) {
      $chip.Background = Br '#FF7FA9F7'
      $day.Foreground = Br '#FF080B11'
      $day.FontWeight = 'Bold'
    } elseif ($count -gt 0) {
      $day.Foreground = Br $(if ($wkend) { '#C7FFFFFF' } else { '#FFFFFFFF' })
      $day.FontWeight = 'SemiBold'
    } else {
      $day.Foreground = Br $(if ($wkend) { '#66E8EEFA' } else { '#C4E8EEFA' })
    }

    $chip.Child = $day
    $sp.Children.Add($chip) | Out-Null

    $bars = New-Object System.Windows.Controls.StackPanel
    $bars.Orientation = 'Horizontal'
    $bars.HorizontalAlignment = 'Center'
    $bars.Height = 3
    $bars.Margin = [System.Windows.Thickness]::new(0,2,0,0)
    # 圆点按任务逐条上色（2026-11-24 用户拍板：完成的灰下去）：完成=灰白，未完成=橙（今天=蓝）
    # 顺序与详情列表一致：未完成在前、完成在后
    $barBase = if ($k -eq $todayK) { '#7FA9F7' } else { '#F2A14B' }
    $barDone = '#66FFFFFF'
    $order = @()
    for ($b = 0; $b -lt $count; $b++) { if (-not (Get-ItemDone $items[$b])) { $order += $b } }
    for ($b = 0; $b -lt $count; $b++) { if ((Get-ItemDone $items[$b]))     { $order += $b } }
    $shown = [Math]::Min($count, 3)
    for ($b = 0; $b -lt $shown; $b++) {
      $bar = New-Object System.Windows.Shapes.Rectangle
      $bar.Width = 6; $bar.Height = 3
      $bar.RadiusX = 1.5; $bar.RadiusY = 1.5
      $bar.Fill = Br $(if (Get-ItemDone $items[$order[$b]]) { $barDone } else { $barBase })
      $bar.Margin = [System.Windows.Thickness]::new(0,0,2,0)
      $bars.Children.Add($bar) | Out-Null
    }
    $sp.Children.Add($bars) | Out-Null

    $cell.Child = $sp

    if ($other) {
      $cell.Opacity = 0.26
      $cell.IsHitTestVisible = $false
    } else {
      $cell.Tag = $k
      $cell.Background = CellBg $k
      $cell.AllowDrop = $true

      $cell.Add_MouseLeftButtonDown({
        param($s, $e)
        $key = [string]$s.Tag
        if ($script:Sel -eq $key) { $script:Sel = $null } else { $script:Sel = $key }
        RenderAll
        $e.Handled = $true
      })
      $cell.Add_MouseEnter({
        param($s, $e)
        if (-not $script:Sel -or [string]$s.Tag -ne $script:Sel) { $s.Background = Br '#10FFFFFF' }
      })
      $cell.Add_MouseLeave({
        param($s, $e)
        $s.Background = CellBg ([string]$s.Tag)
      })
      $cell.Add_DragOver({
        param($s, $e)
        if ($e.Data.GetDataPresent('calItem')) {
          $e.Effects = [System.Windows.DragDropEffects]::Move
          $s.Background = Br '#33E8A350'
          $e.Handled = $true
        }
      })
      $cell.Add_DragLeave({
        param($s, $e)
        $s.Background = CellBg ([string]$s.Tag)
      })
      $cell.Add_Drop({
        param($s, $e)
        $s.Background = CellBg ([string]$s.Tag)
        if (-not $e.Data.GetDataPresent('calItem')) { return }
        $raw = [string]$e.Data.GetData('calItem')
        $parts = $raw.Split('|')
        if ($parts.Count -ne 2) { return }
        $from = $parts[0]
        $idx = [int]$parts[1]
        $to = [string]$s.Tag
        if ($from -eq $to) { return }
        if (-not $script:Data.ContainsKey($from)) { return }
        $list = @($script:Data[$from])
        if ($idx -lt 0 -or $idx -ge $list.Count) { return }
        $txt = $list[$idx]
        $newFrom = @()
        for ($j = 0; $j -lt $list.Count; $j++) { if ($j -ne $idx) { $newFrom += $list[$j] } }
        if ($newFrom.Count -gt 0) { $script:Data[$from] = $newFrom } else { $script:Data.Remove($from) }
        if ($script:Data.ContainsKey($to)) { $script:Data[$to] = @($script:Data[$to]) + @($txt) }
        else { $script:Data[$to] = @($txt) }
        SaveData
        $script:Sel = $to
        RenderAll
        $e.Handled = $true
      })
    }

    $CalGrid.Children.Add($cell) | Out-Null
  }
}

# ======================= 渲染：条目行 =======================
# 条目统一取值：兼容旧版纯字符串和新版 {t, done} 对象（2026-11-24 勾选完成功能）
function Get-ItemText($item) {
  if ($null -eq $item) { return '' }
  if ($item -is [string]) { return [string]$item }
  return [string]$item.t
}
function Get-ItemDone($item) {
  if ($null -eq $item -or $item -is [string]) { return $false }
  return [bool]$item.done
}
function New-ItemObj([string]$t, [bool]$done) { return @{ t = $t; done = $done } }

function New-ItemRow {
  param([string]$dateKey, [int]$index, $item)

  $text = Get-ItemText $item
  $done = Get-ItemDone $item

  $row = New-Object System.Windows.Controls.Border
  $row.CornerRadius = [System.Windows.CornerRadius]::new(9)
  $row.Background = Br '#0BFFFFFF'
  $row.Padding = [System.Windows.Thickness]::new(8,5,7,5)
  $row.Margin = [System.Windows.Thickness]::new(0,0,0,5)
  $row.Cursor = [System.Windows.Input.Cursors]::SizeAll

  $g = New-Object System.Windows.Controls.Grid
  $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::new(0, 'Auto')
  $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = [System.Windows.GridLength]::new(1, 'Star')
  $c3 = New-Object System.Windows.Controls.ColumnDefinition; $c3.Width = [System.Windows.GridLength]::new(0, 'Auto')
  $g.ColumnDefinitions.Add($c1); $g.ColumnDefinitions.Add($c2); $g.ColumnDefinitions.Add($c3)

  # 勾选框（2026-11-24 用户需求：任务前可勾完成）：替代原装饰橙点
  # 未完成=空心圆角方框白30%描边；已完成=实心灰块（不打勾，用户拍板）
  $cb = New-Object System.Windows.Controls.Border
  $cb.Width = 9; $cb.Height = 9
  $cb.CornerRadius = [System.Windows.CornerRadius]::new(3)
  $cb.BorderThickness = [System.Windows.Thickness]::new(1)
  $cb.VerticalAlignment = 'Center'
  $cb.Margin = [System.Windows.Thickness]::new(1,0,8,0)
  $cb.Cursor = [System.Windows.Input.Cursors]::Hand
  [System.Windows.Controls.Grid]::SetColumn($cb, 0) | Out-Null

  if ($done) {
    # 完成态（2026-11-24 用户拍板）：实心灰框，不打勾；文字样式在 $tb 创建后统一设置
    $cb.Background = Br '#66FFFFFF'
    $cb.BorderBrush = Br '#66FFFFFF'
  } else {
    $cb.Background = [System.Windows.Media.Brushes]::Transparent
    $cb.BorderBrush = Br '#4DFFFFFF'
  }
  $g.Children.Add($cb) | Out-Null

  $tb = New-Object System.Windows.Controls.TextBlock
  $tb.Text = $text
  $tb.FontSize = 12.5
  $tb.Foreground = Br '#E9EEFA'
  $tb.VerticalAlignment = 'Center'
  $tb.TextTrimming = 'CharacterEllipsis'
  $tb.Cursor = [System.Windows.Input.Cursors]::IBeam
  $tb.ToolTip = '点一下改字，拖到别的日期可改期'
  [System.Windows.Controls.Grid]::SetColumn($tb, 1) | Out-Null
  $g.Children.Add($tb) | Out-Null

  # 完成态文字样式（勾选框在前面已建，这里补文字部分）：删除线 + 透明度降 50%
  if ($done) {
    $tb.TextDecorations = [System.Windows.TextDecorations]::Strikethrough
    $tb.Opacity = 0.5
  }

  $x = New-Object System.Windows.Controls.TextBlock
  $x.Text = '×'
  $x.FontSize = 13
  $x.Foreground = Br '#4DFFFFFF'
  $x.VerticalAlignment = 'Center'
  $x.Margin = [System.Windows.Thickness]::new(6,0,1,0)
  $x.Cursor = [System.Windows.Input.Cursors]::Hand
  [System.Windows.Controls.Grid]::SetColumn($x, 2) | Out-Null
  $g.Children.Add($x) | Out-Null

  $row.Child = $g

  # 拖动改期
  # 关键修复：$dateKey/$index 是函数局部变量，事件回调执行时已不可见（payload 会拼成 "|"，
  # Drop 拿到空来源、静默失败=拖不动）。挂在 $row.Tag 上，回调里从 $s.Tag 取。
  $row.Tag = @{ key = $dateKey; idx = $index }
  # 按下记录起点（行任意位置，含文字）；ItemPress 统一驱动「拖拽 or 点击编辑」
  $row.Add_PreviewMouseLeftButtonDown({
    param($s, $e)
    $script:ItemPress = @{ meta = $s.Tag; pt = $e.GetPosition($win) }
  })
  # 拖拽用 PreviewMouseMove：按下落在文字上时鼠标捕获在文本框，普通 MouseMove 不会到达行
  $row.Add_PreviewMouseMove({
    param($s, $e)
    if ($script:ItemPress -and $e.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
      $p = $e.GetPosition($win)
      $d = $script:ItemPress.pt
      if ([Math]::Abs($p.X - $d.X) -gt 4 -or [Math]::Abs($p.Y - $d.Y) -gt 4) {
        $script:ItemPress = $null
        $m = $s.Tag
        $payload = "$($m.key)|$($m.idx)"
        $dobj = New-Object System.Windows.DataObject('calItem', $payload)
        [System.Windows.DragDrop]::DoDragDrop($s, $dobj, [System.Windows.DragDropEffects]::Move) | Out-Null
      }
    }
  })
  $row.Add_PreviewMouseLeftButtonUp({
    param($s, $e)
    $script:ItemPress = $null
  })

  # 条目元数据：事件回调执行时看不到函数局部变量（$dateKey/$index/$g 会变 null，
  # 导致"键不能为 null"而点击没反应），所以把数据挂在元素 Tag 上，回调里从 $s.Tag 取
  $meta = @{ key = $dateKey; idx = $index; grid = $g }
  $tb.Tag = $meta
  $x.Tag  = $meta
  $cb.Tag = $meta

  # 勾选/取消完成：点框切换，不影响点字编辑（Handled 挡住）和拖拽改期
  $cb.Add_MouseLeftButtonDown({
    param($s, $e)
    $e.Handled = $true
    $m = $s.Tag
    if (-not $script:Data.ContainsKey($m.key)) { return }
    $list = @($script:Data[$m.key])
    if ($m.idx -ge $list.Count) { return }
    $list[$m.idx] = New-ItemObj (Get-ItemText $list[$m.idx]) (-not (Get-ItemDone $list[$m.idx]))
    $script:Data[$m.key] = $list
    SaveData
    RenderAll
  })

  # 点字改内容：松手且未移动才进编辑。原来按下即编辑，拖拽时编辑框会被意外打开，
  # 拖完失焦提交又把任务写回原日期（= 任务拖不走的根因之一）
  # 注意：编辑的按下状态必须用独立变量（TbPress）。行的 PreviewMouseUp（隧道，先触发）
  # 会清掉拖拽用的 ItemPress，若编辑也读 ItemPress 就永远等不到 → 点击编辑失效。
  $tb.Add_MouseLeftButtonDown({
    param($s, $e)
    $e.Handled = $true
    $script:TbPress = @{ meta = $s.Tag; pt = $e.GetPosition($win) }
  })
  $tb.Add_MouseLeftButtonUp({
    param($s, $e)
    try {
      if ($script:TbPress) {
        $p = $e.GetPosition($win)
        $d = $script:TbPress.pt
        if ([Math]::Abs($p.X - $d.X) -le 4 -and [Math]::Abs($p.Y - $d.Y) -le 4) {
          $m = $script:TbPress.meta
          Start-Edit -grid $m.grid -tb $s -dateKey $m.key -index $m.idx
        }
      }
    } finally { $script:TbPress = $null }
  })

  # 删除
  $x.Add_MouseLeftButtonDown({
    param($s, $e)
    $e.Handled = $true
    $m = $s.Tag
    $dateKey = $m.key
    $index = $m.idx
    if (-not $script:Data.ContainsKey($dateKey)) { return }
    $list = @($script:Data[$dateKey])
    $new = @()
    for ($j = 0; $j -lt $list.Count; $j++) { if ($j -ne $index) { $new += $list[$j] } }
    if ($new.Count -gt 0) { $script:Data[$dateKey] = $new } else { $script:Data.Remove($dateKey) }
    SaveData
    RenderAll
  })

  return $row
}

# ======================= 原地编辑 =======================
function Start-Edit {
  param($grid, $tb, [string]$dateKey, [int]$index)
  if ($script:Editing) { return }
  $script:Editing = $true
  $tb.Visibility = 'Collapsed'

  $box = New-Object System.Windows.Controls.TextBox
  $box.Text = $tb.Text
  $box.FontSize = 12.5
  $box.Background = Br '#14FFFFFF'
  $box.Foreground = Br '#FFFFFF'
  $box.BorderThickness = [System.Windows.Thickness]::new(0)
  $box.Padding = [System.Windows.Thickness]::new(3,0,3,0)
  $box.CaretBrush = Br '#F2A14B'
  $box.VerticalAlignment = 'Center'
  $box.MaxLength = 40
  [System.Windows.Controls.Grid]::SetColumn($box, 1) | Out-Null
  $g2 = $grid
  $g2.Children.Add($box) | Out-Null
  $box.Focus() | Out-Null
  $box.SelectAll()

  # 同样的作用域问题：回调里拿不到函数局部变量，把 key/idx/commit 挂在 box.Tag，
  # 回调里从 $s.Tag 取，commitAction 通过参数拿到 box（含 Tag）
  $commitAction = {
    param([bool]$ok, $b)
    if (-not $script:Editing) { return }
    $script:Editing = $false
    $m = $b.Tag
    $k = $m.key
    $i = $m.idx
    $v = $b.Text.Trim()
    if ($ok) {
      if ($v) {
        $list = @($script:Data[$k])
        # 改字保留完成态（条目已对象化）
        $list[$i] = New-ItemObj $v (Get-ItemDone $list[$i])
        $script:Data[$k] = $list
      } else {
        $list = @($script:Data[$k])
        $new = @()
        for ($j = 0; $j -lt $list.Count; $j++) { if ($j -ne $i) { $new += $list[$j] } }
        if ($new.Count -gt 0) { $script:Data[$k] = $new } else { $script:Data.Remove($k) }
      }
      SaveData
    }
    RenderAll
  }
  $box.Tag = @{ key = $dateKey; idx = $index; commit = $commitAction }

  $box.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq 'Enter') { & $s.Tag.commit $true $s; $e.Handled = $true }
    elseif ($e.Key -eq 'Escape') { & $s.Tag.commit $false $s; $e.Handled = $true }
  })
  $box.Add_LostFocus({
    param($s, $e)
    if ($script:Editing) { & $s.Tag.commit $true $s }
  })
}

# ======================= 渲染：详情 =======================
function RenderDetail {
  $ItemsPanel.Children.Clear()
  if (-not $script:Sel) {
    $DetailHead.Text = '点任意一天，写下截稿的事'
    $AddWrap.Visibility = 'Collapsed'
    return
  }
  $d = [datetime]::ParseExact($script:Sel, 'yyyy-MM-dd', $null)
  $wd = '日一二三四五六'[[int]$d.DayOfWeek]
  $DetailHead.Text = "$($d.Month)月$($d.Day)日 · 周$wd"
  $AddWrap.Visibility = 'Visible'

  $list = @()
  if ($script:Data.ContainsKey($script:Sel)) { $list = @($script:Data[$script:Sel]) }

  if ($list.Count -eq 0) {
    $empty = New-Object System.Windows.Controls.TextBlock
    $empty.Text = '还没有安排'
    $empty.FontSize = 11.5
    $empty.Foreground = Br '#42FFFFFF'
    $empty.Margin = [System.Windows.Thickness]::new(3,2,0,0)
    $ItemsPanel.Children.Add($empty) | Out-Null
  } else {
    # 完成的沉底（2026-11-24 用户拍板）：未完成按原顺序在前，完成按原顺序在后；
    # 行仍携带列表里的真实 index，编辑/删除/拖拽/勾选都按原索引定位
    $order = @()
    for ($i = 0; $i -lt $list.Count; $i++) { if (-not (Get-ItemDone $list[$i])) { $order += $i } }
    for ($i = 0; $i -lt $list.Count; $i++) { if ((Get-ItemDone $list[$i]))     { $order += $i } }
    foreach ($i in $order) {
      $ItemsPanel.Children.Add((New-ItemRow -dateKey $script:Sel -index $i -item $list[$i])) | Out-Null
    }
  }
}

# ======================= 渲染：底部统计 =======================
function RenderFoot {
  $y = $script:ViewDate.Year
  $m = $script:ViewDate.Month
  $dim = [datetime]::DaysInMonth($y, $m)
  $today = (Get-Date).Date
  $days = @()
  for ($dd = 1; $dd -le $dim; $dd++) {
    $k = ([datetime]::new($y, $m, $dd)).ToString('yyyy-MM-dd')
    if ($script:Data.ContainsKey($k) -and @($script:Data[$k]).Count -gt 0) { $days += $dd }
  }
  if ($days.Count -eq 0) {
    $FootText.Text = '本月还没有截稿安排'
    return
  }
  $future = @($days | Where-Object { [datetime]::new($y, $m, $_) -ge $today })
  # 剩余任务数：与悬停气泡同口径——本月今天及以后未勾完成的条目（翻看过去月份时从当月 1 号起算）
  # 最近日期（2026-11-24 用户拍板）：最近一个还有未勾任务的日期（只显示「日」，不带月份）
  $remain = 0
  $nextUndone = $null
  $fromDay = if ([datetime]::new($y, $m, 1) -lt $today) { $today.Day } else { 1 }
  for ($dd = $fromDay; $dd -le $dim; $dd++) {
    $k = ([datetime]::new($y, $m, $dd)).ToString('yyyy-MM-dd')
    if ($script:Data.ContainsKey($k)) {
      foreach ($it in @($script:Data[$k])) {
        if (-not (Get-ItemDone $it)) { $remain++; if ($null -eq $nextUndone) { $nextUndone = $dd } }
      }
    }
  }
  if ($null -ne $nextUndone) {
    $FootText.Text = "本月有 $($days.Count) 个截稿日   ·   剩余 $remain 个任务   ·   最近 ${nextUndone}日"
  } else {
    $FootText.Text = "本月有 $($days.Count) 个截稿日   ·   剩余 $remain 个任务   ·   本月已全部到期"
  }
}

# ======================= 小方块：天气轨迹美术 =======================
# 所有几何都建在 66x66 坐标系里、以 (33,33) 为图标原点，再用 TranslateTransform 摆到弧线上。
function New-EG([double]$cx, [double]$cy, [double]$r) {
  $pt = [System.Windows.Point]::new($cx, $cy)
  return New-Object System.Windows.Media.EllipseGeometry -ArgumentList $pt, $r, $r
}
function New-LG([double]$x1, [double]$y1, [double]$x2, [double]$y2) {
  $g = New-Object System.Windows.Media.LineGeometry
  $g.StartPoint = [System.Windows.Point]::new($x1, $y1)
  $g.EndPoint   = [System.Windows.Point]::new($x2, $y2)
  return $g
}

function Initialize-MiniArt {
  # 太阳：8 道细光（-112.5° 起，每 45° 一道），外端只到 3.9，66px 里不糊
  $gg = New-Object System.Windows.Media.GeometryGroup
  $gg.FillRule = [System.Windows.Media.FillRule]::Nonzero
  for ($i = 0; $i -lt 8; $i++) {
    $a = (-112.5 + $i * 45) * [Math]::PI / 180
    $c = [Math]::Cos($a); $s = [Math]::Sin($a)
    $gg.Children.Add((New-LG (33 + $c * 2.95) (33 + $s * 2.95) (33 + $c * 3.9) (33 + $s * 3.9))) | Out-Null
  }
  $SunRayPath.Data = $gg

  # 月亮：一个圆减去偏移的小圆（遮罩挖月牙的等价做法）
  $mo = New-EG 33 33 2.35
  $mc = New-EG 35.35 31.14 1.95
  $MoonPath.Data = [System.Windows.Media.Geometry]::Combine($mo, $mc,
    [System.Windows.Media.GeometryCombineMode]::Exclude, [System.Windows.Media.Transform]$null)

  # 云：三团正圆 + 圆角底座并成一个 GeometryGroup —— 单一填充，重叠处不会加深、也不会有接缝
  $cg = New-Object System.Windows.Media.GeometryGroup
  $cg.FillRule = [System.Windows.Media.FillRule]::Nonzero
  $cg.Children.Add((New-EG (33 - 2.85) (33 + 1.05) 0.95)) | Out-Null
  $cg.Children.Add((New-EG (33 - 0.35) (33 - 0.35) 2.35)) | Out-Null
  $cg.Children.Add((New-EG (33 + 2.45) (33 + 0.70) 1.30)) | Out-Null
  $rg = New-Object System.Windows.Media.RectangleGeometry
  $rg.Rect = [System.Windows.Rect]::new((33 - 2.85), (33 + 0.55), 5.30, 1.45)
  $rg.RadiusX = 0.72; $rg.RadiusY = 0.72
  $cg.Children.Add($rg) | Out-Null
  $CloudBody.Data = $cg

  # 夜里云边的极细月牙（下半截被云挡住）
  $co = New-EG (33 + 2.30) (33 - 0.88) 1.18
  $cc = New-EG (33 + 2.54) (33 - 0.72) 1.12
  $CloudCrescent.Data = [System.Windows.Media.Geometry]::Combine($co, $cc,
    [System.Windows.Media.GeometryCombineMode]::Exclude, [System.Windows.Media.Transform]$null)

  # 雨滴（无云·斜雨线，2026-11-18 用户拍板 E 方案）：雨天不显示云，只画三根粗斜雨线，
  # 几何画在画布中心 (33,33) 附近（无云时图标压线点=雨滴组中心）
  $CloudDrop1.Data = New-LG 31.9 30.8 30.9 34.5
  $CloudDrop2.Data = New-LG 33.9 30.2 32.9 33.9
  $CloudDrop3.Data = New-LG 35.9 30.8 34.9 34.5

  # 雪：6 主枝 + 每枝在 1.65 处向两侧 ±60° 伸 0.92 侧枝
  $sg = New-Object System.Windows.Media.GeometryGroup
  $sg.FillRule = [System.Windows.Media.FillRule]::Nonzero
  for ($i = 0; $i -lt 6; $i++) {
    $a = $i * 60 * [Math]::PI / 180
    $c = [Math]::Cos($a); $s = [Math]::Sin($a)
    $sg.Children.Add((New-LG 33 33 (33 + $c * 2.9) (33 + $s * 2.9))) | Out-Null
    $bx = 33 + $c * 1.65; $by = 33 + $s * 1.65
    foreach ($sgn in @(-1, 1)) {
      $ta = $a + $sgn * [Math]::PI / 3
      $tc = [Math]::Cos($ta); $ts = [Math]::Sin($ta)
      $sg.Children.Add((New-LG $bx $by ($bx + $tc * 0.92) ($by + $ts * 0.92))) | Out-Null
    }
  }
  $SnowPath.Data = $sg
}

# 天气图标统一放大倍数（2026-11-18 用户拍板「整体放大 0.5 倍」= ×1.5）
# 原因：云只有 7.5×4.7px、雨滴线 0.95px，阴天和雨天在小方块上几乎分不清。
# 缩放锚在画布中心 (33,33)——也就是图标压线的那个点，放大后仍然跨在弧线上、不偏移。
$script:IconScale = 1.5
function Set-IconPos($canvas, [double]$ax, [double]$ay) {
  $tg = $canvas.RenderTransform
  if (-not ($tg -is [System.Windows.Media.TransformGroup])) {
    # 先按中心缩放，再平移到弧线上的目标点（TransformGroup 按顺序作用）
    $sc = New-Object System.Windows.Media.ScaleTransform
    $sc.ScaleX = $script:IconScale; $sc.ScaleY = $script:IconScale
    $sc.CenterX = 33; $sc.CenterY = 33
    $tt = New-Object System.Windows.Media.TranslateTransform
    $tg = New-Object System.Windows.Media.TransformGroup
    [void]$tg.Children.Add($sc)
    [void]$tg.Children.Add($tt)
    $canvas.RenderTransform = $tg
  }
  $tt = $tg.Children[1]
  $tt.X = $ax - 33
  $tt.Y = $ay - 33
}

function Show-Icon($c, [bool]$on) {
  if ($on) { $c.Visibility = 'Visible'; $c.Opacity = 1 }
  else { $c.Visibility = 'Collapsed'; $c.Opacity = 0 }
}

# ---- 天气状态 ----
$script:Wx = @{ Ready = $false; HasData = $false; Kind = 'sunny'; Sunrise = 410; Sunset = 1020; Temp = $null
                FetchAt = [datetime]::MinValue; NextTry = [datetime]::MinValue
                FetchStart = [datetime]::MinValue; FailCount = 0 }
$script:WxFetching = $false
$script:MiniDay = (Get-Date).Date

# ---- 位置（IP 定位 / 手动指定）----
# 2026-11-18：原来经纬度写死深圳，别人在上海也看深圳天气，必须按本机位置走。
# 顺序：手动选择 > 上次成功的缓存 > IP 定位（api.ip.sb）；全失败就宁可不显示天气，也不显示错城市。
$script:Cities = [ordered]@{
  '北京' = @(39.9042, 116.4074); '上海' = @(31.2304, 121.4737)
  '广州' = @(23.1291, 113.2644); '深圳' = @(22.5431, 114.0579)
  '成都' = @(30.5728, 104.0668); '杭州' = @(30.2741, 120.1551)
  '武汉' = @(30.5928, 114.3055); '西安' = @(34.3416, 108.9398)
  '南京' = @(32.0603, 118.7969); '重庆' = @(29.5630, 106.5516)
  '天津' = @(39.3434, 117.3616); '苏州' = @(31.2989, 120.5853)
  '长沙' = @(28.2282, 112.9388); '郑州' = @(34.7466, 113.6254)
  '青岛' = @(36.0671, 120.3826); '沈阳' = @(41.8057, 123.4315)
  '厦门' = @(24.4798, 118.0894); '昆明' = @(25.0389, 102.7183)
  '哈尔滨' = @(45.8038, 126.5349); '乌鲁木齐' = @(43.8256, 87.6168)
  '福州' = @(26.0745, 119.2965); '合肥' = @(31.8206, 117.2272)
  '济南' = @(36.6512, 117.1201); '大连' = @(38.9140, 121.6147)
  '南宁' = @(22.8170, 108.3665); '南昌' = @(28.6820, 115.8579)
  '贵阳' = @(26.6477, 106.6302); '太原' = @(37.8706, 112.5489)
  '石家庄' = @(38.0428, 114.5149); '兰州' = @(36.0611, 103.8343)
  '海口' = @(20.0444, 110.1999); '长春' = @(43.8171, 125.3235)
}
# 城市 adcode（阿里 DataV 区级边界数据用）。直辖市用省级 adcode（区的 geojson 挂在省级下）。
$script:CityAdcodes = @{
  '北京' = '110000'; '上海' = '310000'; '广州' = '440100'; '深圳' = '440300'
  '成都' = '510100'; '杭州' = '330100'; '武汉' = '420100'; '西安' = '610100'
  '南京' = '320100'; '重庆' = '500000'; '天津' = '120000'; '苏州' = '320500'
  '长沙' = '430100'; '郑州' = '410100'; '青岛' = '370200'; '沈阳' = '210100'
  '厦门' = '350200'; '昆明' = '530100'; '哈尔滨' = '230100'; '乌鲁木齐' = '650100'
  '福州' = '350100'; '合肥' = '340100'; '济南' = '370100'; '大连' = '210200'
  '南宁' = '450100'; '南昌' = '360100'; '贵阳' = '520100'; '太原' = '140100'
  '石家庄' = '130100'; '兰州' = '620100'; '海口' = '460100'; '长春' = '220100'
}
# api.ip.sb 返回英文城市名，映射成中文再显示
$script:CityEn2Cn = @{
  'Beijing'='北京'; 'Shanghai'='上海'; 'Guangzhou'='广州'; 'Shenzhen'='深圳'
  'Chengdu'='成都'; 'Hangzhou'='杭州'; 'Wuhan'='武汉'; 'Xian'="西安"; "Xi'an"="西安"
  'Nanjing'='南京'; 'Chongqing'='重庆'; 'Tianjin'='天津'; 'Suzhou'='苏州'
  'Changsha'='长沙'; 'Zhengzhou'='郑州'; 'Qingdao'='青岛'; 'Shenyang'='沈阳'
  'Xiamen'='厦门'; 'Kunming'='昆明'; 'Harbin'='哈尔滨'; 'Urumqi'='乌鲁木齐'
  'Fuzhou'='福州'; 'Hefei'='合肥'; 'Jinan'='济南'; 'Dalian'='大连'
  'Nanning'='南宁'; 'Nanchang'='南昌'; 'Guiyang'='贵阳'; 'Taiyuan'='太原'
  'Shijiazhuang'='石家庄'; 'Lanzhou'='兰州'; 'Haikou'='海口'; 'Changchun'='长春'
}
$script:GeoFetching = $false
$script:GeoStart = [datetime]::MinValue
$script:GeoNextTry = [datetime]::MinValue
$script:GeoRefreshMin = 360   # 6 小时复查一次（换城市/IP 能跟上）

function Get-GeoReady { return ($null -ne $script:State.GeoLat -and $null -ne $script:State.GeoLon) }

function Set-GeoCity([string]$name) {
  # 手动选城市：写进 State，立即生效（不再看 IP）
  if (-not $script:Cities.Contains($name)) { return }
  $c = $script:Cities[$name]
  $script:State.GeoLat = [double]$c[0]
  $script:State.GeoLon = [double]$c[1]
  $script:State.GeoCity = $name
  $script:State.GeoDistrict = ''
  $script:State.GeoIp = ''
  $script:State.GeoAt = Get-Date
  $script:State.GeoManual = $true
  $script:Wx.HasData = $false      # 换了城市，旧城市的天气/日出作废
  $script:Wx.Ready = $false
  $script:Wx.NextTry = [datetime]::MinValue
  SaveState
  Apply-MiniArt
  Update-Weather
  Log "geo manual city=$name lat=$($c[0]) lon=$($c[1])"
}

function Set-GeoAuto {
  # 回到自动定位
  $script:State.GeoManual = $false
  $script:State.GeoAt = [datetime]::MinValue
  $script:State.GeoDistrict = ''
  SaveState
  $script:GeoNextTry = [datetime]::MinValue
  Update-Geo
}

# 手动选区（2026-11-18 用户要求精确到区）：坐标用区中心点，天气/日出按区算
function Set-GeoDistrict([string]$city, [string]$district, [double]$lat, [double]$lon) {
  $script:State.GeoLat = $lat
  $script:State.GeoLon = $lon
  $script:State.GeoCity = $city
  $script:State.GeoDistrict = $district
  $script:State.GeoIp = ''
  $script:State.GeoAt = Get-Date
  $script:State.GeoManual = $true
  $script:Wx.HasData = $false      # 换了位置，旧天气/日出作废
  $script:Wx.Ready = $false
  $script:Wx.NextTry = [datetime]::MinValue
  SaveState
  Apply-MiniArt
  Update-Weather
  Log "geo manual district=$district city=$city lat=$lat lon=$lon"
}

# 区列表：DataV geojson（区名 + 区政府驻地坐标）。区划几乎不变，本地永久缓存。
function Get-Districts([string]$adcode) {
  $out = @()
  $cacheDir = Join-Path $AppDir 'district-cache'
  $cache = Join-Path $cacheDir ($adcode + '.json')
  $raw = $null
  try {
    if (Test-Path $cache) {
      $raw = Get-Content $cache -Raw -Encoding UTF8
    } else {
      $req = [System.Net.HttpWebRequest]::Create("https://geo.datav.aliyun.com/areas_v3/bound/${adcode}_full.json")
      $req.Timeout = 5000
      $req.ReadWriteTimeout = 5000
      $req.UserAgent = 'deadline-calendar-widget'
      $resp = $req.GetResponse()
      $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      $raw = $sr.ReadToEnd()
      $sr.Close(); $resp.Close()
      if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory -Path $cacheDir | Out-Null }
      [System.IO.File]::WriteAllText($cache, $raw, (New-Object System.Text.UTF8Encoding $false))
    }
    $o = $raw | ConvertFrom-Json
    foreach ($f in $o.features) {
      $p = $f.properties
      $c = $p.center
      if ($null -eq $c) { $c = $p.centroid }
      if ($null -ne $c -and @($c).Count -ge 2) {
        $out += @{ Name = [string]$p.name; Lon = [double]$c[0]; Lat = [double]$c[1] }
      }
    }
  } catch {
    Log "districts fetch failed: $($_.Exception.Message)"
  }
  return @($out)
}

function Finish-Geo([double]$lat, [double]$lon, [string]$ip, [string]$city) {
  # 请求期间用户手动选了城市：丢掉这次 IP 结果，手动优先
  if ($script:State.GeoManual) { $script:GeoFetching = $false; Log 'geo ignore (manual picked)'; return }
  # 坐标变了就作废旧城市的天气/日出（否则会拿新坐标配旧日出弧）
  $moved = ($null -eq $script:State.GeoLat -or
            [Math]::Abs([double]$script:State.GeoLat - $lat) -gt 0.05 -or
            [Math]::Abs([double]$script:State.GeoLon - $lon) -gt 0.05)
  $script:State.GeoLat = $lat
  $script:State.GeoLon = $lon
  $script:State.GeoIp = $ip
  $script:State.GeoDistrict = ''
  if ($city) { $script:State.GeoCity = $city }
  $script:State.GeoAt = Get-Date
  if ($moved) {
    $script:Wx.HasData = $false
    $script:Wx.Ready = $false
    $script:Wx.NextTry = [datetime]::MinValue
  }
  SaveState
  Apply-MiniArt
  # 坐标没变且已有天气数据就不用重复请求（同城启动只查一次）
  if ($moved -or -not $script:Wx.HasData) { Update-Weather }
  Log "geo ip=$ip lat=$lat lon=$lon city=$($script:State.GeoCity) moved=$moved"
}

function Fail-Geo([string]$why) {
  $script:GeoFetching = $false
  $script:GeoNextTry = (Get-Date).AddSeconds(90)
  # 有缓存位置就继续用缓存，天气照常（只影响下次复查时间）
  Log "geo failed: $why (cached=$(Get-GeoReady))"
}

# 异步取位置，不阻塞 UI；两个源互为备份
function Update-Geo {
  if ($script:State.GeoManual) { return }        # 手动指定城市时不做 IP 定位
  if ($script:GeoFetching) {
    if (((Get-Date) - $script:GeoStart).TotalSeconds -lt 20) { return }
    $script:GeoFetching = $false
    Log "geo stuck >20s, unlocking"
  }
  $script:GeoFetching = $true
  $script:GeoStart = Get-Date
  try {
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
    $wc.add_DownloadStringCompleted({
      param($s, $e)
      try {
        if ($null -ne $e.Error) { throw $e.Error }
        $o = $e.Result | ConvertFrom-Json
        $lat = [double]$o.latitude
        $lon = [double]$o.longitude
        $ip  = [string]$o.ip
        $en  = [string]$o.city
        $cn  = ''
        if ($en -and $script:CityEn2Cn.ContainsKey($en)) { $cn = $script:CityEn2Cn[$en] }
        elseif ($en) { $cn = $en }               # 不在表里的城市先显示英文，别硬猜
        if (-not $cn) { $cn = [string]$o.region }
        $script:GeoFetching = $false
        $script:GeoNextTry = (Get-Date).AddMinutes($script:GeoRefreshMin)
        Finish-Geo $lat $lon $ip $cn
      } catch {
        $script:GeoFetching = $false
        Try-GeoBackup
      } finally {
        try { $s.Dispose() } catch {}
      }
    })
    $wc.DownloadStringAsync([System.Uri]::new('https://api.ip.sb/geoip'))
  } catch {
    $script:GeoFetching = $false
    Try-GeoBackup
  }
}

# 备用源：ip.zxinc.org 给中文「国–省–市」，坐标查内置城市表
function Try-GeoBackup {
  try {
    $wc2 = New-Object System.Net.WebClient
    $wc2.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
    $wc2.add_DownloadStringCompleted({
      param($s2, $e2)
      try {
        if ($null -ne $e2.Error) { throw $e2.Error }
        $o2 = $e2.Result | ConvertFrom-Json
        $loc = [string]$o2.location           # 中国–辽宁–沈阳
        $parts = @($loc -split '–')
        $ip = [string]$o2.myip
        $cityName = ''
        if ($parts.Count -ge 3 -and $parts[2]) { $cityName = $parts[2] }
        elseif ($parts.Count -ge 2) { $cityName = $parts[1] }
        $cityName = ($cityName -replace '市$', '')
        if ($script:Cities.Contains($cityName)) {
          $c = $script:Cities[$cityName]
          $script:GeoNextTry = (Get-Date).AddMinutes($script:GeoRefreshMin)
          Finish-Geo ([double]$c[0]) ([double]$c[1]) $ip $cityName
        } else {
          Fail-Geo "backup city not in table: $loc"
        }
      } catch {
        Fail-Geo "backup: $($_.Exception.Message)"
      } finally {
        try { $s2.Dispose() } catch {}
      }
    })
    $wc2.DownloadStringAsync([System.Uri]::new('https://ip.zxinc.org/api.php?type=json'))
  } catch {
    Fail-Geo "backup start: $($_.Exception.Message)"
  }
}

function Convert-WxCode([int]$code) {
  if ($code -eq 0 -or $code -eq 1) { return 'sunny' }
  if ($code -eq 2 -or $code -eq 3 -or $code -eq 45 -or $code -eq 48) { return 'cloud' }
  if ($code -eq 71 -or $code -eq 73 -or $code -eq 75 -or $code -eq 77 -or $code -eq 85 -or $code -eq 86) { return 'snow' }
  if ($code -ge 51) { return 'rain' }
  return 'cloud'
}

function Apply-MiniArt {
  $showSun = $false; $showMoon = $false; $showCloud = $false; $showSnow = $false
  $night = $false; $rain = $false

  if ($script:Wx.Ready) {
    $now = Get-Date
    $mins = $now.Hour * 60 + $now.Minute
    $span = [double]($script:Wx.Sunset - $script:Wx.Sunrise)
    if ($span -le 0) { $span = 1 }
    $raw = ($mins - $script:Wx.Sunrise) / $span
    $night = ($raw -lt 0 -or $raw -gt 1)
    $t = [Math]::Min(1.0, [Math]::Max(0.0, $raw))

    # 地平线二次贝塞尔上的点（2026-11-24 用户拍板方案A+抬4：端点收到 (14,56)/(52,56)，
    # 控制点 40 → 顶点 48，图标全天离方块边更远；与 XAML 里 ArcPath 虚线数字保持一致）
    $u = 1 - $t
    $ax = $u * $u * 14 + 2 * $u * $t * 33 + $t * $t * 52
    $ay = $u * $u * 56 + 2 * $u * $t * 40 + $t * $t * 56

    switch ($script:Wx.Kind) {
      'sunny' { if ($night) { $showMoon = $true } else { $showSun = $true } }
      'cloud' { $showCloud = $true }
      'rain'  { $showCloud = $true; $rain = $true }
      'snow'  { $showSnow = $true }
      default { $showSun = $true }
    }

    # 圆的圆心压线；云按高度中心压线（+0.35）
    $dy = 0.0
    if ($showCloud) {
      $dy = 0.35
      Set-IconPos $IconCloud $ax ($ay + $dy)
      $CloudBody.Fill = $win.Resources[$(if ($night) { 'CloudNightBrush' } else { 'CloudDayBrush' })]
      $CloudDrift.Opacity = $(if ($night) { 0.88 } else { 0.93 })
      $CloudCrescent.Visibility = $(if ($night) { 'Visible' } else { 'Collapsed' })
      $CloudGlow.Visibility = $(if ($night) { 'Visible' } else { 'Collapsed' })
      if ($rain) {
        # 雨天只留雨、不要云（2026-11-18 用户拍板 E 方案）：藏云身，IconCloud 画布只承载雨滴；
        # 多云/阴天仍走白云，互不影响
        $CloudBody.Visibility = 'Collapsed'
        $CloudCrescent.Visibility = 'Collapsed'
        $CloudGlow.Visibility = 'Collapsed'
      } else {
        $CloudBody.Visibility = 'Visible'
      }
      $dv = $(if ($rain) { 'Visible' } else { 'Collapsed' })
      $CloudDrop1.Visibility = $dv
      $CloudDrop2.Visibility = $dv
      $CloudDrop3.Visibility = $dv
    }
    if ($showSun)  { Set-IconPos $IconSun  $ax ($ay + $dy) }
    if ($showMoon) { Set-IconPos $IconMoon $ax ($ay + $dy) }
    if ($showSnow) { Set-IconPos $IconSnow $ax ($ay + $dy) }
  }

  Show-Icon $IconSun   $showSun
  Show-Icon $IconMoon  $showMoon
  Show-Icon $IconCloud $showCloud
  Show-Icon $IconSnow  $showSnow
  $DialLayer.Visibility = $(if ($script:Wx.Ready) { 'Visible' } else { 'Collapsed' })

  # 城市名跟星期同行（「周三 · 广州」），让别人一眼看出这是本地天气；
  # 单独放弧线下面会和云/雨图标挤在一起
  Update-MiniWd

  Update-WxAnim
}

# 动画只在「小方块可见且窗口没被藏起来」时跑，展开/隐藏时停掉，不占 CPU
function Update-WxAnim {
  $SunRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
  $SnowRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
  $CloudShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
  foreach ($p in @($CloudDrop1, $CloudDrop2, $CloudDrop3)) {
    $p.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  }
  foreach ($d in @($DropShift1, $DropShift2, $DropShift3)) {
    $d.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
  }

  Update-CatAnim    # 猫的摆尾跟小方块一起启停（猫身静止，2026-11-12 拍板）

  if (-not ($script:IsMini -and $script:Wx.Ready -and $win.Visibility -eq 'Visible')) { return }

  switch ($script:Wx.Kind) {
    'sunny' {
      if ($IconSun.Visibility -eq 'Visible') {
        $a = New-Object System.Windows.Media.Animation.DoubleAnimation
        $a.From = 0; $a.To = 360
        $a.Duration = [System.Windows.Duration]::new([TimeSpan]::FromSeconds(130))
        $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $SunRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $a)
      }
    }
    'snow' {
      $a = New-Object System.Windows.Media.Animation.DoubleAnimation
      $a.From = 0; $a.To = 360
      $a.Duration = [System.Windows.Duration]::new([TimeSpan]::FromSeconds(22))
      $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
      $SnowRotate.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $a)
    }
    'cloud' {
      # 云的起伏浮游已去掉（2026-11-23 用户拍板）：云静止在弧线上
    }
    'rain' {
      # 云的起伏浮游已去掉（2026-11-23 用户拍板）；雨天只保留雨滴下落
      $idx = 0
      foreach ($pair in @(@($CloudDrop1, $DropShift1), @($CloudDrop2, $DropShift2), @($CloudDrop3, $DropShift3))) {
        Start-DropAnim $pair[0] $pair[1] ([double]($idx * 550))
        $idx = $idx + 1
      }
    }
  }
}

# 猫的摆尾：只在「小方块可见且窗口没被藏起来」时跑（天气没取到也照跑）。
# 猫身完全静止（2026-11-12 用户拍板）：呼吸缩放在 100% 缩放屏上总行程只有约 2px，
# 被像素格量化成「冻结→跳一格」，怎么调幅度都不自然，干脆去掉，只留摆尾。
# 关键：Apply-MiniArt 每分钟都会进来（校准太阳位置），动画不能每次都清了重加，
# 否则摆尾每 60s 被硬重置一次（从 0° 重新开始）。只有状态变化时才真正重启。
$script:CatAnimOn = $null
function Update-CatAnim {
  $want = ($script:IsMini -and $win.Visibility -eq 'Visible')
  if ($want -eq $script:CatAnimOn) { return }
  $script:CatAnimOn = $want

  $CatBreath.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
  $CatBreath.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
  $CatTailRot.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
  if (-not $want) { return }

  # 摆尾：4.6s 一轮，左摆 6.5° → 右摆 4.5° → 小幅回摆 2.5°，慢慢悠悠不匀速；
  # 轴在尾根（51.5,22，藏在身体后面），越到尾尖摆幅越大
  $tk = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
  $tk.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  foreach ($k in @(@(0.0, 0.0), @(1.2, 6.5), @(2.53, -4.5), @(3.59, 2.5), @(4.6, 0.0))) {
    $f = New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame
    $f.KeyTime = [TimeSpan]::FromSeconds([double]$k[0])
    $f.Value = [double]$k[1]
    $e2 = New-Object System.Windows.Media.Animation.SineEase
    $e2.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseInOut
    $f.EasingFunction = $e2
    [void]$tk.KeyFrames.Add($f)
  }
  $CatTailRot.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $tk)
}

# 云的起伏浮游已移除（2026-11-23 用户拍板）：原为 7.5s 一个来回、设定幅度 0.45 的浮游。
# 移除原因：像素对齐把它切成「冻结→跳一格」的跳步，加上每分钟 Apply-MiniArt 重启动画
# 造成「往下闪」，观感弊大于利。云现在静止在弧线上；Start-CloudFloat 函数一并删除。

function Start-DropAnim($path, $shift, [double]$delayMs) {
  $ya = New-Object System.Windows.Media.Animation.DoubleAnimation
  $ya.From = -1.2; $ya.To = 2.2
  $ya.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(1600))
  $ya.BeginTime = [TimeSpan]::FromMilliseconds($delayMs)
  $ya.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  $shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $ya)

  $oa = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
  $oa.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(1600))
  $oa.BeginTime = [TimeSpan]::FromMilliseconds($delayMs)
  $oa.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  $oa.KeyFrames.Add([System.Windows.Media.Animation.LinearDoubleKeyFrame]::new(0.0, [TimeSpan]::FromMilliseconds(0)))
  $oa.KeyFrames.Add([System.Windows.Media.Animation.LinearDoubleKeyFrame]::new(0.95, [TimeSpan]::FromMilliseconds(560)))
  $oa.KeyFrames.Add([System.Windows.Media.Animation.LinearDoubleKeyFrame]::new(0.0, [TimeSpan]::FromMilliseconds(1600)))
  $path.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $oa)
}

# 异步取天气，不阻塞 UI：完成回调由 Dispatcher 回到 UI 线程
# 网络容错（2026-11-18）：
# 1) 强制 TLS 1.2/1.3，规避「基础连接已经关闭」；
# 2) 失败不清空上次成功的数据（否则太阳/云/日出弧一次性全消失）；
# 3) 失败 90s 后快速重试，而不是干等 10 分钟；
# 4) 请求卡死自动解锁，避免 WxFetching 永久卡住；
# 5) open-meteo 有多个子域，实测「api 域被掐而 historical-forecast-api 通」，
#    所以按顺序轮换，7 秒不回来就换下一个，成功的那个存进 state 下次优先。
$script:WxHosts = @('api.open-meteo.com', 'historical-forecast-api.open-meteo.com')
$script:WxHostTry = 0
$script:WxHostTmo = $null
$script:WxWc = $null

function Stop-WxTimeout {
  if ($null -ne $script:WxHostTmo) { try { $script:WxHostTmo.Stop() } catch {} }
}

function Finish-WxFail([string]$why) {
  Stop-WxTimeout
  $script:WxFetching = $false
  $script:Wx.FailCount++
  if (-not $script:Wx.HasData) { $script:Wx.Ready = $false }
  $script:Wx.FetchAt = Get-Date
  $script:Wx.NextTry = (Get-Date).AddSeconds(90)
  Log "weather failed($($script:Wx.FailCount)): $why"
  try { Apply-MiniArt } catch {}
}

function Try-WxHost([int]$idx) {
  if ($idx -ge $script:WxHosts.Count) { Finish-WxFail 'all hosts failed'; return }
  $script:WxHostTry = $idx
  $script:WxFetching = $true
  $script:Wx.FetchStart = Get-Date
  $h = $script:WxHosts[$idx]
  try {
    try {
      $sp = [System.Net.SecurityProtocolType]::Tls12
      if ([Enum]::GetNames([System.Net.SecurityProtocolType]) -contains 'Tls13') {
        $sp = $sp -bor [System.Net.SecurityProtocolType]::Tls13
      }
      [System.Net.ServicePointManager]::SecurityProtocol = $sp
    } catch {}
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $latS = ([double]$script:State.GeoLat).ToString('0.####', $inv)
    $lonS = ([double]$script:State.GeoLon).ToString('0.####', $inv)
    # timezone=auto：日出日落按当地时区算（换城市也不会错 40 分钟）
    $url = "https://$h/v1/forecast?latitude=$latS&longitude=$lonS" +
           '&current=weather_code,temperature_2m&daily=sunrise,sunset&timezone=auto&forecast_days=1'
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('User-Agent', 'DeadlineCalendar/1.1')
    $script:WxWc = $wc
    $wc.add_DownloadStringCompleted({
      param($s, $e)
      Stop-WxTimeout
      $script:WxFetching = $false
      try {
        if ($e.Cancelled) { throw 'timeout(7s)' }
        if ($null -ne $e.Error) { throw $e.Error }
        $o = $e.Result | ConvertFrom-Json
        $script:Wx.Kind = Convert-WxCode ([int]$o.current.weather_code)
        # 当前气温（2026-11-18 加温度）：取不到就留 null，不显示也不报错
        $tv = $o.current.temperature_2m
        $script:Wx.Temp = if ($null -ne $tv -and -not [double]::IsNaN([double]$tv)) { [double]$tv } else { $null }
        $sr = [datetime]::Parse([string](@($o.daily.sunrise)[0]))
        $ss = [datetime]::Parse([string](@($o.daily.sunset)[0]))
        $script:Wx.Sunrise = $sr.Hour * 60 + $sr.Minute
        $script:Wx.Sunset = $ss.Hour * 60 + $ss.Minute
        $script:Wx.Ready = $true
        $script:Wx.HasData = $true
        $script:Wx.FailCount = 0
        $script:Wx.NextTry = (Get-Date).AddMinutes($script:WxRefreshMin)
        $hostOk = $script:WxHosts[$script:WxHostTry]
        if ($script:State.WxHost -ne $hostOk) { $script:State.WxHost = $hostOk; SaveState }
        Log "weather ok host=$hostOk kind=$($script:Wx.Kind) temp=$($script:Wx.Temp) sunrise=$($script:Wx.Sunrise) sunset=$($script:Wx.Sunset) city=$($script:State.GeoCity)"
      } catch {
        $next = $script:WxHostTry + 1
        if ($next -lt $script:WxHosts.Count) {
          Log "weather host $($script:WxHosts[$script:WxHostTry]) fail: $($_.Exception.Message) -> next"
          try { $s.Dispose() } catch {}
          try { Apply-MiniArt } catch {}
          Try-WxHost $next
          return
        }
        $script:Wx.FailCount++
        # 老数据留着：失败只是没更新，不让图标和日出弧凭空消失
        if (-not $script:Wx.HasData) { $script:Wx.Ready = $false }
        $script:Wx.NextTry = (Get-Date).AddSeconds(90)
        Log "weather failed($($script:Wx.FailCount)): $($_.Exception.Message)"
      } finally {
        $script:Wx.FetchAt = Get-Date
        try { $s.Dispose() } catch {}
        try { Apply-MiniArt } catch { Log "art failed: $_" }
      }
    })
    # 7 秒不回就取消，换下一个域（WebClient 默认要等 100 秒，首屏等不起）
    if ($null -eq $script:WxHostTmo) {
      $script:WxHostTmo = New-Object System.Windows.Threading.DispatcherTimer
      $script:WxHostTmo.Interval = [TimeSpan]::FromSeconds(7)
      $script:WxHostTmo.Add_Tick({
        Stop-WxTimeout
        try { if ($null -ne $script:WxWc) { $script:WxWc.CancelAsync() } } catch {}
      })
    }
    $script:WxHostTmo.Start()
    $wc.DownloadStringAsync([System.Uri]::new($url))
  } catch {
    $script:WxFetching = $false
    $next = $idx + 1
    if ($next -lt $script:WxHosts.Count) { Try-WxHost $next }
    else { Finish-WxFail "start failed: $_" }
  }
}

function Update-Weather {
  # 位置还没定下来时不请求天气：宁可空着，也不能拿错的坐标去取（原来写死深圳就是这个毛病）
  if (-not (Get-GeoReady)) {
    if ($script:Wx.HasData) { $script:Wx.Ready = $true }   # 有旧数据就继续显示
    return
  }
  if ($script:WxFetching) {
    if (((Get-Date) - $script:Wx.FetchStart).TotalSeconds -lt 20) { return }
    $script:WxFetching = $false
    Log "weather stuck >20s, unlocking"
  }
  Try-WxHost 0
}

# 每分钟校准一次图标位置（太阳沿弧线走），每 10 分钟重新取一次天气
$script:WxRefreshMin = 10
$script:WxTimer = $null
$script:BootTimer = $null
function Start-WxTimers {
  if ($null -eq $script:WxTimer) {
    $script:WxTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:WxTimer.Interval = [TimeSpan]::FromSeconds(60)
    $script:WxTimer.Add_Tick({
      $now = Get-Date
      if ($now.Date -ne $script:MiniDay) { RenderAll }
      # 位置复查：手动选城市时不动；IP 模式下 6 小时一次，失败则 90s 后重试
      if (-not $script:State.GeoManual -and $now -ge $script:GeoNextTry) { Update-Geo }
      if ($now -ge $script:Wx.NextTry) { Update-Weather }
      Apply-MiniArt
    })
  }
  if ($null -eq $script:BootTimer) {
    $script:BootTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:BootTimer.Interval = [TimeSpan]::FromMilliseconds(700)
    $script:BootTimer.Add_Tick({
      $script:BootTimer.Stop()
      # 有缓存位置先用缓存取天气（保证一开机就有东西看），再后台复查 IP 是否换了城市
      if (Get-GeoReady) { Update-Weather }
      if (-not $script:State.GeoManual) { Update-Geo }
      $script:WxTimer.Start()
    })
  }
  $script:BootTimer.Start()
}

# ======================= 渲染：小方块 =======================
# 方块里只留星期；城市+温度挪到左侧小竖条（2026-11-18 用户拍板方案1）：
# 城市逐字竖排（海/珠）→ 温度数字（7.5px 亮白）→ °C 单位（5.5px 暗白）三段居中。
# °C 单独一行（2026-11-19 用户拍板）：° 不再横向挤数字，数字完美居中。
# 竖条只在有城市或温度时显示；城市字数不固定（乌鲁木齐=4字），StackPanel 居中能自动适配。
function Update-MiniWd {
  $MiniWd.Text = '周' + '日一二三四五六'[[int](Get-Date).DayOfWeek]

  # 手动选了区只显示区名（去「区」字尾，海珠区→海珠）；自动定位显示市名
  $gd = [string]$script:State.GeoDistrict
  $disp = if ($gd) { $gd -replace '区$', '' } else { [string]$script:State.GeoCity }
  $hasCity = $disp -ne ''
  $hasTemp = $script:Wx.HasData -and $null -ne $script:Wx.Temp

  $MiniStrip.Visibility = if ($hasCity -or $hasTemp) { 'Visible' } else { 'Collapsed' }
  if ($hasCity) { $StripCity.Text = ($disp.ToCharArray() -join "`n") } else { $StripCity.Text = '' }
  if ($hasTemp) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $StripTemp.Text = [Math]::Round([double]$script:Wx.Temp).ToString('0', $inv)
    $StripUnit.Text = [string]([char]0x00B0) + 'C'
  } else {
    $StripTemp.Text = ''
    $StripUnit.Text = ''
  }
  # 天气旧数据提示（2026-11-23 用户拍板 30%）：数据超 2 小时没刷新成功（接口被掐/断网等），
  # 温度和 °C 整体淡化到 30% —— 数字还在但一眼能看出是旧的；数据一恢复就变回亮白。
  # 城市名不受影响（来自定位缓存，不是天气数据）。
  $stale = $script:Wx.HasData -and $script:Wx.FetchAt -lt (Get-Date).AddHours(-2)
  $StripTemp.Opacity = if ($stale) { 0.30 } else { 1.0 }
  $StripUnit.Opacity = if ($stale) { 0.30 } else { 1.0 }
}

function RenderMini {
  $t = Get-Date
  $MiniDate.Text = "$($t.Day)"
  Update-MiniWd
  $script:MiniDay = $t.Date
  Apply-MiniArt
}

function RenderAll {
  $script:LastRenderDay = (Get-Date).Date
  RenderCalendar
  RenderDetail
  RenderFoot
  RenderMini
}

# ======================= 悬停气泡：本月还剩 N 项任务 =======================
$script:TipOn = $false
$script:TipMode = 'top'   # top = 气泡在方块上方；left = 上方放不下，改放左侧

# 本月「今天及以后」还剩多少条任务（2026-11-24 用户拍板：排除已勾完成的）
function Get-MonthRemaining {
  $t = (Get-Date).Date
  $mk = $t.ToString('yyyy-MM') + '-'
  $tk = $t.ToString('yyyy-MM-dd')
  $n = 0
  foreach ($k in @($script:Data.Keys)) {
    $ks = [string]$k
    if ($ks.Length -ge 10 -and $ks.StartsWith($mk) -and [string]::CompareOrdinal($ks, $tk) -ge 0) {
      foreach ($it in @($script:Data[$k])) { if (-not (Get-ItemDone $it)) { $n++ } }
    }
  }
  return $n
}

# 摆好气泡位置：默认贴在方块上方居中；方块贴着屏幕上沿时改放左侧（右箭头）
function Layout-Tip {
  $box2 = $TipBox
  $box2.Measure([System.Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity))
  $sz = $box2.DesiredSize
  if ($sz.Width -lt 1) { return $false }

  # 小方块（66x66）在窗口里的左上角
  $mx = $script:W - $script:CW
  $my = $script:H - $script:CH
  $above = 28.0

  $wa = $null
  try {
    $pt = [System.Drawing.Point]::new([int]([double]$win.Left + $mx + 33), [int]([double]$win.Top + $my + 33))
    $wa = [System.Windows.Forms.Screen]::FromPoint($pt).WorkingArea
  } catch {}

  $left = $mx + ($script:CW - $sz.Width) / 2.0
  $top  = $my - $above - $sz.Height
  $mode = 'top'
  # 窗口右缘会裁内容：方块贴着窗口右下角，气泡以方块居中必然右半截出界 → 往左收，
  # 但箭头仍指向方块中心（箭头位置单独钳在气泡范围内）
  if ($left -gt ($script:W - $sz.Width - 2)) { $left = $script:W - $sz.Width - 2 }
  if ($left -lt 2) { $left = 2 }
  if ($null -ne $wa) {
    $roomAbove = ([double]$win.Top + $my) - [double]$wa.Top
    if ($roomAbove -lt ($above + $sz.Height)) {
      $mode = 'left'
      $left = $mx - 8 - $sz.Width
      $top  = $my + ($script:CH - $sz.Height) / 2.0
      if ($left -lt 2) { $left = 2 }
    }
  }

  [System.Windows.Controls.Canvas]::SetLeft($TipBox, $left)
  [System.Windows.Controls.Canvas]::SetTop($TipBox, $top)
  if ($mode -eq 'top') {
    $TipArrowDown.Visibility  = 'Visible'
    $TipArrowRight.Visibility = 'Collapsed'
    $ax = $mx + $script:CW / 2.0 - 3.6
    if ($ax -lt ($left + 4)) { $ax = $left + 4 }
    if ($ax -gt ($left + $sz.Width - 11.2)) { $ax = $left + $sz.Width - 11.2 }
    [System.Windows.Controls.Canvas]::SetLeft($TipArrowDown, $ax)
    [System.Windows.Controls.Canvas]::SetTop($TipArrowDown, $top + $sz.Height - 1)
  } else {
    $TipArrowDown.Visibility  = 'Collapsed'
    $TipArrowRight.Visibility = 'Visible'
    [System.Windows.Controls.Canvas]::SetLeft($TipArrowRight, $left + $sz.Width - 1)
    [System.Windows.Controls.Canvas]::SetTop($TipArrowRight, $top + $sz.Height / 2.0 - 3.6)
  }
  [System.Windows.Controls.Canvas]::SetLeft($TipPanel, 0)
  [System.Windows.Controls.Canvas]::SetTop($TipPanel, 0)
  $script:TipMode = $mode
  return $true
}

function Show-Tip {
  if ($script:TipOn) { return }
  if (-not $script:IsMini) { return }
  if ($null -ne $script:Anim) { return }

  $n = Get-MonthRemaining
  if ($n -gt 0) {
    $TipPre.Text  = '本月还剩'
    $TipNum.Text  = "$n"
    $TipNum.Visibility  = 'Visible'
    $TipPost.Text = '项任务'
    $TipPost.Visibility = 'Visible'
  } else {
    $TipPre.Text  = '本月任务都完成啦'
    $TipNum.Visibility  = 'Collapsed'
    $TipPost.Visibility = 'Collapsed'
  }

  if (-not (Layout-Tip)) { return }
  $script:TipOn = $true

  $f = New-Object System.Windows.Media.Animation.DoubleAnimation
  $f.From = 0.0; $f.To = 1.0
  $f.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(190))
  $f.EasingFunction = $script:Ease
  $TipLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $f)

  $sy = New-Object System.Windows.Media.Animation.DoubleAnimation
  $sy.From = 5.0; $sy.To = 0.0
  $sy.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(190))
  $sy.EasingFunction = $script:Ease
  $TipShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $sy)
}

function Hide-Tip([bool]$instant = $false) {
  if (-not $script:TipOn) { return }
  $script:TipOn = $false

  if ($instant) {
    $TipLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
    $TipShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
    $TipLayer.Opacity = 0
    return
  }

  $f = New-Object System.Windows.Media.Animation.DoubleAnimation
  $f.To = 0.0
  $f.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(140))
  $f.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::HoldEnd
  $f.Add_Completed({
    try {
      $TipLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
      $TipShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
      $TipLayer.Opacity = 0
      $TipShift.Y = 5
    } catch {}
  })
  $TipLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $f)

  $sy = New-Object System.Windows.Media.Animation.DoubleAnimation
  $sy.To = 4.0
  $sy.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(140))
  $sy.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::HoldEnd
  $TipShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $sy)
}

# ======================= 折叠 / 展开 =======================
# 多屏：把窗口放进「与它重叠面积最大的那块屏幕」，避免被主屏边界拉回
function Get-ClampedPos([double]$l, [double]$t, [double]$w, [double]$h) {
  $screens = [System.Windows.Forms.Screen]::AllScreens
  $best = $null
  $bestArea = -1.0
  foreach ($s in $screens) {
    $wa = $s.WorkingArea
    $ox = [Math]::Min($l + $w, [double]($wa.Left + $wa.Width)) - [Math]::Max($l, [double]$wa.Left)
    $oy = [Math]::Min($t + $h, [double]($wa.Top + $wa.Height)) - [Math]::Max($t, [double]$wa.Top)
    if ($ox -lt 0) { $ox = 0 }
    if ($oy -lt 0) { $oy = 0 }
    $a = [double]$ox * [double]$oy
    if ($a -gt $bestArea) { $bestArea = $a; $best = $wa }
  }
  if ($null -eq $best) { $best = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea }
  $wa = $best
  $right  = [double]($wa.Left + $wa.Width)
  $bottom = [double]($wa.Top + $wa.Height)
  if ($l + $w -gt $right)  { $l = $right - $w }
  if ($t + $h -gt $bottom) { $t = $bottom - $h }
  if ($l -lt [double]$wa.Left) { $l = [double]$wa.Left }
  if ($t -lt [double]$wa.Top)  { $t = [double]$wa.Top }
  return @($l, $t)
}

# 原子地改窗口位置 + 尺寸：避免 WPF 分两帧下发宽高，中间露一帧窄条
function Set-WindowRect([double]$l, [double]$t, [double]$w, [double]$h) {
  $sx = 1.0; $sy = 1.0
  try {
    $src = [System.Windows.PresentationSource]::FromVisual($win)
    if ($null -ne $src -and $null -ne $src.CompositionTarget) {
      $m = $src.CompositionTarget.TransformToDevice
      if ($m.M11 -gt 0) { $sx = $m.M11 }
      if ($m.M22 -gt 0) { $sy = $m.M22 }
    }
  } catch {}

  if ($script:HasSetWindowPos) {
    try {
      $handle = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle
      [Native.Win]::SetWindowPos($handle, [IntPtr]::Zero,
        [int][Math]::Round($l * $sx), [int][Math]::Round($t * $sy),
        [int][Math]::Round($w * $sx), [int][Math]::Round($h * $sy),
        0x0014) | Out-Null   # SWP_NOZORDER | SWP_NOACTIVATE
    } catch {}
  }

  # 同步 WPF 侧的记录，避免下一次布局把窗口改回旧尺寸
  $win.Width = $w
  $win.Height = $h
  $win.Left = $l
  $win.Top = $t
}

function Clamp-Window {
  $w = [double]$win.Width
  $h = [double]$win.Height
  $l = [double]$win.Left
  $t = [double]$win.Top

  # 鼠标在哪块屏，就优先把窗口留在那块屏（拖动到副屏时不会被主屏拉回来）
  $cp = [System.Windows.Forms.Cursor]::Position
  foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
    $wa = $s.WorkingArea
    $wr = [double]($wa.Left + $wa.Width)
    $wb = [double]($wa.Top + $wa.Height)
    if ($cp.X -ge $wa.Left -and $cp.X -lt $wr -and $cp.Y -ge $wa.Top -and $cp.Y -lt $wb) {
      if (($l + $w) -gt [double]$wa.Left -and $l -lt $wr -and ($t + $h) -gt [double]$wa.Top -and $t -lt $wb) {
        if ($l + $w -gt $wr) { $l = $wr - $w }
        if ($t + $h -gt $wb) { $t = $wb - $h }
        if ($l -lt [double]$wa.Left) { $l = [double]$wa.Left }
        if ($t -lt [double]$wa.Top)  { $t = [double]$wa.Top }
        $win.Left = $l
        $win.Top = $t
        return
      }
    }
  }

  $p = Get-ClampedPos $l $t $w $h
  $win.Left = $p[0]
  $win.Top  = $p[1]
}

# ---- 折叠/展开动画 ----
# 用 WPF 原生动画（由渲染线程驱动，60fps），不再用脚本逐帧改属性。
# 底板（边线 + 玻璃）做真实尺寸动画，圆角始终是 20px，不会被缩放拉扁；
# 日历内容单独缩放 + 后段渐显，收尾才切换窗口尺寸，因此不会抖、不会闪。
$script:Anim = $null
$script:AnimMs = 420.0
$script:Ease = New-Object System.Windows.Media.Animation.CubicEase
$script:Ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseInOut

function New-Anim([double]$from, [double]$to, [double]$ms, [double]$delay) {
  $a = New-Object System.Windows.Media.Animation.DoubleAnimation
  $a.From = $from
  $a.To = $to
  $a.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms))
  $a.BeginTime = [TimeSpan]::FromMilliseconds($delay)
  $a.EasingFunction = $script:Ease
  $a.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::HoldEnd
  return $a
}

function Clear-Anims {
  $FullView.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $null)
  $FullView.BeginAnimation([System.Windows.FrameworkElement]::HeightProperty, $null)
  $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
  $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
  $script:ContentLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $MiniView.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $MiniStrip.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $StripShift.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null)
}

function New-StripAnim([double]$from, [double]$to, [double]$ms, [double]$delay) {
  New-Anim $from $to $ms $delay
}

function Set-Collapsed([bool]$on) {
  if ($null -ne $script:Anim) { return }
  Hide-Tip $true
  $script:IsMini = $on
  $script:Anim = @{ Mini = $on }

  $t = $script:AnimMs
  $sx0 = $script:CW / $script:W
  $sy0 = $script:CH / $script:H

  Clear-Anims

  if ($on) {
    # 折叠：窗口不动，底板在窗口里缩回右下角，内容先淡出，小方块后浮现
    RenderMini
    $MiniView.Visibility = 'Visible'
    $MiniView.Opacity = 0
    $script:MiniScale.ScaleX = 1
    $script:MiniScale.ScaleY = 1
    $FullView.Opacity = 1
    $script:ContentLayer.Opacity = 1

    $FullView.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty,  (New-Anim $script:W $script:CW $t 0))
    $hAnim = New-Anim $script:H $script:CH $t 0
    $hAnim.Add_Completed({ Finish-Anim })
    $FullView.BeginAnimation([System.Windows.FrameworkElement]::HeightProperty, $hAnim)
    $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, (New-Anim 1 $sx0 $t 0))
    $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, (New-Anim 1 $sy0 $t 0))
    $script:ContentLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, (New-Anim 1 0 ($t * 0.45) 0))

    $mini = New-Anim 0 1 ($t * 0.26) ($t * 0.74)
    $MiniView.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $mini)
    # 竖条跟手：随小方块浮现从玻璃底下滑出（边抽边显现）
    $StripShift.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, (New-StripAnim 16 0 ($t * 0.30) ($t * 0.68)))
    $MiniStrip.BeginAnimation([System.Windows.UIElement]::OpacityProperty, (New-Anim 0 1 ($t * 0.26) ($t * 0.70)))
  } else {
    # 展开：窗口尺寸始终是展开尺寸（不再 resize，避免 DWM 旧表面错位闪帧），
    # 底板从小方块处（右下角锚点）长出来，内容后段渐显。
    # 折叠时窗口可能伸出屏幕（小方块贴边），展开前把窗口钳回屏幕内（右下角不动）
    $right  = [double]$win.Left + [double]$win.Width
    $bottom = [double]$win.Top  + [double]$win.Height
    $p = Get-ClampedPos ($right - $script:W) ($bottom - $script:H) $script:W $script:H
    $win.Left = $p[0]
    $win.Top  = $p[1]

    if ($script:LastRenderDay -ne (Get-Date).Date) { RenderAll }
    $FullView.Visibility = 'Visible'
    $FullView.Opacity = 1
    $script:ContentLayer.Opacity = 0
    $script:ContentScale.ScaleX = $sx0
    $script:ContentScale.ScaleY = $sy0

    $FullView.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty,  (New-Anim $script:CW $script:W $t 0))
    $hAnim = New-Anim $script:CH $script:H $t 0
    $hAnim.Add_Completed({ Finish-Anim })
    $FullView.BeginAnimation([System.Windows.FrameworkElement]::HeightProperty, $hAnim)
    $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, (New-Anim $sx0 1 $t 0))
    $script:ContentScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, (New-Anim $sy0 1 $t 0))
    $script:ContentLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, (New-Anim 0 1 ($t * 0.42) ($t * 0.58)))

    # 小方块起始阶段盖住小尺寸底板（两者圆角/底色有差异），30% 处开始淡出、68% 淡完：
    # 底板"从小方块后面长出来"，小方块不会长时间不透明地留在原地
    $mini = New-Anim 1 0 ($t * 0.38) ($t * 0.30)
    $MiniView.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $mini)
    # 竖条跟手：展开一开始就缩进玻璃底下（边滑边消隐）
    $StripShift.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, (New-StripAnim 0 16 ($t * 0.30) 0))
    $MiniStrip.BeginAnimation([System.Windows.UIElement]::OpacityProperty, (New-Anim 1 0 ($t * 0.30) 0))
  }

  # 兜底收尾：万一动画 Completed 没触发（时钟异常等），定时器强制收尾，避免小方块残留
  $script:AnimGuard = New-Object System.Windows.Threading.DispatcherTimer
  $script:AnimGuard.Interval = [TimeSpan]::FromMilliseconds($t + 150)
  $script:AnimGuard.Add_Tick({
    $script:AnimGuard.Stop()
    if ($null -ne $script:Anim) { Finish-Anim }
  })
  $script:AnimGuard.Start()
  $Root.IsHitTestVisible = $false
}

function Finish-Anim {
  if ($null -eq $script:Anim) { return }   # 已被兜底定时器收尾过
  $a = $script:Anim
  $script:Anim = $null

  if ($null -ne $script:AnimGuard) { $script:AnimGuard.Stop(); $script:AnimGuard = $null }

  # 必须先写本地值（终态）再清动画。
  # 若先 Clear-Anims，属性会回弹到清动画前的本地旧值（底板 340x507、内容不透明度 1），
  # 就会在收尾那一帧闪一下——这正是之前闪烁的原因。
  if ($a.Mini) {
    $FullView.Width   = $script:CW
    $FullView.Height  = $script:CH
    $FullView.Opacity = 1
    $script:ContentLayer.Opacity = 0
    $script:ContentScale.ScaleX = 1
    $script:ContentScale.ScaleY = 1
    $MiniView.Opacity = 1
    $StripShift.X = 0
    $MiniStrip.Opacity = 1
    Clear-Anims

    # 窗口尺寸不再缩放（恒为展开尺寸），只切视图；
    # DWM 对 resize 的处理会把旧表面按左上角对齐到新矩形，产生一帧错位闪烁，故彻底弃用
    $FullView.Visibility = 'Collapsed'
    $win.UpdateLayout()

    # 复位成展开尺寸，供下次展开使用（此时已 Collapsed，不参与渲染）
    $FullView.Width  = $script:W
    $FullView.Height = $script:H
    $script:ContentLayer.Opacity = 1
    $script:State.Left = [double]$win.Left
    $script:State.Top  = [double]$win.Top
    Apply-MiniArt
    if (-not $script:Wx.Ready) {
      if (Get-GeoReady) { Update-Weather } else { Update-Geo }
    }
  } else {
    $FullView.Width   = $script:W
    $FullView.Height  = $script:H
    $FullView.Opacity = 1
    $script:ContentLayer.Opacity = 1
    $script:ContentScale.ScaleX = 1
    $script:ContentScale.ScaleY = 1
    $MiniView.Opacity = 0
    $StripShift.X = 16
    $MiniStrip.Opacity = 1
    Clear-Anims

    $MiniView.Visibility = 'Collapsed'
    $MiniView.Opacity = 1
    $win.UpdateLayout()
    $script:State.Left = [double]$win.Left
    $script:State.Top  = [double]$win.Top
    Update-WxAnim    # 展开后停下小方块的天气动画
  }
  $script:State.Collapsed = $a.Mini
  SaveState
  $Root.IsHitTestVisible = $true
}

# ======================= 事件绑定 =======================
$HeaderRow.Add_MouseLeftButtonDown({
  param($s, $e)
  try { $win.DragMove() } catch {}
  Clamp-Window
  $script:State.Left = [double]$win.Left
  $script:State.Top = [double]$win.Top
  SaveState
})

$PrevBtn.Add_MouseLeftButtonDown({
  param($s, $e)
  $script:ViewDate = $script:ViewDate.AddMonths(-1)
  $script:Sel = $null
  RenderAll
  $e.Handled = $true
})
$NextBtn.Add_MouseLeftButtonDown({
  param($s, $e)
  $script:ViewDate = $script:ViewDate.AddMonths(1)
  $script:Sel = $null
  RenderAll
  $e.Handled = $true
})
$CollapseBtn.Add_MouseLeftButtonDown({
  param($s, $e)
  Set-Collapsed $true
  $e.Handled = $true
})
# 小方块：左键单击展开；右键按住拖动（避免"想拖却点开"）
$script:RDown = $false
$script:RStartMouse = $null
$script:RStartWinL = 0.0
$script:RStartWinT = 0.0

# 悬停小方块：弹出「本月还剩 N 项任务」气泡
$MiniView.Add_MouseEnter({
  try { Show-Tip } catch { Log "tip failed: $_" }
})
$MiniView.Add_MouseLeave({
  try { Hide-Tip } catch {}
})

$MiniView.Add_MouseLeftButtonDown({
  param($s, $e)
  Hide-Tip $true
  Set-Collapsed $false
  $e.Handled = $true
})

$MiniView.Add_MouseRightButtonDown({
  param($s, $e)
  Hide-Tip $true
  $script:RDown = $true
  $script:RStartMouse = [System.Windows.Forms.Cursor]::Position
  $script:RStartWinL = [double]$win.Left
  $script:RStartWinT = [double]$win.Top
  $s.CaptureMouse() | Out-Null
  $e.Handled = $true
})

$MiniView.Add_MouseMove({
  param($s, $e)
  if ($script:RDown) {
    $cp = [System.Windows.Forms.Cursor]::Position
    $win.Left = $script:RStartWinL + ($cp.X - $script:RStartMouse.X)
    $win.Top  = $script:RStartWinT + ($cp.Y - $script:RStartMouse.Y)
    $e.Handled = $true
  }
})

$MiniView.Add_MouseRightButtonUp({
  param($s, $e)
  if ($script:RDown) {
    $script:RDown = $false
    $s.ReleaseMouseCapture()
    # 折叠态：窗口尺寸恒定且可伸出屏幕，只钳制 66x66 小方块本体留在屏幕内
    $ox = $script:W - $script:CW
    $oy = $script:H - $script:CH
    $p = Get-ClampedPos ([double]$win.Left + $ox) ([double]$win.Top + $oy) $script:CW $script:CH
    $win.Left = $p[0] - $ox
    $win.Top  = $p[1] - $oy
    $script:State.Left = [double]$win.Left
    $script:State.Top  = [double]$win.Top
    SaveState
    $e.Handled = $true
  }
})

$AddBox.Add_KeyDown({
  param($s, $e)
  if ($e.Key -eq 'Enter') {
    $t = $s.Text.Trim()
    if ($t -and $script:Sel) {
      if ($script:Data.ContainsKey($script:Sel)) { $script:Data[$script:Sel] = @($script:Data[$script:Sel]) + @(New-ItemObj $t $false) }
      else { $script:Data[$script:Sel] = @(New-ItemObj $t $false) }
      SaveData
      $s.Text = ''
      RenderAll
      $s.Focus() | Out-Null
    }
    $e.Handled = $true
  } elseif ($e.Key -eq 'Escape') {
    $script:Sel = $null
    RenderAll
    $e.Handled = $true
  }
})

# 关闭窗口时保存位置（窗口尺寸恒为展开尺寸，直接存左上角）
$win.Add_Closed({
  $script:State.Left = [double]$win.Left
  $script:State.Top  = [double]$win.Top
  SaveState
})

# ======================= 托盘 =======================
function New-TrayIcon {
  $bmp = New-Object System.Drawing.Bitmap 32, 32
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.Clear([System.Drawing.Color]::Transparent)

  $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 24, 28, 38))
  $path = New-Object System.Drawing.Drawing2D.GraphicsPath
  $r = 8
  $path.AddArc(1, 1, $r, $r, 180, 90)
  $path.AddArc(31 - $r - 1, 1, $r, $r, 270, 90)
  $path.AddArc(31 - $r - 1, 31 - $r - 1, $r, $r, 0, 90)
  $path.AddArc(1, 31 - $r - 1, $r, $r, 90, 90)
  $path.CloseFigure()
  $g.FillPath($bg, $path)

  $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 242, 161, 75)), 2.6
  $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
  $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
  $g.DrawLine($pen, 9, 11, 23, 11)
  $g.DrawLine($pen, 9, 17, 19, 17)
  $g.DrawLine($pen, 9, 23, 21, 23)

  $pen2 = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 150, 170, 200)), 2
  $pen2.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
  $pen2.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
  $g.DrawLine($pen2, 9, 5, 15, 5)

  $g.Dispose()
  $hIcon = $bmp.GetHicon()
  return [System.Drawing.Icon]::FromHandle($hIcon)
}

function Test-AutoStart { return (Test-Path $AutoStartFile) }
function Set-AutoStart([bool]$on) {
  try {
    if ($on) {
      $content = "CreateObject(""WScript.Shell"").Run ""wscript.exe //nologo """"$LauncherVbs"""""", 0, False"
      [System.IO.File]::WriteAllText($AutoStartFile, $content, (New-Object System.Text.UTF8Encoding $false))
    } else {
      if (Test-Path $AutoStartFile) { Remove-Item $AutoStartFile -Force }
    }
  } catch { Log "AutoStart failed: $_" }
}

$script:Tray = $null

function Sync-GeoMenu {
  if ($null -eq $script:TrayGeoAuto) { return }
  $script:TrayGeoAuto.Checked = -not [bool]$script:State.GeoManual
  foreach ($k in @($script:TrayGeoItems.Keys)) {
    $script:TrayGeoItems[$k].Checked = ([bool]$script:State.GeoManual -and $script:State.GeoCity -eq $k)
  }
  foreach ($k in @($script:TrayGeoDistrictItems.Keys)) {
    $it = $script:TrayGeoDistrictItems[$k]
    $t = $it.Tag
    $it.Checked = ([bool]$script:State.GeoManual -and
                   [string]$t.City -eq [string]$script:State.GeoCity -and
                   [string]$t.Name -eq [string]$script:State.GeoDistrict)
  }
}

# ======================= 云端更新 =======================
# 2026-11-24 用户拍板：开机检测一次 + 托盘菜单手动检查；发现新版弹托盘气泡，点气泡立即更新重启。
# 只检测不轮询；data.json/state.json 不在更新范围；下载先语法校验，不过关不动旧版。
$AppVersion = 'v3.1.2'
$UpdateBase = 'https://gitee.com/Aa76114090/deadline-calendar/raw/master'
$VersionUrl = "$UpdateBase/version.txt"
$script:PendingUpdateVer = $null

function Test-NewerVersion([string]$remote, [string]$local) {
  try { return ([version]($remote.Trim().TrimStart('vV'))) -gt ([version]($local.Trim().TrimStart('vV'))) }
  catch { return ($remote.Trim() -ne $local.Trim()) }
}

function Show-UpdBalloon([string]$title, [string]$text) {
  try {
    $script:Tray.BalloonTipTitle = $title
    $script:Tray.BalloonTipText = $text
    $script:Tray.ShowBalloonTip(8000)
  } catch { Log "balloon failed: $_" }
}

# 替换本地脚本（下载完成后的落地步骤，独立成函数便于校验失败时不碰旧版）
function Install-Update([string]$tmp, [string]$ver) {
  $errs = $null
  $null = [System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errs)
  if ($errs -and $errs.Count -gt 0) {
    Log "update aborted: downloaded file has $($errs.Count) syntax errors"
    return $false
  }
  Copy-Item $ScriptFile "$ScriptFile.old" -Force
  Move-Item $tmp $ScriptFile -Force
  Log "updated to $ver"
  return $true
}

function Restart-App {
  try { $script:Tray.Visible = $false } catch {}
  Start-Process -FilePath 'wscript.exe' -ArgumentList "//nologo `"$LauncherVbs`""
  [System.Windows.Application]::Current.Shutdown()
}

# 下载新版本（异步 + 15 秒看门狗，UI 不卡）
function Invoke-Update([string]$ver) {
  try {
    $tmp = Join-Path $AppDir 'deadline-calendar.update.tmp'
    if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    $script:UpdVer = $ver
    $script:UpdBusy = $true
    $wc = New-Object System.Net.WebClient
    $script:UpdWc = $wc
    $wc.add_DownloadFileCompleted({
      param($s, $e)
      try {
        $script:UpdBusy = $false
        try { $script:UpdWatch.Stop() } catch {}
        $tmp = Join-Path $AppDir 'deadline-calendar.update.tmp'
        if ($e.Error) {
          Log "update download failed: $($e.Error.Message)"
          if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
          Show-UpdBalloon '更新失败' '下载不完整，已保留当前版本，可稍后从托盘菜单重试。'
          return
        }
        if (Install-Update $tmp ([string]$script:UpdVer)) {
          Show-UpdBalloon "已更新到 $($script:UpdVer)" '挂件正在重启...'
          Restart-App
        } else {
          if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
          Show-UpdBalloon '更新失败' '新版本文件校验未通过，已保留当前版本。'
        }
      } catch { Log "update install error: $_" }
    })
    # 看门狗：15 秒没下完就取消（WebClient 默认 100 秒，等不起）
    $wd = New-Object System.Windows.Threading.DispatcherTimer
    $wd.Interval = [TimeSpan]::FromSeconds(15)
    $script:UpdWatch = $wd
    $wd.Add_Tick({
      param($s, $e)
      $s.Stop()
      if ($script:UpdBusy) { try { $script:UpdWc.CancelAsync() } catch {} }
    })
    $wd.Start()
    $wc.DownloadFileAsync([System.Uri]::new("$UpdateBase/deadline-calendar.ps1"), $tmp)
  } catch {
    Log "update failed: $_"
    Show-UpdBalloon '更新失败' ([string]$_.Exception.Message)
  }
}

# 检查版本（异步 + 8 秒看门狗）。$notifyNoUpdate=手动检查时给出「已是最新/失败」反馈；开机静默检测只在新版时弹泡
function Start-UpdateCheck([bool]$notifyNoUpdate) {
  try {
    $sp = [System.Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([System.Net.SecurityProtocolType]) -contains 'Tls13') { $sp = $sp -bor [System.Net.SecurityProtocolType]::Tls13 }
    [System.Net.ServicePointManager]::SecurityProtocol = $sp
  } catch {}
  $script:UpdChkNotify = $notifyNoUpdate
  $script:UpdChkBusy = $true
  $wc = New-Object System.Net.WebClient
  $script:UpdChkWc = $wc
  $wc.Encoding = [System.Text.Encoding]::UTF8
  $wc.add_DownloadStringCompleted({
    param($s, $e)
    try {
      $script:UpdChkBusy = $false
      try { $script:UpdChkWatch.Stop() } catch {}
      if ($e.Error) {
        Log "update check failed: $($e.Error.Message)"
        if ($script:UpdChkNotify) { Show-UpdBalloon '检查更新失败' '网络不可用或 Gitee 无法访问。' }
        return
      }
      $rv = ([string]$e.Result).Trim()
      if (-not $rv) { return }
      Log "update check ok remote=$rv local=$AppVersion"
      if (Test-NewerVersion $rv $AppVersion) {
        $script:PendingUpdateVer = $rv
        Show-UpdBalloon "发现新版本 $rv" "当前 $AppVersion，点击此气泡立即更新并重启挂件。"
      } elseif ($script:UpdChkNotify) {
        Show-UpdBalloon '已是最新版本' "当前 $AppVersion"
      }
    } catch { Log "update check handler error: $_" }
  })
  $wd = New-Object System.Windows.Threading.DispatcherTimer
  $wd.Interval = [TimeSpan]::FromSeconds(8)
  $script:UpdChkWatch = $wd
  $wd.Add_Tick({
    param($s, $e)
    $s.Stop()
    if ($script:UpdChkBusy) { try { $script:UpdChkWc.CancelAsync() } catch {} }
  })
  $wd.Start()
  $wc.DownloadStringAsync([System.Uri]::new($VersionUrl))
}

function Setup-Tray {
  $ni = New-Object System.Windows.Forms.NotifyIcon
  $ni.Icon = New-TrayIcon
  $ni.Text = '截稿日历'
  $ni.Visible = $true

  $menu = New-Object System.Windows.Forms.ContextMenuStrip

  $miToggle = $menu.Items.Add('隐藏日历')
  $miToggle.Add_Click({
    if ($win.Visibility -eq 'Visible') {
      $win.Hide()
      $script:TrayMiToggle.Text = '显示日历'
      Update-WxAnim
    } else {
      $win.Show()
      $win.Activate()
      $script:TrayMiToggle.Text = '隐藏日历'
      Apply-MiniArt
    }
  })
  $script:TrayMiToggle = $miToggle

  $miTop = $menu.Items.Add('保持置顶')
  $miTop.CheckOnClick = $false
  $miTop.Checked = $true
  $miTop.Add_Click({
    $win.Topmost = -not $win.Topmost
    $script:TrayMiTop.Checked = $win.Topmost
  })
  $script:TrayMiTop = $miTop

  $miAuto = $menu.Items.Add('开机自启动')
  $miAuto.CheckOnClick = $false
  $miAuto.Checked = Test-AutoStart
  $miAuto.Add_Click({
    Set-AutoStart (-not (Test-AutoStart))
    $script:TrayMiAuto.Checked = Test-AutoStart
  })
  $script:TrayMiAuto = $miAuto

  $miSun = $menu.Items.Add('周日在最前一列')
  $miSun.CheckOnClick = $false
  $miSun.Checked = [bool]$script:State.SunFirst
  $miSun.Add_Click({
    $script:State.SunFirst = -not [bool]$script:State.SunFirst
    $script:TrayMiSun.Checked = [bool]$script:State.SunFirst
    SaveState
    RenderAll
  })
  $script:TrayMiSun = $miSun

  # 位置：默认自动定位（IP）。IP 在部分公司网络 / VPN 下会定到总部机房，
  # 所以必须留手动选城市的口子（2026-11-18 用户要求）。
  $miGeo = New-Object System.Windows.Forms.ToolStripMenuItem('位置')
  $miGeoAuto = New-Object System.Windows.Forms.ToolStripMenuItem('自动定位（IP）')
  $miGeoAuto.CheckOnClick = $false
  $miGeoAuto.Checked = -not [bool]$script:State.GeoManual
  $miGeoAuto.Add_Click({
    Set-GeoAuto
    Sync-GeoMenu
  })
  $script:TrayGeoAuto = $miGeoAuto
  $null = $miGeo.DropDownItems.Add($miGeoAuto)
  $null = $miGeo.DropDownItems.Add('-')

  $script:TrayGeoItems = @{}
  $script:TrayGeoDistrictItems = @{}   # "城市|区名" -> 菜单项（Sync-GeoMenu 勾选用）
  $script:GeoDistrictLoaded = @{}      # 城市 -> 区列表是否已填充（首次悬停才拉 DataV）
  foreach ($cn in @($script:Cities.Keys)) {
    $miC = New-Object System.Windows.Forms.ToolStripMenuItem($cn)
    $miC.CheckOnClick = $false
    $miC.Checked = ([bool]$script:State.GeoManual -and $script:State.GeoCity -eq $cn)
    # 占位子项：让它呈现「有下级」的样子；真正展开（DropDownOpening）时才拉区列表，
    # 拉一次缓存本地（区划几乎不变），网络失败就只剩「（整个市）」一项 = 市级坐标
    $ph = New-Object System.Windows.Forms.ToolStripMenuItem('…')
    $ph.Enabled = $false
    $null = $miC.DropDownItems.Add($ph)
    $miC.Add_DropDownOpening({
      param($s, $e)
      $city = [string]$s.Text
      if (-not $script:CityAdcodes.ContainsKey($city)) { return }
      if ($script:GeoDistrictLoaded.ContainsKey($city) -and $script:GeoDistrictLoaded[$city]) { return }
      $script:GeoDistrictLoaded[$city] = $true
      $ds = Get-Districts ([string]$script:CityAdcodes[$city])
      $s.DropDownItems.Clear()
      $miCity = New-Object System.Windows.Forms.ToolStripMenuItem('（整个市）')
      $miCity.Tag = $city
      $miCity.Add_Click({
        param($s2, $e2)
        Set-GeoCity ([string]$s2.Tag)
        Sync-GeoMenu
      })
      $null = $s.DropDownItems.Add($miCity)
      foreach ($d in $ds) {
        $miD = New-Object System.Windows.Forms.ToolStripMenuItem([string]$d.Name)
        $miD.Tag = @{ City = $city; Name = [string]$d.Name; Lat = [double]$d.Lat; Lon = [double]$d.Lon }
        $miD.Add_Click({
          param($s2, $e2)
          $t = $s2.Tag
          Set-GeoDistrict ([string]$t.City) ([string]$t.Name) ([double]$t.Lat) ([double]$t.Lon)
          Sync-GeoMenu
        })
        $null = $s.DropDownItems.Add($miD)
        $script:TrayGeoDistrictItems[$city + '|' + [string]$d.Name] = $miD
      }
    })
    $null = $miGeo.DropDownItems.Add($miC)
    $script:TrayGeoItems[$cn] = $miC
  }
  $null = $menu.Items.Add($miGeo)
  $script:TrayMiGeo = $miGeo

  $null = $menu.Items.Add('-')

  # 云端更新（2026-11-24 用户拍板）：手动检查 + 气泡点击即更新
  $miUpdate = $menu.Items.Add("检查更新（当前 $AppVersion）")
  $miUpdate.Add_Click({ Start-UpdateCheck $true })
  $script:TrayMiUpdate = $miUpdate

  $ni.Add_BalloonTipClicked({
    if ($script:PendingUpdateVer) {
      $v = [string]$script:PendingUpdateVer
      $script:PendingUpdateVer = $null
      Invoke-Update $v
    }
  })

  $miRestart = $menu.Items.Add('重启')
  $miRestart.Add_Click({
    $script:Tray.Visible = $false
    Start-Process -FilePath 'wscript.exe' -ArgumentList "//nologo `"$LauncherVbs`""
    [System.Windows.Application]::Current.Shutdown()
  })

  $miQuit = $menu.Items.Add('退出')
  $miQuit.Add_Click({
    $script:Tray.Visible = $false
    $script:State.Left = [double]$win.Left
    $script:State.Top  = [double]$win.Top
    SaveState
    [System.Windows.Application]::Current.Shutdown()
  })

  $ni.ContextMenuStrip = $menu
  $ni.Add_MouseDoubleClick({
    if ($win.Visibility -eq 'Visible') { $win.Activate() } else { $win.Show(); $win.Activate() }
  })
  $script:Tray = $ni
}

# ======================= 启动 =======================
LoadData
LoadState

# 上次成功的天气域排到最前，省掉启动时白等一次 7 秒超时
if ($script:State.WxHost -and ($script:WxHosts -contains $script:State.WxHost)) {
  $script:WxHosts = @($script:State.WxHost) + @($script:WxHosts | Where-Object { $_ -ne $script:State.WxHost })
}

$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
if ($null -ne $script:State.Left -and $null -ne $script:State.Top) {
  # 折叠视图启动时只保证 66x66 小方块在屏内（位置记忆允许窗口伸出屏幕）；展开视图按整窗钳制
  if ($Collapsed.IsPresent -or $script:State.Collapsed) {
    $ox = $script:W - $script:CW
    $oy = $script:H - $script:CH
    $p = Get-ClampedPos ([double]$script:State.Left + $ox) ([double]$script:State.Top + $oy) $script:CW $script:CH
    $win.Left = $p[0] - $ox
    $win.Top  = $p[1] - $oy
  } else {
    $p = Get-ClampedPos ([double]$script:State.Left) ([double]$script:State.Top) $script:W $script:H
    $win.Left = $p[0]
    $win.Top  = $p[1]
  }
} else {
  $win.Left = [double]($wa.Left + $wa.Width) - $script:W - 32
  $win.Top  = [double]($wa.Top + $wa.Height) - $script:H - 32
}

Initialize-MiniArt
RenderAll

if ($Test) {
  $keys = ($script:Data.Keys | Sort-Object) -join ','
  $cells = $CalGrid.Children.Count
  $foot = $FootText.Text
  $detail = $DetailHead.Text
  "TEST OK cells=$cells collapsed=$($Collapsed.IsPresent) dataKeys=$keys foot=$foot detail=$detail left=$($win.Left) top=$($win.Top)"
  exit 0
}

if ($CollapseTest.IsPresent) {
  # 折叠过程逐帧采样：确认收尾一帧不会回弹（底板尺寸突然变大 / 内容突然出现）
  $Alog = Join-Path $AppDir 'anim.log'
  function AL([string]$m) { Add-Content -Path $Alog -Value $m -Encoding UTF8 }
  if (Test-Path $Alog) { Remove-Item $Alog -Force }
  $script:AnimMs = 2400.0

  $app = New-Object System.Windows.Application
  $app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
  $win.Show()
  $win.UpdateLayout()
  [System.IO.File]::WriteAllText((Join-Path $AppDir 'ready.tick'), [DateTime]::Now.ToString('HH:mm:ss.fff'))

  $script:Rec = New-Object System.Collections.ArrayList
  $script:Swc = [System.Diagnostics.Stopwatch]::StartNew()
  $script:RH = [System.EventHandler]{
    param($s, $e)
    try {
      if ($null -eq $script:Rec) { return }
      $ms = [int]$script:Swc.Elapsed.TotalMilliseconds
      $script:Rec.Add(("{0}ms win={1}x{2} base={3}x{4} content={5} mini={6} fv={7} mv={8}" -f `
        $ms, [int]$win.Width, [int]$win.Height, [int]$FullView.ActualWidth, [int]$FullView.ActualHeight, `
        [math]::Round($script:ContentLayer.Opacity, 2), [math]::Round($MiniView.Opacity, 2), `
        $FullView.Visibility, $MiniView.Visibility)) | Out-Null
    } catch {}
  }
  [System.Windows.Media.CompositionTarget]::add_Rendering($script:RH)

  # 先让窗口静置 3s（给外部截屏脚本留出启动时间），再播放折叠
  $script:TT0 = New-Object System.Windows.Threading.DispatcherTimer
  $script:TT0.Interval = [TimeSpan]::FromMilliseconds(3000)
  $script:TT0.Add_Tick({
    $script:TT0.Stop()
    [System.IO.File]::WriteAllText((Join-Path $AppDir 'collapse-start.tick'), [DateTime]::Now.ToString('HH:mm:ss.fff'))
    Set-Collapsed $true
  })
  $script:TT0.Start()

  $script:TT1 = New-Object System.Windows.Threading.DispatcherTimer
  $script:TT1.Interval = [TimeSpan]::FromMilliseconds(3000 + $script:AnimMs + 600)
  $script:TT1.Add_Tick({
    $script:TT1.Stop()
    [System.Windows.Media.CompositionTarget]::remove_Rendering($script:RH)
    AL "COLLAPSE-TRACE frames=$($script:Rec.Count)"
    # 输出全部帧，便于定位收尾那一两帧
    for ($i = 0; $i -lt $script:Rec.Count; $i++) { AL $script:Rec[$i] }
    $script:Rec = $null
    [System.Windows.Application]::Current.Shutdown()
  })
  $script:TT1.Start()
  $app.Run() | Out-Null
  exit 0
}

if ($AnimTest.IsPresent) {
  $Alog = Join-Path $AppDir 'anim.log'
  function AL([string]$m) { Add-Content -Path $Alog -Value $m -Encoding UTF8 }
  if (Test-Path $Alog) { Remove-Item $Alog -Force }
  $ShotDir = Join-Path $env:USERPROFILE 'WorkBuddy\2026-11-10-10-29-56'

  function Snap([string]$file) {
    $bw = [int][Math]::Max(1, $Root.ActualWidth)
    $bh = [int][Math]::Max(1, $Root.ActualHeight)
    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($bw, $bh, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($Root)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [System.IO.File]::Create($file)
    $enc.Save($fs)
    $fs.Close()
    AL "snap $file ${bw}x${bh}"
  }

  # 放慢到 2.4s，便于抓中间帧
  $script:AnimMs = 2400.0
  $app = New-Object System.Windows.Application
  $app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
  $win.Show()

  # 直接进入折叠终态（只切视图，窗口尺寸恒定），然后播放展开
  $FullView.Visibility = 'Collapsed'
  $MiniView.Visibility = 'Visible'
  $script:IsMini = $true
  RenderMini

  Set-Collapsed $false
  AL "animMs=$script:AnimMs"

  $script:SnapSw = [System.Diagnostics.Stopwatch]::StartNew()
  $script:ShotIdx = 0
  $tt = New-Object System.Windows.Threading.DispatcherTimer
  $tt.Interval = [TimeSpan]::FromMilliseconds(40)
  # 每 120ms 抓一帧，覆盖展开动画全程（0 ~ AnimMs+400）
  $tt.Add_Tick({
    try {
      $ms = $script:SnapSw.Elapsed.TotalMilliseconds
      $idx = [int][Math]::Floor($ms / 120)
      if ($idx -gt $script:ShotIdx -and $idx -le 24) {
        $script:ShotIdx = $idx
        Snap (Join-Path $ShotDir ("exp-{0:d2}.png" -f $idx))
      }
      if ($ms -ge 2900) {
        AL ("DONE t=$([int]$ms) size=$([int]$win.Width)x$([int]$win.Height) fw=$([int]$FullView.Width) content=$([math]::Round($script:ContentLayer.Opacity,2)) mini=$([math]::Round($MiniView.Opacity,2))")
        $tt.Stop()
        [System.Windows.Application]::Current.Shutdown()
      }
    } catch {
      AL ("ERR " + $_.Exception.ToString())
      $tt.Stop()
      [System.Windows.Application]::Current.Shutdown()
    }
  })
  $tt.Start()
  $app.Run() | Out-Null
  exit 0
}

$app = New-Object System.Windows.Application
$app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
$app.Add_DispatcherUnhandledException({
  param($s, $e)
  $ex = $e.Exception
  Log ("UI error: " + $ex.GetType().Name + ": " + $ex.Message)
  Log ("  STACK: " + ($ex.StackTrace -replace '\s+', ' '))
  if ($ex.InnerException) { Log ("  INNER: " + $ex.InnerException.Message + " | " + ($ex.InnerException.StackTrace -replace '\s+', ' ')) }
  $e.Handled = $true
})

if ($TipTest.IsPresent) {
  # 把「小方块 + 悬停气泡」那块区域放大 3 倍截出来核对
  $ShotDir = Join-Path $env:USERPROFILE 'WorkBuddy\2026-11-10-10-29-56'
  $FullView.Visibility = 'Collapsed'
  $MiniView.Visibility = 'Visible'
  $script:IsMini = $true
  RenderMini
  $win.Show()
  $win.UpdateLayout()

  function SnapTipCorner([string]$name) {
    $x0 = 200.0; $y0 = 300.0; $w = 140.0; $h = 207.0; $z = 3
    $vb = New-Object System.Windows.Media.VisualBrush($Root)
    $vb.ViewboxUnits = [System.Windows.Media.BrushMappingMode]::Absolute
    $vb.Viewbox = [System.Windows.Rect]::new($x0, $y0, $w, $h)
    $vb.Stretch = [System.Windows.Media.Stretch]::Fill
    $dv = New-Object System.Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $dc.DrawRectangle($vb, $null, [System.Windows.Rect]::new(0, 0, $w, $h))
    $dc.Close()
    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]($w * $z), [int]($h * $z), (96 * $z), (96 * $z), [System.Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($dv)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [System.IO.File]::Create((Join-Path $ShotDir $name))
    $enc.Save($fs); $fs.Close()
  }

  function ForceTipVisible {
    $TipLayer.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
    $TipLayer.Opacity = 1
    $TipShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
    $TipShift.Y = 0
    $win.UpdateLayout()
  }

  Show-Tip
  ForceTipVisible
  Log "tiptest mode=$($script:TipMode) n=$(Get-MonthRemaining) pre=$($TipPre.Text) num=$($TipNum.Text)"
  SnapTipCorner 'tip-shot-top.png'

  # 上方空间不足（方块贴屏幕上沿）时的左侧回退
  Hide-Tip $true
  $win.Top = -431   # 方块顶边离屏幕顶只剩 10px，上方放不下气泡
  $win.UpdateLayout()
  Show-Tip
  ForceTipVisible
  Log "tiptest mode=$($script:TipMode) left=$([System.Windows.Controls.Canvas]::GetLeft($TipBox))"
  SnapTipCorner 'tip-shot-left.png'

  [System.Windows.Application]::Current.Shutdown()
  exit 0
}

if ($MiniTest.IsPresent) {
  # 把小方块按 8 倍渲染成 PNG，用来核对图标是否落在虚线上、形状是否正确。
  # 窗口比方块宽 12px：左侧小竖条从方块左缘延展出去（2026-11-18），窗口窄了会被裁
  $ShotDir = Join-Path $env:USERPROFILE 'WorkBuddy\2026-11-10-10-29-56'
  $p = Get-ClampedPos ([double]$win.Left + ($script:W - $script:CW)) ([double]$win.Top + ($script:H - $script:CH)) ($script:CW + 16) ($script:CH + 22)
  $win.Width = $script:CW + 16; $win.Height = $script:CH + 22; $win.Left = $p[0]; $win.Top = $p[1]
  $FullView.Visibility = 'Collapsed'
  $MiniView.Visibility = 'Visible'
  $script:IsMini = $true
  # 注入代表状态：手动选海珠 + 当前 21.1°，竖条才有东西可看
  $script:State.GeoDistrict = '海珠区'
  $script:State.GeoCity = '广州'
  $script:Wx.HasData = $true
  $script:Wx.Temp = 21.1
  RenderMini
  $win.Show()
  $win.UpdateLayout()

  function SnapMini([string]$name) {
    # 连猫一起截：窗口高 66+22（猫在方块上方 22px 内），宽 66+12（竖条在方块左侧），画面 8 倍
    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(656, 704, 768, 768, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($Root)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
    $fs = [System.IO.File]::Create((Join-Path $ShotDir $name))
    $enc.Save($fs); $fs.Close()
  }

  $now = Get-Date
  $mins = $now.Hour * 60 + $now.Minute
  $script:Wx.Ready = $true
  # 把"现在"卡在正午 / 深夜，用日出日落区间相对当前分钟数构造
  $script:Wx.Sunrise = $mins - 60; $script:Wx.Sunset = $mins + 60
  foreach ($k in @('sunny', 'cloud', 'rain', 'snow')) {
    $script:Wx.Kind = $k
    Apply-MiniArt
    $win.UpdateLayout()
    SnapMini ("mini-$k-day.png")
  }
  $script:Wx.Kind = 'sunny'; $script:Wx.Sunrise = $mins + 120; $script:Wx.Sunset = $mins + 240
  Apply-MiniArt
  $win.UpdateLayout()
  SnapMini 'mini-sunny-night.png'
  $script:Wx.Kind = 'cloud'
  Apply-MiniArt
  $win.UpdateLayout()
  SnapMini 'mini-cloud-night.png'

  [System.Windows.Application]::Current.Shutdown()
  exit 0
}

if ($SunTest.IsPresent) {
  # 周首选项测试：隐形运行，把展开月历渲染成 PNG 后自动退出
  $ShotDir = Join-Path $env:USERPROFILE 'WorkBuddy\2026-11-10-10-29-56'
  $win.Opacity = 0   # 隐形：RenderTargetBitmap 直接渲染视觉树，不需要真的显示在屏上
  $win.Show()
  $win.UpdateLayout()
  $z = 2
  $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap((340 * $z), (507 * $z), (96 * $z), (96 * $z), [System.Windows.Media.PixelFormats]::Pbgra32)
  $bmp.Render($Root)
  $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
  $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp))
  $fs = [System.IO.File]::Create((Join-Path $ShotDir "sun-test-$([bool]$script:State.SunFirst).png"))
  $enc.Save($fs); $fs.Close()
  Log "suntest sunFirst=$($script:State.SunFirst) offsetCells=$($CalGrid.Children.Count)"
  [System.Windows.Application]::Current.Shutdown()
  exit 0
}

Setup-Tray
Log 'started'

# 开机自启带 -Collapsed：直接是小方块；手动打开则展开月历
# 窗口尺寸恒为展开尺寸（透明区域鼠标穿透，见 trans 验证），只切视图，不再缩窗口
if ($Collapsed.IsPresent) {
  $FullView.Visibility = 'Collapsed'
  $MiniView.Visibility = 'Visible'
  $script:ContentScale.ScaleX = 1.0
  $script:ContentScale.ScaleY = 1.0
  $script:ContentLayer.Opacity = 1
  $script:MiniScale.ScaleX = 1.0
  $script:MiniScale.ScaleY = 1.0
  $script:IsMini = $true
  RenderMini
}
$win.Show()

# 小方块美术是静态元素，Show 之后才能拿到真实的 Visibility，再刷一次并启动天气计时器
Apply-MiniArt
Start-WxTimers

# 云端更新：开机 25 秒后静默检查一次（2026-11-24 用户拍板：不轮询；有新版才弹气泡，点气泡即更新）
$script:UpdBootTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:UpdBootTimer.Interval = [TimeSpan]::FromSeconds(25)
$script:UpdBootTimer.Add_Tick({
  param($s, $e)
  $s.Stop()
  Start-UpdateCheck $false
})
$script:UpdBootTimer.Start()

$app.Run() | Out-Null

if ($script:Tray) { $script:Tray.Visible = $false; $script:Tray.Dispose() }
Log 'exited'
