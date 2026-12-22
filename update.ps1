param([switch]$Force)

# 博厚访问看板 · 51LA 数据自动更新
# 计划任务每天 09:00 调用一次；也可双击「手动更新.cmd」立即跑一次
$ErrorActionPreference = 'Stop'

$root         = Split-Path -Parent $MyInvocation.MyCommand.Path
$settingsPath = Join-Path $root 'settings.json'
$dataPath     = Join-Path $root 'data.js'
$logPath      = Join-Path $root 'log.txt'
$api          = 'https://v6-open.51.la/open/visitor/detail/list'

function Write-Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

function Get-Sign($ak, $sk, $nonce, $ts) {
    $raw = "accessKey=$ak&nonce=$nonce&secretKey=$sk&timestamp=$ts"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($raw))
    } finally {
        $sha.Dispose()
    }
    return ((($bytes | ForEach-Object { $_.ToString('x2') }) -join '')).ToUpper()
}

function New-Nonce {
    $chars = 'abcdefghijklmnopqrstuvwxyz0123456789'.ToCharArray()
    return (-join (1..4 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] }))
}

function Invoke-DetailPage($day, $page, $size) {
    $nonce = New-Nonce
    $ts    = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString()
    $sign  = Get-Sign $ak $sk $nonce $ts
    $payload = @{
        maskId    = $mask
        day       = $day
        page      = $page
        size      = $size
        accessKey = $ak
        nonce     = $nonce
        timestamp = $ts
        sign      = $sign
    }
    $json = $payload | ConvertTo-Json -Compress
    $body = [System.Text.Encoding]::UTF8.GetBytes($json)

    # Windows PowerShell 5.1 会把没有 charset 的响应按本地编码解码，中文会变乱码，
    # 这里统一取出原始字节再按 UTF-8 解析。
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        return Invoke-RestMethod -Uri $api -Method Post -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 45
    }
    $raw = Invoke-WebRequest -Uri $api -Method Post -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 45 -UseBasicParsing
    $text = [System.Text.Encoding]::UTF8.GetString($raw.RawContentStream.ToArray())
    return ($text | ConvertFrom-Json)
}

# ---------- 读配置 ----------
if (-not (Test-Path -LiteralPath $settingsPath)) { throw 'settings.json 缺失' }
$cfg  = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
$ak   = $cfg.accessKey
$sk   = $cfg.secretKey
$mask = $cfg.maskId

# ---------- 读已有数据 ----------
$existing    = @()
$pulledDays  = @{}
$lastUpdated = $null
if (Test-Path -LiteralPath $dataPath) {
    $text = Get-Content -LiteralPath $dataPath -Raw -Encoding UTF8
    $m = [regex]::Match($text, '(?s)window\.__VISIT_DATA__\s*=\s*(\{.*?\});\s*$')
    if ($m.Success) {
        try {
            $prev = $m.Groups[1].Value | ConvertFrom-Json
            $existing = @($prev.rows)
            if ($prev.pulledDays) { foreach ($d in $prev.pulledDays) { $pulledDays[[string]$d] = $true } }
            if ($prev.updatedAt) { $lastUpdated = [datetime]::Parse($prev.updatedAt) }
        } catch {
            Write-Log "旧数据解析失败，将重建：$($_.Exception.Message)"
        }
    }
}

# ---------- 当天只跑一次，避免白白消耗接口额度 ----------
if (-not $Force -and $lastUpdated -and $lastUpdated.Date -eq (Get-Date).Date) {
    $msg = "今天 $(($lastUpdated).ToString('HH:mm')) 已更新过，本次跳过。需要强制刷新请运行「手动强制更新.cmd」。"
    Write-Log $msg
    Write-Output $msg
    return
}

# ---------- 决定要拉的日期 ----------
$today    = Get-Date
$todayStr = $today.ToString('yyyy-MM-dd')
$yStr     = $today.AddDays(-1).ToString('yyyy-MM-dd')

$targets = New-Object System.Collections.ArrayList
[void]$targets.Add($todayStr)
[void]$targets.Add($yStr)

# 最近 15 天里还没成功拉过的，最多补 2 天
$fillCount = 0
for ($i = 2; $i -le 14 -and $fillCount -lt 2; $i++) {
    $d = $today.AddDays(-$i).ToString('yyyy-MM-dd')
    if (-not $pulledDays.ContainsKey($d)) {
        [void]$targets.Add($d)
        $fillCount++
    }
}

# ---------- 拉取 ----------
$newRows  = New-Object System.Collections.ArrayList
$calls    = 0
$errors   = 0
$maxPages = [int]$cfg.maxPagesPerDay
if ($maxPages -le 0) { $maxPages = 5 }

foreach ($day in $targets) {
    $page      = 1
    $pageCount = 1
    $dayOk     = $true

    do {
        $resp = $null
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                $resp = Invoke-DetailPage $day $page 100
                $calls++
                break
            } catch {
                $calls++
                if ($attempt -lt 4) {
                    Start-Sleep -Seconds (3 * $attempt)
                    continue
                }
                Write-Log "拉取 $day 第 $page 页失败（重试4次）：$($_.Exception.Message)"
                $errors++
                $dayOk = $false
                break
            }
        }

        if (-not $resp) { break }

        if ($resp.code -ne '0000') {
            Write-Log "接口返回异常 $day：$($resp.code) $($resp.message)"
            $errors++
            $dayOk = $false
            break
        }

        if ($resp.pages) { $pageCount = [int]$resp.pages }

        foreach ($r in $resp.data) { [void]$newRows.Add($r) }

        $page++
    } while ($page -le [Math]::Min($pageCount, $maxPages))

    if ($dayOk -and $resp) { $pulledDays[$day] = $true }
}

# ---------- 合并（新数据覆盖旧记录，拿到最新停留时长）/ 裁剪 / 落盘 ----------
$allMap = @{}
$order  = New-Object System.Collections.ArrayList

foreach ($r in $existing) {
    $k = [string]$r.uuid + '|' + [string]$r.dateTime
    if (-not $allMap.ContainsKey($k)) { [void]$order.Add($k) }
    $allMap[$k] = $r
}
foreach ($r in $newRows) {
    $k = [string]$r.uuid + '|' + [string]$r.dateTime
    if (-not $allMap.ContainsKey($k)) { [void]$order.Add($k) }
    $allMap[$k] = $r
}

$cut = $today.AddDays(-[int]$cfg.keepDays).ToString('yyyy-MM-dd')
$all = foreach ($k in $order) {
    $r = $allMap[$k]
    if ($r -and $r.dateTime -and ($r.dateTime -ge $cut)) { $r }
}
$all = @($all | Sort-Object dateTime -Descending)

$out = [ordered]@{
    updatedAt  = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    source     = '51LA OpenAPI'
    site       = $cfg.site
    total      = $all.Count
    pulledDays = @($pulledDays.Keys | Sort-Object -Descending)
    rows       = $all
}

$json = $out | ConvertTo-Json -Depth 6 -Compress
# 兜底：把非 ASCII 字符转成 \uXXXX，规避不同 PowerShell 版本的编码差异
$json = [regex]::Replace($json, '[^\u0000-\u007F]', { param($m) ('\u{0:x4}' -f [int][char]$m.Value[0]) })
$content = 'window.__VISIT_DATA__ = ' + $json + ';'
[System.IO.File]::WriteAllText($dataPath, $content, (New-Object System.Text.UTF8Encoding($false)))

$summary = "拉取 $($targets.Count) 天 / 调用 $calls 次 / 本次收到 $($newRows.Count) 条 / 累计 $($all.Count) 条" + $(if ($errors) { " / 失败 $errors 次" } else { "" })
Write-Log $summary
Write-Output $summary
