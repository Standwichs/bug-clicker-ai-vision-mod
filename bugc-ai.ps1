<#
  BUG Clicker桌宠AImod · 核心引擎 (v1)
  ------------------------------------------------------------
  做的事：截屏 → 交给模型（OpenAI 协议 / Anthropic 协议）→ 把回答写进
          BUG Clicker 角色的台词文件 → 桌宠自动重载并说出来。

  用法（一般不用手敲，双击同名 .bat 即可）：
    -Setup      首次设置：填 API Key / 模型 / 间隔
    -Loop       常驻循环（按间隔截图提问）
    -Once       现在问一次
    -Restore    还原角色原本的台词
    -SelfTest   只体检，不联网：找目录、读角色、试截图、试写读
    -TestApi    只测 Key 能不能用（发一句纯文字）
    -DryRun     不联网，用固定句子跑一遍完整流程
    -Say "文字" 直接把一段文字送进桌宠（调试 / 手动播报）

  说明：只读取屏幕截图，不改动 BUG Clicker 程序本身。
#>
[CmdletBinding()]
param(
  [switch]$Loop,
  [switch]$Once,
  [switch]$Setup,
  [switch]$Restore,
  [switch]$SelfTest,
  [switch]$TestApi,
  [switch]$DryRun,
  [switch]$NoPause,
  [string]$WatchTimer = '',
  [string]$ConfigFile = '',
  [int]$WatchParent = 0,
  [switch]$ShowMemory,
  [switch]$Pack,
  [string]$PackName = '',
  [int]$IntervalSeconds = 0,
  [string]$Say = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$Root       = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $Root 'config.json'
if ($ConfigFile) { $ConfigPath = $ConfigFile }   # 测试用：别碰真配置
$LogDir     = Join-Path $Root 'logs'
$StatePath  = Join-Path $Root 'pending-state.json'
$LastReply  = Join-Path $Root 'last-reply.txt'
$ShotDir    = Join-Path $Root 'shots'
foreach ($d in @($LogDir, $ShotDir)) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null } }

# ───────────────────────── 小工具 ─────────────────────────
function Log([string]$msg) {
  $line = ('[{0}] {1}' -f (Get-Date -Format 'MM-dd HH:mm:ss'), $msg)
  Write-Host $line
  try { Add-Content -Path (Join-Path $LogDir ('ai-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))) -Value $line -Encoding UTF8 } catch { }
}

function New-DefaultConfig {
  [ordered]@{
    provider        = 'openai'      # openai = OpenAI 协议（大部分厂商通用）；anthropic = Claude 协议
    baseUrl         = 'https://api.openai.com/v1'
    apiKey          = ''
    model           = 'gpt-4o-mini'
    mode            = 'hint'        # hint = 先冒一句提示、点一下才说全文；auto = 自动把全文嘀咕出来
    intervalSeconds = 300           # 循环模式下每隔多少秒截一次屏
    hint            = '叮～点我一下'
    hintIdleMs      = 8000          # 提示语出现前的大致等待（毫秒，实际 0.6~1.4 倍）
    hintWindowSec   = 30            # 提示语最多保留多少秒（避免一直重复）
    maxWidth        = 1400          # 截图缩到多宽再发给模型（越小越省钱）
    maxChars        = 60            # 回答最多多少字
    skipIdleMinutes = 3             # 键鼠空闲超过这么多分钟就跳过（省流量）
    skipUnchanged   = $true         # 画面没变就不重复调用模型
    keepReplyMinutes= 15            # 回答最多在“点一下”台词里放多久，超时还原原台词
    characterId     = ''            # 留空 = 自动选（取桌面上正在显示的第一个角色）
    dataDir         = ''            # 留空 = 自动找 “BUG Clicker 데이터”
    persona         = '这是一段默认人格设定文本'
    extraPrompt     = ''
    memoryEnabled   = $false        # 上下文记忆：每次“看到什么 + 说了什么”存本地，下次一起发
    memoryTurns     = 6             # 回忆最近几轮
    memoryKeep      = 40            # 本地最多存多少条（超了自动删最旧的）
    logKeepDays     = 7             # 日志保留多少天（0 = 不清理）
    targetMode      = 'random'      # random = 多角色时每轮随机挑一只；fixed = 只用 characterId
    aiCharacters    = @()           # 允许 AI 说话的角色名单；空 = 只让 characterId 那一只
    timeoutSec      = 60            # 单次请求超时（秒）；本地小模型可以调大
    clickRevertMinutes = 0.5        # 回答最多占用「点一下」多少分钟（0.5 = 30 秒），到点自动换回原台词
  }
}

function Load-Config {
  if (-not (Test-Path $ConfigPath)) {
    $cfg = New-DefaultConfig
    ($cfg | ConvertTo-Json -Depth 6) | Set-Content -Path $ConfigPath -Encoding UTF8
    Log "已生成默认 config.json —— 请先运行 设置.bat 填 API Key。"
    return $cfg
  }
  $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8
  $o = $raw | ConvertFrom-Json
  $cfg = New-DefaultConfig
  $missing = $false
  foreach ($k in @($cfg.Keys)) {
    if ($o.PSObject.Properties.Name -contains $k) { $cfg[$k] = $o.$k } else { $missing = $true }
  }
  if ($missing) { Save-Config $cfg }   # 旧配置缺新键时自动补齐，方便你直接改文件
  return $cfg
}

function Save-Config($cfg) {
  # 写配置前先留一份旧版，避免把填好的 Key / 地址抹掉后找不回来
  if (Test-Path $ConfigPath) { try { Copy-Item $ConfigPath ($ConfigPath + '.bak') } catch { } }
  ($cfg | ConvertTo-Json -Depth 6) | Set-Content -Path $ConfigPath -Encoding UTF8
}

# 找到角色的数据目录（BUG Clicker 데이터）
function Find-DataDir([string]$given) {
  if ($given -and (Test-Path (Join-Path $given 'characters'))) { return (Resolve-Path $given).Path }

  # 1) 正在运行的 BUG Clicker：命令行里带着 --user-data-dir，最准
  try {
    foreach ($pr in (Get-CimInstance Win32_Process -Filter "Name='BUG-Clicker.exe'" -ErrorAction SilentlyContinue)) {
      if ($pr.CommandLine -and $pr.CommandLine -match '--user-data-dir="?([^"]+)"?') {
        $q = $Matches[1]
        if (Test-Path (Join-Path $q 'characters')) { return $q }
      }
    }
  } catch { }

  # 2) 正在运行的 BUG Clicker：exe 同目录下的 “BUG Clicker …” 文件夹
  try {
    foreach ($pr in (Get-Process -Name 'BUG-Clicker' -ErrorAction SilentlyContinue)) {
      $exeDir = ''
      try { $exeDir = Split-Path -Parent $pr.Path } catch { }
      if (-not $exeDir -or -not (Test-Path $exeDir)) { continue }
      $hit = Get-ChildItem $exeDir -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -like 'BUG Clicker*' -and (Test-Path (Join-Path $_.FullName 'characters')) } |
             Select-Object -First 1
      if ($hit) { return $hit.FullName }
    }
  } catch { }

  # 3) 常见位置扫一遍（换电脑、换用户名都能找到）
  $roots = @("$env:USERPROFILE", "$env:USERPROFILE\Desktop", "$env:USERPROFILE\Downloads",
             "$env:USERPROFILE\Documents", $env:APPDATA, $env:LOCALAPPDATA,
             'C:\Program Files', 'C:\Program Files (x86)')
  foreach ($r in $roots) {
    if (-not $r -or -not (Test-Path $r)) { continue }
    $hit = Get-ChildItem -Path $r -Directory -Filter 'BUG Clicker*' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
           Where-Object { Test-Path (Join-Path $_.FullName 'characters') } | Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }

  # 4) 其它盘符
  foreach ($drv in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'C' })) {
    $r = $drv.Root
    if (-not $r -or -not (Test-Path $r)) { continue }
    $hit = Get-ChildItem -Path $r -Directory -Filter 'BUG Clicker*' -Recurse -Depth 2 -ErrorAction SilentlyContinue |
           Where-Object { Test-Path (Join-Path $_.FullName 'characters') } | Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }
  return ''
}

# 当前桌面上的角色（state.json 里还开着的那些）
function Get-OnScreenCharIds([string]$dataDir) {
  $charsDir = Join-Path $dataDir 'characters'
  $ids = @()
  $stateFile = Join-Path $dataDir 'state.json'
  if (Test-Path $stateFile) {
    try {
      $st = (Get-Content $stateFile -Raw -Encoding UTF8) | ConvertFrom-Json
      foreach ($pet in @($st.pets)) {
        if ($pet.charId -and (Test-Path (Join-Path (Join-Path $charsDir $pet.charId) 'character.json'))) { $ids += [string]$pet.charId }
      }
    } catch { }
  }
  if ($ids.Count -eq 0) {
    $ids = @(Get-ChildItem $charsDir -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'default' -and (Test-Path (Join-Path $_.FullName 'character.json')) } |
             Select-Object -ExpandProperty Name)
  }
  return @($ids | Select-Object -Unique)
}

# 多角色：每轮只挑一只，截图也只发一次
function Pick-Target($cfg, [string]$dataDir, [string]$fallbackId, [string]$fallbackFile) {
  $allowed = @()
  foreach ($x in @($cfg.aiCharacters)) { if ($x) { $allowed += [string]$x } }
  if ($allowed.Count -eq 0) { return @($fallbackId, $fallbackFile) }   # 没设名单：只用配置里的那只
  if ($allowed.Count -eq 1) { return @($allowed[0], (Get-CharFile $dataDir $allowed[0])) }

  # 多只候选：优先在“当前开着的”里面挑，一只都不在就退回整份名单
  $on = @(Get-OnScreenCharIds $dataDir)
  $pool = @($allowed | Where-Object { $on -contains $_ })
  if ($pool.Count -eq 0) { $pool = $allowed }
  $pick = [string]$pool[(Get-Random -Minimum 0 -Maximum $pool.Count)]
  return @($pick, (Get-CharFile $dataDir $pick))
}

# 日志只留最近几天
function Clear-OldLogs([int]$days) {
  if ($days -le 0) { return 0 }
  $cut = (Get-Date).AddDays(-$days)
  $n = 0
  Get-ChildItem $LogDir -Filter 'ai-*.log' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt $cut } |
    ForEach-Object { try { Remove-Item $_.FullName -ErrorAction SilentlyContinue; $n++ } catch { } }
  return $n
}

# 正在桌面上的角色（取 state.json 里排前面的）
function Find-CharId([string]$dataDir, [string]$given) {
  $charsDir = Join-Path $dataDir 'characters'
  if ($given -and (Test-Path (Join-Path $charsDir (Join-Path $given 'character.json')))) { return $given }
  $stateFile = Join-Path $dataDir 'state.json'
  if (Test-Path $stateFile) {
    try {
      $st = (Get-Content $stateFile -Raw -Encoding UTF8) | ConvertFrom-Json
      foreach ($p in @($st.pets)) {
        if ($p.charId -and (Test-Path (Join-Path $charsDir (Join-Path $p.charId 'character.json')))) { return $p.charId }
      }
    } catch { }
  }
  $first = Get-ChildItem $charsDir -Directory -ErrorAction SilentlyContinue |
           Where-Object { Test-Path (Join-Path $_.FullName 'character.json') } | Select-Object -First 1
  if ($first) { return $first.Name }
  return ''
}

function Get-CharFile([string]$dataDir, [string]$charId) {
  return (Join-Path $dataDir ('characters\{0}\character.json' -f $charId))
}

# ───────────────────────── 截图 ─────────────────────────
if (-not ('Win32Help' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class Win32Help {
  [StructLayout(LayoutKind.Sequential)] public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  public static uint IdleMs() {
    LASTINPUTINFO i = new LASTINPUTINFO();
    i.cbSize = (uint)Marshal.SizeOf(i);
    if (!GetLastInputInfo(ref i)) return 0;
    return ((uint)Environment.TickCount - i.dwTime);
  }
}
'@
}
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

function Save-Shot([int]$maxWidth) {
  [void][Win32Help]::SetProcessDPIAware()
  $vs  = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $bmp = New-Object System.Drawing.Bitmap $vs.Width, $vs.Height
  $g   = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($vs.Left, $vs.Top, 0, 0, $bmp.Size)
  $g.Dispose()

  if ($maxWidth -gt 0 -and $bmp.Width -gt $maxWidth) {
    $h   = [int]([math]::Round($bmp.Height * $maxWidth / $bmp.Width))
    $small = New-Object System.Drawing.Bitmap $maxWidth, $h
    $g2  = [System.Drawing.Graphics]::FromImage($small)
    $g2.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g2.DrawImage($bmp, 0, 0, $maxWidth, $h)
    $g2.Dispose()
    $bmp.Dispose()
    $bmp = $small
  }

  $ms = New-Object System.IO.MemoryStream
  $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
  $ep = New-Object System.Drawing.Imaging.EncoderParameters 1
  $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality), ([long]78)
  $bmp.Save($ms, $codec, $ep)
  $bytes = $ms.ToArray()
  $ms.Dispose()
  $bmp.Dispose()

  $sha = [System.Security.Cryptography.SHA256]::Create()
  $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
  $sha.Dispose()
  return [pscustomobject]@{ Bytes = $bytes; Hash = $hash }
}

# ───────────────────────── 模型调用 ─────────────────────────
function Get-ApiError($err) {
  $msg = $err.Exception.Message
  try {
    $resp = $err.Exception.Response
    if ($resp) {
      $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
      $body = $sr.ReadToEnd()
      if ($body) { return ("{0} | {1}" -f $msg, $body) }
    }
  } catch { }
  return $msg
}

$script:LastHttp = $null
function Invoke-JsonPost([string]$url, $headers, [byte[]]$bodyBytes, [int]$timeoutSec = 60) {
  # 不用 Invoke-RestMethod：PS 5.1 会按对方声明的字符集解码，
  # 对方没写 charset 时中文会变成乱码。这里一律按 UTF-8 字节解。
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $resp = Invoke-WebRequest -Uri $url -Method Post -Headers $headers -Body $bodyBytes `
              -TimeoutSec $timeoutSec -UseBasicParsing
  } catch {
    $sw.Stop()
    $script:LastHttp = [pscustomobject]@{ Ok = $false; Status = 0; Ms = $sw.ElapsedMilliseconds; Raw = '' }
    throw (Get-ApiError $_)
  }
  $sw.Stop()
  $ms = New-Object System.IO.MemoryStream
  try {
    $resp.RawContentStream.Position = 0
    $resp.RawContentStream.CopyTo($ms)
  } catch { }
  $text = [Text.Encoding]::UTF8.GetString($ms.ToArray())
  $ms.Dispose()
  $script:LastHttp = [pscustomobject]@{ Ok = $true; Status = [int]$resp.StatusCode; Ms = $sw.ElapsedMilliseconds; Raw = $text }
  try {
    return ($text | ConvertFrom-Json)
  } catch {
    $head = $text
    if ($head.Length -gt 200) { $head = $head.Substring(0, 200) }
    throw ('返回的不是 JSON（可能是网关/登录页）：' + $head)
  }
}

function Invoke-Model([byte[]]$imageBytes, [string]$textPrompt, $cfg, [string]$charId = '') {
  $key = [string]$cfg.apiKey
  $isLocal = (([string]$cfg.provider -eq 'local') -or ([string]$cfg.baseUrl -match '127\.0\.0\.1|localhost'))
  if ([string]::IsNullOrWhiteSpace($key)) {
    if ($isLocal) { $key = 'local' }   # 本地服务一般不看 Key
    else { throw 'API Key 还没填，先双击 设置.bat' }
  }
  $base = ([string]$cfg.baseUrl).TrimEnd('/')
  $sys  = Get-SystemPrompt $charId $cfg
  $maxTokens = 400
  $timeout = 60
  if ($cfg.timeoutSec) { $timeout = [int]$cfg.timeoutSec }
  if ($timeout -lt 5) { $timeout = 5 }

  $hasImage = ($imageBytes -ne $null -and $imageBytes.Length -gt 0)
  $b64 = ''
  if ($hasImage) { $b64 = [Convert]::ToBase64String($imageBytes) }

  if ($cfg.provider -eq 'anthropic') {
    $content = @()
    if ($hasImage) {
      $content += @{ type = 'image'; source = @{ type = 'base64'; media_type = 'image/jpeg'; data = $b64 } }
    }
    $content += @{ type = 'text'; text = $textPrompt }
    $body = @{
      model      = [string]$cfg.model
      max_tokens = $maxTokens
      system     = $sys
      messages   = @(@{ role = 'user'; content = $content })
    } | ConvertTo-Json -Depth 12 -Compress
    $headers = @{
      'x-api-key'         = $key
      'anthropic-version' = '2023-06-01'
      'Content-Type'      = 'application/json; charset=utf-8'
    }
    try {
      $r = Invoke-JsonPost ($base + '/messages') $headers ([Text.Encoding]::UTF8.GetBytes($body)) $timeout
    } catch { throw (Get-ApiError $_) }
    $out = ''
    foreach ($c in @($r.content)) { if ($c.type -eq 'text') { $out = $out + $c.text } }
    return $out
  }

  # OpenAI 协议（OpenAI / DeepSeek / 智谱 / 通义 / Moonshot / 各类中转 都走这里）
  $userContent = @()
  if ($hasImage) {
    $userContent += @{ type = 'text'; text = $textPrompt }
    $userContent += @{ type = 'image_url'; image_url = @{ url = ('data:image/jpeg;base64,' + $b64) } }
  } else {
    $userContent += @{ type = 'text'; text = $textPrompt }
  }
  $msgs = @()
  if (-not [string]::IsNullOrWhiteSpace($sys)) { $msgs += @{ role = 'system'; content = $sys } }
  $msgs += @{ role = 'user'; content = $userContent }

  $body = @{
    model       = [string]$cfg.model
    messages    = $msgs
    max_tokens  = $maxTokens
    temperature = 0.8
  } | ConvertTo-Json -Depth 12 -Compress
  $headers = @{ 'Authorization' = ('Bearer ' + $key); 'Content-Type' = 'application/json; charset=utf-8' }
  try {
    $r = Invoke-JsonPost ($base + '/chat/completions') $headers ([Text.Encoding]::UTF8.GetBytes($body)) $timeout
  } catch { throw (Get-ApiError $_) }

  $msg = $r.choices[0].message
  if ($null -eq $msg) { return '' }
  $c = $msg.content
  if ($c -is [string]) { return $c }
  $out = ''
  foreach ($p in @($c)) { if ($p.text) { $out = $out + $p.text } }
  return $out
}

function ConvertFrom-ModelText([string]$t, [int]$maxChars) {
  if ($null -eq $t) { return '' }
  $s = [string]$t
  $s = $s -replace '(?s)```.*?```', ' '          # 去代码块
  $s = $s -replace '\*\*|__|`|^#+\s*', ''         # 去 markdown 记号
  $s = $s -replace '\r?\n+', ' '                  # 换行变空格（气泡单行更稳）
  $s = $s -replace '["“”「」『』]', ''
  $s = $s.Trim(' ', "`t", '-', ':', '：')
  if ($maxChars -gt 0 -and $s.Length -gt $maxChars) {
    $s = $s.Substring(0, $maxChars).TrimEnd() + '…'
  }
  return $s
}

# ───────────────────────── 写进桌宠 ─────────────────────────
function Read-CharJson([string]$file) {
  $raw = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
  $raw = $raw.TrimStart([char]0xFEFF)
  return ($raw | ConvertFrom-Json)
}

function Save-CharJson([string]$file, $obj) {
  $json = $obj | ConvertTo-Json -Depth 100
  $enc  = New-Object System.Text.UTF8Encoding($false)
  $tmp  = $file + '.bugc-tmp'
  [IO.File]::WriteAllText($tmp, $json, $enc)
  # 先写临时文件再替换，避免程序正好读到半个文件
  if (Test-Path $file) { Copy-Item $file ($file + '.bugc-bak') -Force }
  Move-Item -Path $tmp -Destination $file -Force
}

function Save-Pending($obj, [string]$file) {
  $snap = [ordered]@{
    charFile    = $file
    writtenAt   = (Get-Date).ToString('o')
    lines       = @($obj.lines)
    idleLines   = @($obj.idleLines)
    idleMs      = $obj.idleMs
    bubbleMs    = $obj.bubbleMs
    inOrder     = $obj.inOrder
    lineSounds  = $obj.lineSounds
    lineSoundOn = $obj.lineSoundOn
  }
  ($snap | ConvertTo-Json -Depth 10) | Set-Content -Path $StatePath -Encoding UTF8
}

# 每次写入后刷新时间戳：后台计时器靠它判断是不是自己那一轮
function Touch-Pending {
  if (-not (Test-Path $StatePath)) { return }
  try {
    $s = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $s.writtenAt = (Get-Date).ToString('o')
    ($s | ConvertTo-Json -Depth 6) | Set-Content -Path $StatePath -Encoding UTF8
  } catch { }
}

# 独立的隐藏进程：主窗口关了也照样撤提示语 / 换回原台词
function Start-Watchdog([string]$stamp) {
  if (-not $stamp) { return }
  try {
    $q = '"' + $PSCommandPath + '"'
    $argv = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$q,'-WatchTimer',$stamp,'-NoPause')
    try {
      # 记住启动它的那个窗口（cmd）。窗口一关就走人，好让计时器立刻撤回
      $ppid = [int](Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
      if ($ppid -gt 0) { $argv += @('-WatchParent', [string]$ppid) }
    } catch { }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argv -WindowStyle Hidden | Out-Null
  } catch { }
}

function Restore-Partial([string]$file, [switch]$Full) {
  if (-not (Test-Path $StatePath)) { return $false }
  $snap = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
  # 随机角色模式下，以写入时记录的那个文件为准
  if ($snap.charFile -and (Test-Path $snap.charFile)) { $file = $snap.charFile }
  $obj  = Read-CharJson $file
  $obj.idleLines = @($snap.idleLines)
  $obj.idleMs    = $snap.idleMs
  if ($Full) {
    $obj.lines   = @($snap.lines)
    $obj.bubbleMs = $snap.bubbleMs
    $obj.inOrder  = $snap.inOrder
    if ($null -ne $snap.lineSounds) { $obj.lineSounds = $snap.lineSounds }
    if ($null -ne $snap.lineSoundOn) { $obj.lineSoundOn = $snap.lineSoundOn }
  }
  Save-CharJson $file $obj
  if ($Full) { Remove-Item $StatePath -Force }
  return $true
}

function Test-EditorOpen {
  if (-not ('BugWin' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class BugWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetWindowThreadProcessId(IntPtr h, out int pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  public static int Count(int[] pids){
    int n = 0;
    EnumWindows((h, l) => {
      int pid; GetWindowThreadProcessId(h, out pid);
      if (Array.IndexOf(pids, pid) < 0) return true;
      if (!IsWindowVisible(h)) return true;
      StringBuilder sb = new StringBuilder(300); GetWindowTextW(h, sb, 300);
      string s = sb.ToString();
      if (s.StartsWith("BUG Clicker") && s.IndexOf((char)0x00B7) < 0 && s.Length > 12) n++;
      return true;
    }, IntPtr.Zero);
    return n;
  }
}
'@
  }
  $pids = @(Get-Process -Name 'BUG-Clicker' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
  if ($pids.Count -eq 0) { return $false }
  return ([BugWin]::Count([int[]]$pids) -gt 0)
}

function Write-ToPet([string]$reply, [string]$hint, $cfg, [string]$charFile, [string]$modeOverride = '') {
  $obj = Read-CharJson $charFile
  if (-not (Test-Path $StatePath)) { Save-Pending $obj $charFile }   # 只在第一次写时记下原台词

  $mode = ([string]$cfg.mode).ToLower()
  if ($modeOverride) { $mode = $modeOverride.ToLower() }
  $obj.lines = @($reply)
  if ($mode -eq 'auto') {
    $obj.idleLines = @($reply)
    $obj.idleMs = [int]$cfg.hintIdleMs
  } elseif ($mode -eq 'hint') {
    $obj.idleLines = @($hint)
    # 提示窗口太短时，把等待压下来，否则提示还没来得及冒就被撤了
    $idle = [int]$cfg.hintIdleMs
    $win = [int]$cfg.hintWindowSec * 1000
    if ($win -gt 0 -and ($idle * 1.4) -gt $win) { $idle = [Math]::Max(1200, [int]($win / 2)) }
    $obj.idleMs = $idle
  }
  # click 模式：只换点一下的台词，不动嘀咕
  if ($obj.bubble -eq $false -and $mode -ne 'click') { $obj.bubble = $true }   # 气泡被关掉就打开
  # 注入的话不该继承原台词的音效：临时清空音效槽，撤回时还原
  if ($null -ne $obj.lineSounds) {
    $obj.lineSounds | Add-Member -NotePropertyName lines -NotePropertyValue @('') -Force
    $obj.lineSounds | Add-Member -NotePropertyName idleLines -NotePropertyValue @('') -Force
  }
  if ($null -ne $obj.lineSoundOn) { $obj.lineSoundOn = $false }

  Save-CharJson $charFile $obj
  Set-Content -Path $LastReply -Value $reply -Encoding UTF8
  if (-not (Test-EditorOpen)) {
    Log '提醒：没检测到「角色自定义」窗口，BUG Clicker 可能不会立刻重读台词——请右键桌宠 → 角色自定义，把那个窗口打开后最小化放着'
  }

  # 校验：能否正常读回
  $check = Read-CharJson $charFile
  if (-not $check.lines -or $check.lines[0] -ne $reply) { throw '写入后校验失败（角色文件可能被程序同时改写）' }
  Log ("已写入桌宠：{0}" -f $reply)
  Touch-Pending
  try {
    $st = [string]((Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json).writtenAt)
    Start-Watchdog $st
  } catch { }
}

# ───────────────────────── 一轮 ─────────────────────────
function Get-PersonaDir { return (Join-Path $Root '提示词') }
function Get-MemoryDir { return (Join-Path $Root 'memories') }

# 给每个角色生成一份可编辑的提示词文件（已存在就不动）
function Ensure-PersonaFiles([string]$dataDir, $cfg) {
  $dir = Get-PersonaDir
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
  $charsDir = Join-Path $dataDir 'characters'
  $ids = @(Get-ChildItem $charsDir -Directory -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -ne 'default' -and (Test-Path (Join-Path $_.FullName 'character.json')) } |
           Select-Object -ExpandProperty Name)
  foreach ($id in $ids) {
    $f = Join-Path $dir ($id + '.txt')
    if (Test-Path $f) { continue }
    $sample = ''
    try {
      $obj = Read-CharJson (Get-CharFile $dataDir $id)
      $sample = (@($obj.lines) | Select-Object -First 4) -join ' / '
    } catch { }
    $tpl = "# 这是「$id」这个角色的提示词。`r`n" +
           "# 只写它的性格、说话方式、口头禅；以 # 开头的行会被忽略。`r`n" +
           "# 改完保存，下一轮就生效。`r`n" +
           "# 它原本的台词（参考语气，可删）：$sample`r`n`r`n" +
           "$($cfg.persona)`r`n"
    [IO.File]::WriteAllText($f, $tpl, (New-Object Text.UTF8Encoding($true)))
  }

  # 全角色共用的任务说明（可改，但改错就拆不出话）
  $ruleFiles = @(
    @{ Name = '_任务说明_普通.txt'; Head = "# 全角色共用的「任务说明」（普通模式）。`r`n# 改错会导致：模型长篇大论、气泡里冒出说明文字、或者干脆不说话。`r`n# 以 # 开头的行会被忽略。想恢复默认就删掉本文件。`r`n`r`n"; Body = $RulePlainDefault },
    @{ Name = '_任务说明_记忆.txt'; Head = "# 全角色共用的「任务说明」（记忆模式）。`r`n# 摘要：/ 回复： 这两行的格式不能删改，否则程序拆不出要说的话。`r`n# 以 # 开头的行会被忽略。想恢复默认就删掉本文件。`r`n`r`n"; Body = $RuleMemoryDefault }
  )
  foreach ($rf in $ruleFiles) {
    $rp = Join-Path $dir $rf.Name
    if (-not (Test-Path $rp)) {
      [IO.File]::WriteAllText($rp, ($rf.Head + $rf.Body + "`r`n"), (New-Object Text.UTF8Encoding($true)))
    }
  }
}

function Get-Persona([string]$charId, $cfg) {
  if (-not $charId) { return [string]$cfg.persona }
  $f = Join-Path (Get-PersonaDir) ($charId + '.txt')
  if (Test-Path $f) {
    try {
      $raw = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
      $keep = @($raw -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' })
      $txt = ($keep -join "`n").Trim()
      if ($txt) { return $txt }
    } catch { }
  }
  return [string]$cfg.persona
}

function Get-MemoryFile([string]$charId) { return (Join-Path (Get-MemoryDir) ($charId + '.jsonl')) }

function Get-MemoryBlock([string]$charId, [int]$turns) {
  if ($turns -le 0 -or -not $charId) { return '' }
  $f = Get-MemoryFile $charId
  if (-not (Test-Path $f)) { return '' }
  $rows = @(Get-Content $f -Encoding UTF8 | Where-Object { $_.Trim() })
  if ($rows.Count -eq 0) { return '' }
  $rows = @($rows | Select-Object -Last $turns)
  $out = @('你们之前聊过（你说过的话）：')
  foreach ($r in $rows) {
    try {
      $o = $r | ConvertFrom-Json
      $line = '- '
      if ($o.scene) { $line += ('[看到] ' + $o.scene + ' ') }
      if ($o.say)   { $line += ('[你说] ' + $o.say) }
      $out += $line
    } catch { }
  }
  if ($out.Count -le 1) { return '' }
  $out += '接着上面的话继续，不要重复已经说过的。'
  return ($out -join "`n")
}

function Add-Memory([string]$charId, [string]$scene, [string]$say, [int]$keep = 40) {
  if (-not $charId -or [string]::IsNullOrWhiteSpace($say)) { return }
  $dir = Get-MemoryDir
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
  $row = ([ordered]@{ t = (Get-Date).ToString('s'); scene = $scene; say = $say } | ConvertTo-Json -Compress)
  $f = Get-MemoryFile $charId
  Add-Content -Path $f -Value $row -Encoding UTF8
  # 只留最近 keep 条，避免越存越多
  if ($keep -gt 0) {
    try {
      $rows = @(Get-Content $f -Encoding UTF8)
      if ($rows.Count -gt $keep) { ($rows | Select-Object -Last $keep) | Set-Content -Path $f -Encoding UTF8 }
    } catch { }
  }
}

function Split-Say([string]$text) {
  $scene = ''; $say = ''
  foreach ($l in (([string]$text) -split "`r?`n")) {
    if ($l -match '^\s*(摘要|scene)\s*[:：]\s*(.*)$') { $scene = $Matches[2].Trim(); continue }
    if ($l -match '^\s*(回复|say)\s*[:：]\s*(.*)$')   { $say   = $Matches[2].Trim(); continue }
  }
  if (-not $say) { $say = [string]$text }
  return [pscustomobject]@{ Scene = $scene; Say = $say }
}

function Get-SystemPrompt([string]$charId, $cfg) {
  $sys = Get-Persona $charId $cfg
  $sys += "`n`n" + (Get-Rule ([bool]$cfg.memoryEnabled))
  if ($cfg.memoryEnabled) {
    $mem = Get-MemoryBlock $charId ([int]$cfg.memoryTurns)
    if ($mem) { $sys += "`n`n" + $mem }
  }
  if ($cfg.extraPrompt) { $sys += "`n`n" + [string]$cfg.extraPrompt }
  return $sys
}

# 默认「任务说明」（普通模式）。实际使用的是 提示词\_任务说明_普通.txt
$RulePlainDefault = @'
你看一眼屏幕截图，然后以角色的身份，对用户说一句话。

通用要求：
1. 只说一句话，一般不超过 40 个字，简短自然，像随口说出来；不要旁白、不要引号。
2. 不要 markdown、不要列表、不要解释你在做什么。
3. 用角色的口吻说话；不要说「作为 AI」「我是助手」这类话。
4. 屏幕上有明显值得说的事，就针对它说一句；没有就随口打趣一句。
5. 不要逐字复述屏幕上的文字，也不要罗列你看到了哪些窗口。
6. 不确定时宁可说一句口头禅，不要编造细节。
7. 你不知道自己的桌宠身份，只知道自己暂时“住”在用户的桌面上。
8. 禁止换行；需要分段时用 // 隔开。

'@

# 默认「任务说明」（记忆模式）。实际使用的是 提示词\_任务说明_记忆.txt
$RuleMemoryDefault = @'
你看一眼屏幕截图，然后以角色的身份回应。

必须严格输出两行，不要有别的内容：
摘要：<只说一句话，一般不超过 40 个字，简短自然，像随口说出来。屏幕上值得注意的内容>
回复：<对用户说的那一句，简短自然，不要引号、不要 markdown>

通用要求：
1. 「摘要：」「回复：」这两个开头不能删改，顺序也不能换。
2. 回复只说一句话，用角色的口吻；不要说「作为 AI」「我是助手」这类话。不要解释、不要列表。
3. 不要逐字复述屏幕上的文字，也不要罗列窗口。
4. 不知道就别说，不要编造细节。
5. 你不知道自己的桌宠身份，只知道自己暂时“住”在用户的桌面上。
6. 禁止在回复里换行；需要分段时用 // 隔开。
7. 不确定时宁可说一句口头禅，不要编造细节。

'@

function Get-Rule([bool]$memory) {
  $name = '_任务说明_普通.txt'
  if ($memory) { $name = '_任务说明_记忆.txt' }
  $f = Join-Path (Get-PersonaDir) $name
  if (Test-Path $f) {
    try {
      $raw = [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
      $keep = @($raw -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' })
      $txt = ($keep -join "`n").Trim()
      if ($txt) { return $txt }
    } catch { }
  }
  if ($memory) { return $script:RuleMemoryDefault }
  return $script:RulePlainDefault
}

function Invoke-Cycle($cfg, [string]$charFile, [string]$charId, [switch]$force) {
  $intervalMinutes = [int]$cfg.skipIdleMinutes
  if (-not $force -and $intervalMinutes -gt 0) {
    $idleMin = [Win32Help]::IdleMs() / 60000.0
    if ($idleMin -ge $intervalMinutes) {
      Log ("键鼠已空闲 {0:N1} 分钟，本轮跳过（省额度）" -f $idleMin)
      return
    }
  }

  $shot = Save-Shot ([int]$cfg.maxWidth)
  $stamp = Get-Date -Format 'HHmmss'
  $shotPath = Join-Path $ShotDir ('shot-{0}.jpg' -f $stamp)
  [IO.File]::WriteAllBytes($shotPath, $shot.Bytes)
  # 只留最近 20 张
  Get-ChildItem $ShotDir -Filter 'shot-*.jpg' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 20 |
    Remove-Item -Force -ErrorAction SilentlyContinue

  $hashFile = Join-Path $Root 'last-screen.hash'
  if ($cfg.skipUnchanged -and (Test-Path $hashFile)) {
    $old = (Get-Content $hashFile -Raw).Trim()
    if ($old -eq $shot.Hash) {
      Log '画面没变，本轮不调用模型'
      return
    }
  }
  Set-Content -Path $hashFile -Value $shot.Hash -Encoding ASCII

  $prompt = '这是现在的屏幕截图。'
  Log ('截图完成，正在问模型（{0} / {1} / 角色 {2}）…' -f $cfg.provider, $cfg.model, $charId)
  $raw = Invoke-Model $shot.Bytes $prompt $cfg $charId
  $parts = Split-Say $raw
  $reply = ConvertFrom-ModelText $parts.Say ([int]$cfg.maxChars)
  if ([string]::IsNullOrWhiteSpace($reply)) { Log '模型没返回内容，跳过'; return }

  Write-ToPet $reply ([string]$cfg.hint) $cfg $charFile
  if ($cfg.memoryEnabled) {
    if ($parts.Scene) { Log ('看到：' + $parts.Scene) } else { Log '这一轮模型没给摘要（只记了它说的话）' }
    Add-Memory $charId $parts.Scene $reply ([int]$cfg.memoryKeep)
  }

  $mins = [double]$cfg.clickRevertMinutes
  if ($mins -lt 1) {
    Log ('已写好。提示语约 {0} 秒后自动撤掉，回答约 {1} 秒后换回原台词（关掉窗口也会撤）。' -f ([int]$cfg.hintIdleMs/1000+4), [Math]::Round($mins*60))
  } else {
    Log ('已写好。提示语约 {0} 秒后自动撤掉，回答约 {1} 分钟后换回原台词（关掉窗口也会撤）。' -f ([int]$cfg.hintIdleMs/1000+4), $mins)
  }
}

# ───────────────────────── 各入口 ─────────────────────────
function Show-SelfTest($cfg) {
  Write-Host '── 体检 ──'
  $dataDir = Find-DataDir ([string]$cfg.dataDir)
  if (-not $dataDir) { Write-Host '✗ 没找到 BUG Clicker 数据目录'; return }
  Write-Host ('✓ 数据目录：{0}' -f $dataDir)
  $charId = Find-CharId $dataDir ([string]$cfg.characterId)
  if (-not $charId) { Write-Host '✗ 没找到角色'; return }
  Write-Host ('✓ 角色：{0}' -f $charId)
  $charFile = Get-CharFile $dataDir $charId
  $obj = Read-CharJson $charFile
  Write-Host ('✓ 读取正常：台词 {0} 条 / 嘀咕 {1} 条 / bubble={2} / idleMs={3}' -f @($obj.lines).Count, @($obj.idleLines).Count, $obj.bubble, $obj.idleMs)

  $shot = Save-Shot ([int]$cfg.maxWidth)
  Write-Host ('✓ 截图正常：{0:N0} KB（缩到 {1} 宽）' -f ($shot.Bytes.Length / 1KB), $cfg.maxWidth)

  $probe = Join-Path $Root 'writetest.json'
  @{ a = @('测试'); b = 1 } | ConvertTo-Json -Depth 5 | Set-Content $probe -Encoding UTF8
  $back = Get-Content $probe -Raw -Encoding UTF8 | ConvertFrom-Json
  if ($back.a[0] -eq '测试') { Write-Host '✓ 中文写读正常' } else { Write-Host '✗ 中文写读异常（编码问题）' }
  Remove-Item $probe -Force -ErrorAction SilentlyContinue

  try { Ensure-PersonaFiles $dataDir $cfg } catch { }
  Write-Host ('✓ 提示词文件：{0}' -f (Join-Path (Get-PersonaDir) ($charId + '.txt')))
  $memState = '关'
  if ($cfg.memoryEnabled) { $memState = '开' }
  Write-Host ('· 上下文记忆：{0}（最多回忆 {1} 轮，本地最多存 {2} 条）' -f $memState, $cfg.memoryTurns, $cfg.memoryKeep)
  $nlog = Clear-OldLogs ([int]$cfg.logKeepDays)
  if ($nlog -gt 0) { Write-Host ('· 已清理旧日志 {0} 个' -f $nlog) }
  $cands = @(Get-OnScreenCharIds $dataDir)
  $tm = '固定'
  if ([string]$cfg.targetMode -eq 'random' -and (@($cfg.aiCharacters | Where-Object { $_ })).Count -gt 1) { $tm = '随机' }
  if ([string]$cfg.targetMode -eq 'random' -and $allowed.Count -gt 1) { $tm = '随机' }
  $allowed = @($cfg.aiCharacters | Where-Object { $_ })
  if ($allowed.Count -eq 0) { $allowed = @($charId) }
  Write-Host ('· 参与 AI 的角色：{0}' -f ($allowed -join '、'))
  Write-Host ('· 多角色：{0}（桌面上的角色 {1} 只：{2}）' -f $tm, $cands.Count, ($cands -join '、'))

  if ([string]::IsNullOrWhiteSpace([string]$cfg.apiKey)) { Write-Host '· API Key 还是空的（跑 设置.bat）' }
  else { Write-Host ('✓ API Key 已填：{0}…{1}' -f $cfg.apiKey.Substring(0, [Math]::Min(6, $cfg.apiKey.Length)), $cfg.apiKey.Substring([Math]::Max(0, $cfg.apiKey.Length - 4))) }
  Write-Host ('· 模式：{0} / 间隔 {1} 秒 / 模型 {2}' -f $cfg.mode, $cfg.intervalSeconds, $cfg.model)
}

function Show-Wizard {

$cfg = Load-Config
  Write-Host ''
  Write-Host '════ 基于BUG Clicker桌宠的AImod · 首次设置 ════'
  Write-Host ''

  $dataDir = Find-DataDir ([string]$cfg.dataDir)
  if ($dataDir) { Write-Host ('已找到桌宠数据目录：{0}' -f $dataDir) }
  else {
    Write-Host '没自动找到桌宠数据目录（形如 …\BUG Clicker 데이터）。'
    $dataDir = Read-Host '把那个文件夹的路径粘进来'
  }
  $cfg.dataDir = $dataDir
  $charsDir = Join-Path $dataDir 'characters'
  $chars = @(Get-ChildItem $charsDir -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'default' -and (Test-Path (Join-Path $_.FullName 'character.json')) } |
             Select-Object -ExpandProperty Name)
  if ($chars.Count -gt 0) {
    Write-Host '文件夹里有这些角色：'
    for ($i = 0; $i -lt $chars.Count; $i++) { Write-Host ('  {0}) {1}' -f ($i + 1), $chars[$i]) }
    $pick = Read-Host '用第几个？（回车 = 1）'
    if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $chars.Count) { $charId = $chars[[int]$pick - 1] }
    else { $charId = $chars[0] }
  }
  $cfg.characterId = $charId
  Write-Host ''
  Write-Host '还要让别的角色也参与吗？没选中的角色完全不参与：不看屏幕、不说话，保持原样。'
  $more = Read-Host '序号（可多选，例如 1,3；回车 = 只让刚才那个）'
  $ai = @($charId)
  if ($more -match '\d' -and $chars -and $chars.Count -gt 0) {
    foreach ($seg in ($more -split '[,，\s]+')) {
      if ($seg -match '^\d+$' -and [int]$seg -ge 1 -and [int]$seg -le $chars.Count) { $ai += [string]$chars[[int]$seg - 1] }
    }
  }
  $ai = @($ai | Select-Object -Unique)
  $cfg.aiCharacters = $ai
  $cfg.targetMode = 'fixed'
  if ($ai.Count -gt 1) { $cfg.targetMode = 'random' }
  Write-Host ('参与 AI 的角色：{0}' -f ($ai -join '、'))
  Ensure-PersonaFiles $dataDir $cfg
  Write-Host ('角色提示词文件：{0}' -f (Join-Path (Get-PersonaDir) ($charId + '.txt')))
  Write-Host '  （想改它的语气就编辑这个 txt；只影响这一个角色，其它角色各自一份）'

  Write-Host ''
  Write-Host '协议：1) OpenAI 协议兼容（OpenAI / DeepSeek / 智谱 / 通义 / Moonshot / 各类中转站等）'
  Write-Host '      2) Anthropic 协议兼容（Claude / 其他兼容此协议的提供商）'
  Write-Host '      3) 本地模型（Ollama / LM Studio / vLLM等；需要具有OCR的模型）'
  $p = Read-Host '选 1 / 2 / 3（回车 = 1）'
  if ($p -eq '3') {
    $cfg.provider = 'local'
    $cfg.baseUrl = 'http://127.0.0.1:11434/v1'
    Write-Host '提示：Ollama 默认 http://127.0.0.1:11434/v1，LM Studio 默认 http://127.0.0.1:1234/v1。'
    Write-Host '      本地模型也必须有OCR功能（vision），否则截图发过去无法识别。'
  } elseif ($p -eq '2') {
    $cfg.provider = 'anthropic'
    $cfg.baseUrl = 'https://api.anthropic.com'
    if ($cfg.model -notlike 'claude*') { $cfg.model = 'claude-3-5-haiku-latest' }
  } else {
    $cfg.provider = 'openai'
    $cfg.baseUrl = 'https://api.openai.com/v1'
    if ([string]::IsNullOrWhiteSpace([string]$cfg.model)) { $cfg.model = 'gpt-4o-mini' }
  }
  $b = Read-Host ('接口地址（回车 = {0}）' -f $cfg.baseUrl)
  if (-not [string]::IsNullOrWhiteSpace($b)) { $cfg.baseUrl = $b.Trim() }
  $m = Read-Host ('模型id（回车 = {0}）' -f $cfg.model)
  if (-not [string]::IsNullOrWhiteSpace($m)) { $cfg.model = $m.Trim() }
  $keyLabel = 'API Key（粘贴后回车）'
  if ($cfg.provider -eq 'local') { $keyLabel = 'API Key（本地模型一般可留空，直接回车）' }
  $k = Read-Host $keyLabel
  if (-not [string]::IsNullOrWhiteSpace($k)) { $cfg.apiKey = $k.Trim() }

  Write-Host ''
  Write-Host '说话方式：1) 先冒一句提示，点一下才说全文（推荐）'
  Write-Host '          2) 自动把全文嘀咕出来'
  $md = Read-Host '选 1 或 2（回车 = 1）'
  $cfg.mode = 'hint'; if ($md -eq '2') { $cfg.mode = 'auto' }

  Write-Host ''
  Write-Host '上下文记忆：1) 不要（省token，推荐）  2) 要（记得最近几轮，每次多花一点上下文）'
  $mm = Read-Host '选 1 或 2（回车 = 1）'
  $cfg.memoryEnabled = ($mm -eq '2')

  $iv = Read-Host ('每隔多少分钟看一次屏幕？（回车 = {0}）' -f [int]([int]$cfg.intervalSeconds / 60))
  if ($iv -match '^\d+$' -and [int]$iv -gt 0) { $cfg.intervalSeconds = [int]$iv * 60 }

  Save-Config $cfg
  Write-Host ''
  Write-Host '✓ 设置已保存到 config.json'
  $t = Read-Host '现在测一下模型能不能用？(Y/n)'
  if ($t -ne 'n') { Show-ApiProbe $cfg }
  Write-Host ''
  if (-not $NoPause) { Read-Host '回车关闭' }
}

function Show-ApiProbe($cfg) {
  Write-Host ('→ 目标：{0}    模型：{1}' -f $cfg.baseUrl, $cfg.model)
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    $r = Invoke-Model $null '只回复四个字：连接成功' $cfg
    $sw.Stop()
    $http = $script:LastHttp
    if ([string]::IsNullOrWhiteSpace($r)) {
      Write-Host ('△ 连接成功（HTTP {0}，{1} ms），但没拿到结果。' -f $http.Status, $http.Ms)
      $raw = [string]$http.Raw
      if ($raw.Length -gt 300) { $raw = $raw.Substring(0, 300) + '…' }
      Write-Host ('  原始返回：{0}' -f $raw)
      Write-Host '  → 常见原因：推理模型只回 reasoning_content、max_tokens 太小被截断、或这个供应商返回结构不一样。'
    } else {
      Write-Host ('✓ 通了：HTTP {0}，延迟 {1} ms' -f $http.Status, $http.Ms)
      Write-Host ('  模型回复：{0}' -f $r)
    }
  } catch {
    $sw.Stop()
    $m = $_.Exception.Message
    Write-Host ('✗ 失败（{0} ms）' -f $sw.ElapsedMilliseconds)
    Write-Host ('  {0}' -f $m)
    if ($m -match 'timed out|超时|timeout') { Write-Host '  → 超时：网络慢或地址不通；可把 config.json 的 timeoutSec 调大，本地小模型建议 120 以上。' }
    elseif ($m -match 'connect|连接|remote server|No such host|resolve|拒绝') { Write-Host '  → 连接失败：地址写错 / 代理没开 / 本地模型服务没启动。' }
    elseif ($m -match '401|403|Unauthorized|invalid_api_key') { Write-Host '  → Key 不对或没权限。' }
    elseif ($m -match '404') { Write-Host '  → 地址或模型名不对（404）。OpenAI 协议的地址通常要带 /v1。' }
    elseif ($m -match '429|quota|balance|insufficient') { Write-Host '  → 额度不够或被限频。' }
    elseif ($m -match '400') { Write-Host '  → 请求被拒（400）：很可能这个模型不支持图片输入。' }
  }
}

# —— 主流程 ——
if ($Pack) {
  # 只用数字命名：本机时区的 年月日-时分秒
  $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
  $dst = Join-Path (Join-Path $Root '分享版') $stamp
  $n = 2
  while (Test-Path $dst) {
    $dst = Join-Path (Join-Path $Root '分享版') ($stamp + '-' + $n)
    $n++
  }
  New-Item -ItemType Directory -Path $dst -Force | Out-Null
  foreach ($f in @('bugc-ai.ps1','说明.txt')) {
    $src = Join-Path $Root $f
    if (Test-Path $src) { Copy-Item $src (Join-Path $dst $f) }
  }
  # 所有 .bat 一起带上（打包脚本本身除外）
  Get-ChildItem $Root -Filter '*.bat' -File | Where-Object { $_.Name -ne '打包分享版.bat' } |
    ForEach-Object { Copy-Item $_.FullName (Join-Path $dst $_.Name) }
  $pd = Join-Path $dst '提示词'
  if (-not (Test-Path $pd)) { New-Item -ItemType Directory -Path $pd | Out-Null }
  foreach ($f in @('_任务说明_普通.txt','_任务说明_记忆.txt')) {
    $src = Join-Path (Join-Path $Root '提示词') $f
    if (Test-Path $src) { Copy-Item $src (Join-Path $pd $f) }
  }
  $fresh = New-DefaultConfig
  $fresh['apiKey'] = ''
  $fresh['dataDir'] = ''
  $fresh['characterId'] = ''
  ($fresh | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $dst 'config.json') -Encoding UTF8
  Write-Host ('分享版已生成：{0}' -f $dst)
  Write-Host '  把整个文件夹发给对方即可。里面没有 Key、日志、截图、记忆、角色提示词。'
  Write-Host '  对方首次运行 设置.bat 会自动找桌宠目录，并给每个角色生成提示词文件。'
  return
}

$cfg = Load-Config

if ($Setup)    { Show-Wizard; return }
if ($SelfTest) { Show-SelfTest $cfg; return }

$dataDir = Find-DataDir ([string]$cfg.dataDir)
if (-not $dataDir) { Write-Host '✗ 找不到 BUG Clicker 数据目录，请先跑 设置.bat'; if (-not $NoPause) { Read-Host '回车关闭' }; return }
$charId = Find-CharId $dataDir ([string]$cfg.characterId)
if (-not $charId) { Write-Host '✗ 找不到角色，请先跑 设置.bat'; if (-not $NoPause) { Read-Host '回车关闭' }; return }
$charFile = Get-CharFile $dataDir $charId
if ([string]::IsNullOrWhiteSpace([string]$cfg.characterId)) { $cfg.characterId = $charId; Save-Config $cfg }  # 固定角色，不随窗口顺序变
if (-not $cfg.dataDir) { Log ('自动找到桌宠数据目录：' + $dataDir + '（不写进配置，换台电脑也能用）') }
try { Ensure-PersonaFiles $dataDir $cfg } catch { }   # 给每个角色补齐提示词文件

if ($Restore) {
  $done = Restore-Partial $charFile -Full
  if ($done) { Write-Host ('✓ 已还原「{0}」原本的台词' -f $charId) } else { Write-Host '没有待还原的内容（可能本来就是原台词）' }
  if (-not $NoPause) { Read-Host '回车关闭' }; return
}

if ($WatchTimer) {
  # 后台计时器：1) 到点撤（兜底）  2) 启动它的窗口一关就立刻撤
  $idleDelay = [int]$cfg.hintIdleMs + 4000
  if ([int]$cfg.hintWindowSec -gt 0 -and $idleDelay -gt ([int]$cfg.hintWindowSec * 1000)) { $idleDelay = [int]$cfg.hintWindowSec * 1000 }
  if ($idleDelay -lt 6000) { $idleDelay = 6000 }
  $fullDelay = [int]$cfg.clickRevertMinutes * 60000
  if ($fullDelay -lt 30000) { $fullDelay = 30000 }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $idleDone = $false
  while ($true) {
    Start-Sleep -Milliseconds 1000
    $same = $false
    try { $same = ([string]((Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json).writtenAt) -eq $WatchTimer) } catch { }
    if (-not $same) { return }   # 已被新一轮覆盖，或已经还原过

    $parentGone = $false
    if ($WatchParent -gt 0) {
      $parentGone = -not [bool](Get-Process -Id $WatchParent -ErrorAction SilentlyContinue)
    }

    if (-not $idleDone -and $sw.ElapsedMilliseconds -ge $idleDelay) {
      try { Restore-Partial $charFile | Out-Null } catch { }
      $idleDone = $true
    }
    if ($parentGone -or $sw.ElapsedMilliseconds -ge $fullDelay) {
      try { Restore-Partial $charFile -Full | Out-Null } catch { }
      return
    }
  }
}

if ($ShowMemory) {
  $f = Get-MemoryFile $charId
  if (-not (Test-Path $f)) {
    Write-Host ('「{0}」还没有记忆。' -f $charId)
  } else {
    $rows = @(Get-Content $f -Encoding UTF8 | Where-Object { $_.Trim() })
    Write-Host ('「{0}」的记忆：{1} 条，{2:N1} KB' -f $charId, $rows.Count, ((Get-Item $f).Length / 1KB))
    Write-Host ('文件：{0}' -f $f)
    $show = [Math]::Max(1, [int]$cfg.memoryTurns)
    Write-Host ('--- 最近 {0} 条 ---' -f $show)
    foreach ($r in (@($rows | Select-Object -Last $show))) {
      try {
        $o = $r | ConvertFrom-Json
        $s = '[看到] ' + $o.scene
        if (-not $o.scene) { $s = '[看到] （这轮模型没给摘要）' }
        Write-Host ($o.t + '  ' + $s)
        Write-Host ('          [你说] ' + $o.say)
      } catch { }
    }
  }
  if (-not $NoPause) { Read-Host '回车关闭' }
  return
}

if ($TestApi) {
  Show-ApiProbe $cfg
  if (-not $NoPause) { Read-Host '回车关闭' }; return
}

if ($Say) {
  Write-ToPet $Say ([string]$cfg.hint) $cfg $charFile 'click'
  Start-Sleep -Milliseconds 1200
  Write-Host '✓ 已送进桌宠（只放在“点一下”里）。等 1 秒再点它。'
  return
}

if ($DryRun) {
  $reply = '这是一次试运行，看到我就说明通道是通的'
  Write-ToPet $reply ([string]$cfg.hint) $cfg $charFile
  Write-Host ('✓ DryRun 写入完成，观察桌宠 {0} 秒…' -f $cfg.hintWindowSec)
  Start-Sleep -Seconds ([int]$cfg.hintWindowSec)
  Restore-Partial $charFile | Out-Null
  Write-Host '✓ 已撤掉提示语（回答仍留在“点一下”里，跑 还原台词.bat 可全部还原）'
  return
}

if ($Once) {
  # 超过保留时间就先把旧回答换回原台词
  if ((Test-Path $StatePath) -and [int]$cfg.keepReplyMinutes -gt 0) {
    $snap = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $age = (New-TimeSpan -Start ([datetime]$snap.writtenAt) -End (Get-Date)).TotalMinutes
    if ($age -gt [int]$cfg.keepReplyMinutes) { Restore-Partial $charFile -Full | Out-Null; Log '旧回答已超时，先还原原台词' }
  }
  $tgt = Pick-Target $cfg $dataDir $charId $charFile
  try { Invoke-Cycle $cfg $tgt[1] $tgt[0] -force }
  catch {
    $m = $_.Exception.Message
    Log ('本次失败：' + $m)
    Write-Host ('✗ 失败：{0}' -f $m)
    if ($m -match 'connect|连接|超时|timed out|remote server') { Write-Host '  → 网络不通。国内直连 OpenAI 通常不行：换中转/镜像地址，或先把代理软件的“系统代理”打开。' }
    elseif ($m -match '401|403|Unauthorized|invalid|quota') { Write-Host '  → Key / 接口地址错误，或额度用完了。' }
  }
  return
}

if ($Loop) {
  $Host.UI.RawUI.WindowTitle = '桌宠mod运行中（关掉这个窗口就停）'
  $iv = $IntervalSeconds
  if ($iv -le 0) { $iv = [int]$cfg.intervalSeconds }
  if ($iv -le 0) { $iv = 300 }
  $n = Clear-OldLogs ([int]$cfg.logKeepDays)
  if ($n -gt 0) { Log ('已清理 ' + $n + ' 个旧日志') }
  if ([string]$cfg.targetMode -eq 'random') { Log ('多角色模式：每轮从桌面上的角色里随机挑一只（共 ' + (@(Get-OnScreenCharIds $dataDir)).Count + ' 只）') }
  Log ('开始运行：每 {0} 秒看一次屏幕，模式 {2}。关掉本窗口即停止。' -f $iv, $charId, $cfg.mode)
  while ($true) {
    if ((Test-Path $StatePath) -and [int]$cfg.keepReplyMinutes -gt 0) {
      try {
        $snap = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $age = (New-TimeSpan -Start ([datetime]$snap.writtenAt) -End (Get-Date)).TotalMinutes
        if ($age -gt [int]$cfg.keepReplyMinutes) { Restore-Partial $charFile -Full | Out-Null; Log '旧回答已超时，先还原原台词' }
      } catch { }
    }
    $tgt = Pick-Target $cfg $dataDir $charId $charFile
    try { Invoke-Cycle $cfg $tgt[1] $tgt[0] } catch { Log ('本轮出错：' + $_.Exception.Message) }
    Start-Sleep -Seconds $iv
  }
}

Write-Host '没有指定要做什么。双击 启动.bat / 现在问一次.bat / 设置.bat。'
if (-not $NoPause) { Read-Host '回车关闭' }
