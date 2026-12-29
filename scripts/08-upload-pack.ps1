# 08-upload-pack.ps1 - 由 08-upload-pack上传代码包.bat 调用
# 本文件为 UTF-8 带 BOM，勿用无 BOM 保存（否则中文在 Windows 里会乱码）
#
# 功能：把本地选择的文件上传到服务器：
#   - .zip → uploadDir（默认 /usr/qgTest/qgTest-upgradePacks，代码包目录）
#   - .sql → sqlDir   （默认 /usr/qgTest/qgTest-files，待执行 SQL 目录）
#   其它扩展名 → uploadDir
#   - 双击 bat：弹文件选择框（可多选 .zip / .sql）
#   - 把文件拖到 bat 上 / 命令行传路径：直接上传
#
# 认证方式（与 02 升级脚本一致）：password → PuTTY pscp/plink；keyFile → OpenSSH scp/ssh
# 上传：先传到远端 ASCII 临时名，再在服务器用 base64 解码成真实文件名（中文名不乱码），
#       过程中通过轮询远端文件大小显示进度条+百分比，结束后弹窗提示结果。

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8; $OutputEncoding = [Text.Encoding]::UTF8 } catch {}

function Info($m) { Write-Host "      $m" }
function Ok($m)   { Write-Host "      [OK] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "      [提示] $m" -ForegroundColor Yellow }
function Fail($m) { Write-Host ''; Write-Host "[错误] $m" -ForegroundColor Red; exit 1 }

function Resolve-Exe([string]$Name, [string]$Explicit, [string[]]$Candidates) {
  if ($Explicit -and (Test-Path -LiteralPath $Explicit)) { return $Explicit }
  $c = Get-Command $Name -ErrorAction SilentlyContinue
  if ($c -and $c.Source) { return $c.Source }
  foreach ($p in $Candidates) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}

function Quote-Arg([string]$s) {
  if ($s -match '[\s"]') { return '"' + ($s -replace '"', '\"') + '"' }
  return $s
}

# ---------------- 参数解析 ----------------
$ConfigPath = ''
$NoPopup = $false
$fileArgs = @()
$i = 0
while ($i -lt $args.Count) {
  $a = [string]$args[$i]
  if ($a -eq '-ConfigPath' -and ($i + 1) -lt $args.Count) {
    $ConfigPath = [string]$args[$i + 1]; $i += 2; continue
  }
  if ($a -eq '-NoPopup') { $NoPopup = $true; $i++; continue }
  $fileArgs += $a
  $i++
}
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot '08-upload-pack.config.json' }

Write-Host '==================================================' -ForegroundColor DarkGray
Write-Host '  澳门看板 · 上传代码包 / SQL' -ForegroundColor White
Write-Host '==================================================' -ForegroundColor DarkGray

# ---------------- 读取配置 ----------------
if (-not (Test-Path -LiteralPath $ConfigPath)) { Fail "找不到配置文件: $ConfigPath" }
try {
  $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
  Fail "配置文件不是合法 JSON: $ConfigPath`n       $($_.Exception.Message)"
}

$HostName  = [string]$cfg.host
$User      = if ($cfg.user) { [string]$cfg.user } else { 'root' }
$Port      = if ($cfg.port) { [int]$cfg.port } else { 22 }
$Password  = [string]$cfg.password
$HostKey   = [string]$cfg.hostKey
$KeyFile   = [string]$cfg.keyFile
$UploadDir = if ($cfg.uploadDir) { [string]$cfg.uploadDir } else { '/usr/qgTest/qgTest-upgradePacks' }
$SqlDir    = if ($cfg.sqlDir)    { [string]$cfg.sqlDir }    else { '/usr/qgTest/qgTest-files' }

if (-not $HostName -or $HostName -match '^(YOUR_|请填写|服务器)') { Fail '配置文件里还没有填 host（服务器 IP）' }

# 私钥：相对路径按脚本目录解析；复制到临时文件并收紧权限
$KeyTmp = ''
$KeySource = ''
if ($KeyFile) {
  if (-not [IO.Path]::IsPathRooted($KeyFile)) { $KeyFile = Join-Path $PSScriptRoot $KeyFile }
  $KeySource = $KeyFile
  if (-not (Test-Path -LiteralPath $KeyFile)) { Fail "找不到私钥文件：$KeyFile" }
  try {
    $KeyTmp = Join-Path ([IO.Path]::GetTempPath()) ("qgtest-key-{0}" -f $PID)
    Copy-Item -LiteralPath $KeyFile -Destination $KeyTmp -Force
    & icacls $KeyTmp /inheritance:r /grant:r "$($env:USERNAME):(R)" *> $null
    $KeyFile = $KeyTmp
  } catch {
    $KeyTmp = ''
    Warn "私钥临时副本创建失败，直接使用原文件：$($_.Exception.Message)"
  }
}

# ---------------- 认证方式准备 ----------------
$usePutty = [bool]$Password
$PlinkExe = $null; $PscpExe = $null; $pwFile = ''
if ($usePutty) {
  $PlinkExe = Resolve-Exe 'plink' ([string]$cfg.plinkPath) @(
    "$env:ProgramFiles\PuTTY\plink.exe", "${env:ProgramFiles(x86)}\PuTTY\plink.exe")
  $PscpExe = Resolve-Exe 'pscp' ([string]$cfg.pscpPath) @(
    "$env:ProgramFiles\PuTTY\pscp.exe", "${env:ProgramFiles(x86)}\PuTTY\pscp.exe")
  if (-not $PlinkExe -or -not $PscpExe) { Warn '配置了 password，但没找到 PuTTY 的 plink/pscp；改为 OpenSSH'; $usePutty = $false }
}
if (-not $usePutty) {
  if (-not (Get-Command ssh -ErrorAction SilentlyContinue) -or -not (Get-Command scp -ErrorAction SilentlyContinue)) {
    Fail 'Windows 上没有找到 ssh/scp 客户端。请用「设置 → 应用 → 可选功能 → OpenSSH 客户端」安装后重试'
  }
}

function Invoke-Remote([string]$cmd) {
  if ($usePutty) {
    $a = @()
    if ($HostKey) { $a += @('-batch', '-hostkey', $HostKey) }
    $a += @('-pwfile', $pwFile)
    if ($Port -ne 22) { $a += @('-P', "$Port") }
    $a += @($target, $cmd)
    & $PlinkExe @a
  } else {
    $a = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15')
    if ($KeyFile) { $a += @('-i', $KeyFile) }
    if ($Port -ne 22) { $a += @('-p', "$Port") }
    $a += @($target, $cmd)
    & ssh @a
  }
  return $LASTEXITCODE
}

# 远程命令，返回 stdout 文本（stderr 也并入，调用方用正则取数字）
function Invoke-RemoteOut([string]$cmd) {
  if ($usePutty) {
    $a = @()
    if ($HostKey) { $a += @('-batch', '-hostkey', $HostKey) }
    $a += @('-pwfile', $pwFile)
    if ($Port -ne 22) { $a += @('-P', "$Port") }
    $a += @($target, $cmd)
    return ((& $PlinkExe @a 2>&1 | Out-String) -replace "`r", '')
  } else {
    $a = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5')
    if ($KeyFile) { $a += @('-i', $KeyFile) }
    if ($Port -ne 22) { $a += @('-p', "$Port") }
    $a += @($target, $cmd)
    return ((& ssh @a 2>&1 | Out-String) -replace "`r", '')
  }
}

# 上传单个文件（scp/pscp -q 静默），同时轮询远端文件大小绘制进度条；返回退出码
function Send-FileWithProgress([string]$localPath, [string]$remotePath, [long]$total) {
  $exe = $null; $argList = @()
  if ($usePutty) {
    $exe = $PscpExe
    if ($HostKey) { $argList += @('-batch', '-hostkey', $HostKey) }
    $argList += @('-pwfile', $pwFile, '-q')
    if ($Port -ne 22) { $argList += @('-P', "$Port") }
  } else {
    $exe = (Get-Command scp).Source
    $argList += @('-q', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15')
    if ($KeyFile) { $argList += @('-i', $KeyFile) }
    if ($Port -ne 22) { $argList += @('-P', "$Port") }
  }
  $argList += @($localPath, "${target}:$remotePath")
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = (($argList | ForEach-Object { Quote-Arg $_ }) -join ' ')
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $proc = [System.Diagnostics.Process]::Start($psi)

  $lastPct = -1
  while (-not $proc.HasExited) {
    $cur = 0
    $out = Invoke-RemoteOut "stat -c %s '$remotePath' 2>/dev/null"
    if ($out -match '(?m)^\s*(\d+)\s*$') { $cur = [long]$Matches[1] }
    $pct = if ($total -gt 0) { [Math]::Min(100, [int](($cur * 100) / $total)) } else { 100 }
    if ($pct -ne $lastPct) {
      $filled = [int]($pct / 5)
      $bar = ('#' * $filled) + ('-' * (20 - $filled))
      Write-Host ("`r      [{0}] {1,3}%  {2:N0}/{3:N0} KB" -f $bar, $pct, ($cur / 1KB), ($total / 1KB)) -NoNewline
      $lastPct = $pct
    }
    Start-Sleep -Milliseconds 500
  }
  $proc.WaitForExit()
  Write-Host ("`r      [####################] 100%  {0:N0} KB        " -f ($total / 1KB))
  return $proc.ExitCode
}

function Select-Files {
  $fs = @()
  if ($script:fileArgs.Count -gt 0) {
    foreach ($a in $script:fileArgs) {
      $p = $a.Trim('"')
      if (Test-Path -LiteralPath $p -PathType Leaf) { $fs += (Resolve-Path -LiteralPath $p).Path }
      else { Fail "文件不存在：$p" }
    }
    $script:fileArgs = @()   # 命令行/拖拽参数只用一次，之后继续上传走选择框
    return $fs
  }
  Add-Type -AssemblyName System.Windows.Forms | Out-Null
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.Title = '选择要上传的文件（可多选 zip / sql）'
  $dlg.Filter = '代码包与SQL (*.zip;*.sql)|*.zip;*.sql|代码包 (*.zip)|*.zip|SQL 文件 (*.sql)|*.sql|所有文件 (*.*)|*.*'
  $dlg.Multiselect = $true
  $initDir = if ($cfg.localDir) { [string]$cfg.localDir } else { '' }
  if ($initDir) {
    if (-not [IO.Path]::IsPathRooted($initDir)) { $initDir = Join-Path $PSScriptRoot $initDir }
    if (Test-Path -LiteralPath $initDir) { $dlg.InitialDirectory = $initDir }
  }
  if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return @() }
  return @($dlg.FileNames)
}

if ($usePutty) {
  $pwFile = Join-Path ([IO.Path]::GetTempPath()) ("qgtest-pw-{0}.txt" -f $PID)
  [IO.File]::WriteAllText($pwFile, $Password, (New-Object Text.UTF8Encoding $false))
  try { & icacls $pwFile /inheritance:r /grant:r "$($env:USERNAME):(R)" *> $null } catch {}
}

$target = "$User@$HostName"
$authText = if ($Password) { '密码（配置文件，PuTTY）' } elseif ($KeyFile) { "密钥（$KeySource）" } else { '运行时手动输入密码（OpenSSH）' }
$overallFail = 0
$round = 0
while ($true) {
  $round++
  $files = @(Select-Files)
  if ($files.Count -eq 0) { Write-Host '  已取消'; break }

  Write-Host ''
  foreach ($f in $files) {
    $sz = [math]::Round((Get-Item -LiteralPath $f).Length / 1KB, 1)
    $dest = if ([IO.Path]::GetExtension($f).ToLower() -eq '.sql') { $SqlDir } else { $UploadDir }
    Info ("待上传 : {0}（{1} KB） -> {2}" -f [IO.Path]::GetFileName($f), $sz, $dest)
  }
  Info "服务器 : $target"
  Info "认证方式: $authText"

  $tempDir = Join-Path ([IO.Path]::GetTempPath()) ("qgtest-upload-{0}-{1}" -f $PID, $round)
  $okCount = 0; $failCount = 0
  $summaryLines = @()
  try {
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    $ensured = @{}
    $n = 0
  foreach ($f in $files) {
    $n++
    $name = [IO.Path]::GetFileName($f)
    $ext = [IO.Path]::GetExtension($f).ToLower()
    $destDir = if ($ext -eq '.sql') { $SqlDir } else { $UploadDir }
    $remoteExt = if ($ext -eq '.sql') { 'sql' } else { 'zip' }
    $localSize = (Get-Item -LiteralPath $f).Length

    Write-Host ''
    Write-Host "[$n/$($files.Count)] 上传 $name -> $destDir" -ForegroundColor Cyan

    if (-not $ensured.ContainsKey($destDir)) {
      $rc = Invoke-Remote "mkdir -p '$destDir'"
      if ($rc -ne 0) { Write-Host "      [失败] 无法连接服务器或无法创建目录 $destDir（退出码 $rc）" -ForegroundColor Red; $failCount++; $summaryLines += "失败: $name"; continue }
      $ensured[$destDir] = $true
    }

    $stage = Join-Path $tempDir ("upload-{0}.{1}" -f $n, $remoteExt)
    Copy-Item -LiteralPath $f -Destination $stage -Force

    $remoteTmp = "$destDir/.uploading-" + $PID + "-$n.$remoteExt"
    $rc = Send-FileWithProgress $stage $remoteTmp $localSize
    if ($rc -ne 0) {
      Write-Host "      [失败] 上传失败（退出码 $rc）" -ForegroundColor Red
      $failCount++; $summaryLines += "失败: $name"
      Invoke-Remote "rm -f '$remoteTmp'" | Out-Null
      continue
    }

    # 远端改回真实文件名（base64 传中文名），并校验大小
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($name))
    $cmd = "f=`"`$(echo '$b64' | base64 -d)`"; mv -f '$remoteTmp' `"$destDir/`$f`" && stat -c %s `"$destDir/`$f`""
    $out = Invoke-RemoteOut $cmd
    $remoteSize = ''
    if ($out -match '(?m)^\s*(\d+)\s*$') { $remoteSize = $Matches[1] }
    $rc = $LASTEXITCODE
    if ($rc -ne 0 -or $remoteSize -ne [string]$localSize) {
      Write-Host "      [失败] 远端校验失败（退出码 $rc，本地 $localSize 字节，远端 '$remoteSize'）" -ForegroundColor Red
      $failCount++; $summaryLines += "失败: $name"
      continue
    }
    Write-Host "      [OK] 已上传：$destDir/$name（$([math]::Round($localSize/1KB,1)) KB）" -ForegroundColor Green
    $okCount++; $summaryLines += "OK: $name"
  }
  }
  finally {
    if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
  }

  Write-Host ''
  $title = '上传完成'
  if ($failCount -eq 0) {
    $msg = "上传完成：成功 $okCount 个文件`n代码包 → $UploadDir`nSQL → $SqlDir"
    Write-Host "==================================================" -ForegroundColor Green
    Write-Host "  上传完成：$okCount 个文件" -ForegroundColor Green
    Write-Host "  代码包目录: $UploadDir" -ForegroundColor Green
    Write-Host "  SQL 目录  : $SqlDir" -ForegroundColor Green
    Write-Host "==================================================" -ForegroundColor Green
  } else {
    $title = '上传有失败'
    $msg = "上传结束：成功 $okCount 个，失败 $failCount 个`n失败文件：`n" + (($summaryLines | Where-Object { $_ -like '失败*' }) -join "`n")
    Write-Host "  上传结束：成功 $okCount 个，失败 $failCount 个" -ForegroundColor Yellow
  }
  $overallFail += $failCount

  if ($NoPopup) { break }
  $res = $null
  try {
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    $icon = if ($failCount -eq 0) { [System.Windows.Forms.MessageBoxIcon]::Information } else { [System.Windows.Forms.MessageBoxIcon]::Warning }
    $res = [System.Windows.Forms.MessageBox]::Show($msg + "`n`n是否继续上传其他文件？", $title, [System.Windows.Forms.MessageBoxButtons]::YesNo, $icon)
  } catch { $res = $null }
  if ($res -ne [System.Windows.Forms.DialogResult]::Yes) { break }
}

if ($KeyTmp -and (Test-Path -LiteralPath $KeyTmp)) { Remove-Item -LiteralPath $KeyTmp -Force -ErrorAction SilentlyContinue }
if ($pwFile -and (Test-Path -LiteralPath $pwFile)) { Remove-Item -LiteralPath $pwFile -Force -ErrorAction SilentlyContinue }

Write-Host ''
Write-Host '  已退出上传' -ForegroundColor DarkGray
if ($overallFail -eq 0) { exit 0 } else { exit 1 }
