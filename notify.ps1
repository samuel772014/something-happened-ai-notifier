# Claude session 通知小視窗：列出 session、分類、待處理問題，狀態改變時提醒、跳轉
# -Dump：不開視窗，只印出目前清單（除錯用）
param([switch]$Dump)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object Text.UTF8Encoding($false)
$sessionDir = Join-Path $env:USERPROFILE '.claude\sessions'
$projectDir = Join-Path $env:USERPROFILE '.claude\projects'
$script:transcripts = @{}
$script:questions = @{}
$script:groupOf = @{}
$script:configStamp = $null

# 已看過的完成時間，存檔讓視窗重啟後未讀標記不會遺失
$seenFile = Join-Path $PSScriptRoot 'seen.json'
$script:seen = @{}
$epochNow = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
# 沒看過紀錄的 session：30 分鐘內完成的算未讀
$script:baseline = $epochNow - 30 * 60 * 1000
if (Test-Path $seenFile) {
    try {
        $saved = [IO.File]::ReadAllText($seenFile, $utf8) | ConvertFrom-Json
        foreach ($p in $saved.PSObject.Properties) { $script:seen[$p.Name] = [long]$p.Value }
    }
    catch { }
}

# 側欄分類存在桌面版設定檔
function Update-Groups {
    $file = @(Get-ChildItem "$env:LOCALAPPDATA\Claude-Data\*\claude_desktop_config.json", "$env:APPDATA\Claude\claude_desktop_config.json" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending) | Select-Object -First 1
    if (-not $file -or $file.LastWriteTime -eq $script:configStamp) { return }
    try {
        $scopes = ([IO.File]::ReadAllText($file.FullName, $utf8) | ConvertFrom-Json).preferences.epitaxyPrefs.'dframe-group-scopes'
        $map = @{}
        foreach ($scope in $scopes.PSObject.Properties.Value) {
            $names = @{}
            foreach ($g in $scope.groups) { $names[$g.id] = $g.name }
            foreach ($a in $scope.assignments.PSObject.Properties) {
                if ($names.ContainsKey($a.Value)) { $map[($a.Name -replace '^code:', '')] = $names[$a.Value] }
            }
        }
        $script:groupOf = $map
        $script:configStamp = $file.LastWriteTime
    }
    catch { }
}

# 從對話紀錄最後一則回覆找待處理事項。kind：ask=在問你、todo=請你做事、last=只是最後一句
function Get-PendingQuestion($id) {
    $none = @{ kind = 'last'; text = '' }
    $path = $script:transcripts[$id]
    if (-not $path) {
        $path = (Get-ChildItem "$projectDir\*\$id.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
        if (-not $path) { return $none }
        $script:transcripts[$id] = $path
    }
    $stamp = [IO.File]::GetLastWriteTimeUtc($path).Ticks
    $hit = $script:questions[$id]
    if ($hit -and $hit.stamp -eq $stamp) { return $hit.result }

    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        [void]$fs.Seek([Math]::Max(0, $fs.Length - 400KB), 'Begin')
        $lines = (New-Object IO.StreamReader($fs, $utf8)).ReadToEnd() -split "`n"
    }
    finally { $fs.Close() }

    $result = $none
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i] -notmatch '"type":"assistant"') { continue }
        try { $entry = $lines[$i] | ConvertFrom-Json } catch { continue }
        if ($entry.type -ne 'assistant' -or $entry.isSidechain) { continue }
        $ask = @($entry.message.content | Where-Object { $_.type -eq 'tool_use' -and $_.name -eq 'AskUserQuestion' })
        if ($ask.Count) { $result = @{ kind = 'ask'; text = [string]@($ask[0].input.questions)[0].question }; break }
        $body = @($entry.message.content | Where-Object type -eq 'text' | ForEach-Object text) -join "`n"
        if (-not $body.Trim()) { continue }
        # 只看結尾幾行：先找問句，再找請你做事的句子
        $all = @($body -split "`n" | ForEach-Object Trim | Where-Object { $_ -and $_ -notmatch '^```' })
        $tail = @($all | Select-Object -Last 5)
        $ask = $tail | Where-Object { $_ -match '[?？]\s*[\)）」』\*_]*$' } | Select-Object -Last 1
        $todo = $tail | Where-Object { $_ -match '請你|請用|請實測|請試|請在|請先|請確認|告訴我|跟我說|要我|需要你' -and $_ -notmatch '沒有待處理' } | Select-Object -Last 1
        $result = if ($ask) { @{ kind = 'ask'; text = [string]$ask } }
        elseif ($todo) { @{ kind = 'todo'; text = [string]$todo } }
        else { @{ kind = 'last'; text = [string]$all[-1] } }
        break
    }
    # 去掉 markdown 記號與連結網址
    $result.text = $result.text -replace '\[([^\]]+)\]\([^)]+\)', '$1' -replace '\*\*|`', '' -replace '^[-#>\s]+', ''
    $script:questions[$id] = @{ stamp = $stamp; result = $result }
    $result
}

$script:hostIds = @{}
# 終端機啟動的 session 沒有 hostSessionId，從桌面版紀錄用 cliSessionId 反查
function Find-HostId($cliId) {
    if ($script:hostIds.ContainsKey($cliId)) { return $script:hostIds[$cliId] }
    $hit = Get-ChildItem "$env:LOCALAPPDATA\Claude-Data\*\claude-code-sessions\*\*\local_*.json", "$env:APPDATA\Claude\claude-code-sessions\*\*\local_*.json" -ErrorAction SilentlyContinue |
        Select-String -SimpleMatch -List "`"cliSessionId`":`"$cliId`"" | Select-Object -First 1
    $hostId = if ($hit) { [IO.Path]::GetFileNameWithoutExtension($hit.Path) } else { '' }
    $script:hostIds[$cliId] = $hostId
    $hostId
}

function Get-Rows {
    Update-Groups
    $rows = @(foreach ($f in Get-ChildItem $sessionDir -Filter *.json -ErrorAction SilentlyContinue) {
            try { $s = [IO.File]::ReadAllText($f.FullName, $utf8) | ConvertFrom-Json } catch { continue }
            if ($s.kind -ne 'interactive' -or -not (Get-Process -Id $s.pid -ErrorAction SilentlyContinue)) { continue }
            $hostId = [string]$s.hostSessionId
            if (-not $hostId) { $hostId = Find-HostId $s.sessionId }
            # 對不到桌面版的仍要列出和通知，只是無法跳轉
            if (-not $hostId) { $hostId = [string]$s.sessionId }
            $pending = if ($s.status -ne 'busy') { try { Get-PendingQuestion $s.sessionId } catch { } }
            $state, $rank = if ($s.status -eq 'waiting') { '● 需要你', 0 }
            elseif ($s.status -eq 'busy') { '執行中', 3 }
            elseif ($pending.kind -eq 'ask') { '● 待回覆', 1 }
            elseif ($pending.kind -eq 'todo') { '● 待處理', 2 }
            else { '閒置', 4 }
            $question = [string]$pending.text
            if ($s.status -eq 'waiting' -and $pending.kind -ne 'ask') { $question = '等待核准或操作' }
            $stamp = [long]$s.statusUpdatedAt
            $since = if ($script:seen.ContainsKey($hostId)) { $script:seen[$hostId] } else { $script:baseline }
            $unread = $s.status -eq 'idle' -and $stamp -gt $since
            if ($unread) {
                if ($rank -eq 4) { $state, $rank = '★ 完成', 1 }
                else { $state = $state -replace '●', '★' }
            }
            [pscustomobject]@{
                Id = $s.sessionId; HostId = $hostId; Status = [string]$s.status
                Name = $(if ($s.hostSessionId) { [string]$s.name } else { "$($s.name)（終端機）" })
                State = $state; Rank = $rank; Group = [string]$script:groupOf[$hostId]; Question = $question
                Stamp = $stamp; Unread = $unread
            }
        })
    @($rows | Sort-Object Rank, Group, Name)
}

if ($Dump) {
    [Console]::OutputEncoding = $utf8
    Get-Rows | ForEach-Object { "$($_.State) | $($_.Name) | $($_.Group) | $($_.Question)" }
    exit 0
}

$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\ClaudeNotifyWindow', [ref]$created)
if (-not $created) { exit 0 }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public struct RECT { public int Left, Top, Right, Bottom; }
public static class Win32 {
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool FlashWindow(IntPtr h, bool invert);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int cmd);
    [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int value, int size);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] public static extern int SetWindowTheme(IntPtr h, string app, string id);
    [DllImport("uxtheme.dll", EntryPoint = "#135")] public static extern int SetPreferredAppMode(int mode);
    [DllImport("uxtheme.dll", EntryPoint = "#133")] public static extern bool AllowDarkModeForWindow(IntPtr h, bool allow);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int index, int value);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
}
'@
[void][Win32]::SetProcessDPIAware()
[Windows.Forms.Application]::EnableVisualStyles()
# 讓捲軸跟著深色（2 = 強制深色）
try { [void][Win32]::SetPreferredAppMode(2) } catch { }

# 配色比照 Claude 桌面版深色主題
function Get-Color($r, $g, $b) { [Drawing.Color]::FromArgb($r, $g, $b) }
$bg = Get-Color 26 26 26
$panelBg = Get-Color 36 36 36
$selectBg = Get-Color 44 44 44
$fg = Get-Color 230 230 230
$muted = Get-Color 138 138 138
$accent = Get-Color 217 119 87
$dotAsk = Get-Color 224 165 38
$dotDone = Get-Color 59 130 246
$form = New-Object Windows.Forms.Form
$form.Text = '出事了阿伯!  AI通知工具'
$form.KeyPreview = $true
$form.FormBorderStyle = 'Sizable'
$form.ShowIcon = $false
$form.MaximizeBox = $false
$form.MinimizeBox = $false
$form.StartPosition = 'Manual'
$form.TopMost = $true
$form.BackColor = $bg
$form.ForeColor = $fg
$form.Font = New-Object Drawing.Font('Microsoft JhengHei UI', 9.5)
$form.AutoScaleMode = 'None'
$screen = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$g = $form.CreateGraphics(); $scale = $g.DpiX / 96; $g.Dispose()
$form.Size = New-Object Drawing.Size([Math]::Min([int](440 * $scale), $screen.Width), [Math]::Min([int](480 * $scale), $screen.Height))
$smallFont = New-Object Drawing.Font('Microsoft JhengHei UI', 8.5)
$boldFont = New-Object Drawing.Font($form.Font, [Drawing.FontStyle]::Bold)

$list = New-Object Windows.Forms.ListView
$list.View = 'Details'
$list.FullRowSelect = $true
$list.HeaderStyle = 'None'
$list.BorderStyle = 'None'
$list.MultiSelect = $false
$list.HideSelection = $false
$list.OwnerDraw = $true
$list.BackColor = $bg
$list.ForeColor = $fg
[void]$list.Columns.Add('session', 100)
# 用空白圖示清單撐高列距
$rowHeight = New-Object Windows.Forms.ImageList
$rowHeight.ImageSize = New-Object Drawing.Size(1, [int](30 * $scale))
$list.SmallImageList = $rowHeight
[Windows.Forms.ListView].GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance, NonPublic').SetValue($list, $true, $null)
# 自行繪製，版面比照側邊欄：名稱靠左、分類淡色靠右、狀態用圓點
$selectBrush = New-Object Drawing.SolidBrush($selectBg)
$backBrush = New-Object Drawing.SolidBrush($bg)
$list.Add_DrawSubItem({
        param($source, $e)
        $e.Graphics.FillRectangle($backBrush, $e.Bounds)
        $b = $e.Bounds
        if ($e.Item.Selected) {
            $d = [int](10 * $scale)
            $x = $b.X + [int](4 * $scale); $y = $b.Y + 1; $w = $b.Width - [int](8 * $scale); $h = $b.Height - 2
            $path = New-Object Drawing.Drawing2D.GraphicsPath
            $path.AddArc($x, $y, $d, $d, 180, 90)
            $path.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
            $path.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
            $path.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
            $path.CloseFigure()
            $e.Graphics.SmoothingMode = 'AntiAlias'
            $e.Graphics.FillPath($selectBrush, $path)
            $path.Dispose()
        }
        $row = $script:rows | Where-Object HostId -eq $e.Item.Tag | Select-Object -First 1
        if (-not $row) { return }
        $flags = [Windows.Forms.TextFormatFlags]'VerticalCenter, EndEllipsis, NoPrefix'
        $pad = [int](12 * $scale)
        # 狀態欄：圓點＋文字
        $label, $dot = if ($row.State -match '待|需要') { '需回覆', $dotAsk }
        elseif ($row.Status -eq 'busy') { '執行中', $null }
        elseif ($row.Unread) { '完成', $dotDone }
        else { '閒置', $null }
        if ($dot) {
            $size = [int](7 * $scale)
            $brush = New-Object Drawing.SolidBrush($dot)
            $e.Graphics.SmoothingMode = 'AntiAlias'
            $e.Graphics.FillEllipse($brush, ($b.X + $pad), ($b.Y + [int](($b.Height - $size) / 2)), $size, $size)
            $brush.Dispose()
        }
        $rect = New-Object Drawing.Rectangle(($b.X + [int](24 * $scale)), $b.Y, [int](52 * $scale), $b.Height)
        $color = if ($dot) { $fg } else { $muted }
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $label, $smallFont, $rect, $color, $flags)
        $nameX = $b.X + [int](82 * $scale)
        $groupW = [int](130 * $scale)
        $right = $b.Right - $pad
        $rect = New-Object Drawing.Rectangle(($right - $groupW), $b.Y, $groupW, $b.Height)
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $row.Group, $smallFont, $rect, $muted, $flags)
        $right -= $groupW + [int](8 * $scale)
        $font = if ($row.Unread) { $boldFont } else { $list.Font }
        $rect = New-Object Drawing.Rectangle($nameX, $b.Y, ($right - $nameX), $b.Height)
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $row.Name, $font, $rect, $fg, $flags)
    })

# 上方顯示目前選取 session 的待處理問題或最後回覆
$detail = New-Object Windows.Forms.TextBox
$detail.Multiline = $true
$detail.ReadOnly = $true
$detail.ScrollBars = 'Vertical'
$detail.BorderStyle = 'None'
$detail.BackColor = $panelBg
$detail.ForeColor = $fg
$detail.TabStop = $false
$card = New-Object Windows.Forms.Panel
$card.Dock = 'Top'
$card.Height = [int](100 * $scale)
$card.BackColor = $panelBg
$card.Padding = New-Object Windows.Forms.Padding([int](12 * $scale), [int](8 * $scale), [int](4 * $scale), [int](8 * $scale))
# 捲軸不支援深色，讓控件比外框寬一個捲軸把它裁掉（滾輪與方向鍵仍可捲）
function Add-Clipped($control, $parent) {
    $clip = New-Object Windows.Forms.Panel
    $clip.Dock = 'Fill'
    $clip.Tag = $control
    $clip.Controls.Add($control)
    $clip.Add_SizeChanged({
            param($source, $e)
            $extra = [Windows.Forms.SystemInformation]::VerticalScrollBarWidth + 2
            $source.Tag.SetBounds(0, 0, $source.ClientSize.Width + $extra, $source.ClientSize.Height)
            if ($source.Tag -is [Windows.Forms.ListView]) { $source.Tag.Columns[0].Width = $source.ClientSize.Width }
        })
    $parent.Controls.Add($clip)
    $clip
}
[void](Add-Clipped $detail $card)
$script:selected = $null
$script:rows = @()
$script:building = $false

function Show-Detail {
    $row = $script:rows | Where-Object HostId -eq $script:selected | Select-Object -First 1
    $text = ''
    if ($row) {
        $title = if ($row.State -match '待|需要') { '待處理問題' } else { '最後回覆' }
        $body = if ($row.Question) { $row.Question } elseif ($row.Status -eq 'busy') { '執行中…' } else { '（沒有內容）' }
        $text = "【$($row.Name)】$title`r`n$body"
    }
    if ($detail.Text -ne $text) { $detail.Text = $text }
}

# 最新一則通知，點一下跳過去（系統氣泡被勿擾模式擋掉時仍看得到）
$banner = New-Object Windows.Forms.LinkLabel
$banner.Dock = 'Top'
$banner.Height = [int](34 * $scale)
$banner.Padding = New-Object Windows.Forms.Padding([int](8 * $scale), 0, [int](8 * $scale), 0)
$banner.TextAlign = 'MiddleLeft'
$banner.AutoEllipsis = $true
$banner.ForeColor = $muted
$banner.LinkColor = $accent
$banner.ActiveLinkColor = $accent
$banner.LinkBehavior = 'HoverUnderline'
$banner.Text = '點兩下 session 跳過去'
$banner.LinkArea = New-Object Windows.Forms.LinkArea(0, 0)
$listHost = Add-Clipped $list $form
$columns = New-Object Windows.Forms.Panel
$columns.Dock = 'Top'
$columns.Height = [int](26 * $scale)
$columns.Add_Paint({
        param($source, $e)
        $flags = [Windows.Forms.TextFormatFlags]'VerticalCenter, NoPrefix'
        $pad = [int](12 * $scale)
        $h = $source.Height
        foreach ($c in @(@('狀態', $pad), @('session名稱', [int](82 * $scale)), @('分類', ($source.Width - $pad - [int](130 * $scale))))) {
            $rect = New-Object Drawing.Rectangle($c[1], 0, [int](130 * $scale), $h)
            [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $c[0], $smallFont, $rect, $muted, $flags)
        }
        $pen = New-Object Drawing.Pen($selectBg)
        $e.Graphics.DrawLine($pen, 0, $h - 1, $source.Width, $h - 1)
        $pen.Dispose()
    })
$columns.Add_SizeChanged({ $columns.Invalidate() })
$form.Controls.Add($columns)
$form.Controls.Add($card)
$form.Controls.Add($banner)

# 系統標題列不吃深色設定，改用自繪標題列；拖曳沿用系統的移動流程
$header = New-Object Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = [int](34 * $scale)
$title = New-Object Windows.Forms.Label
$title.Dock = 'Fill'
$title.Text = $form.Text
$title.TextAlign = 'MiddleLeft'
$title.ForeColor = $fg
$title.Padding = New-Object Windows.Forms.Padding([int](8 * $scale), 0, 0, 0)
$title.UseMnemonic = $false
$close = New-Object Windows.Forms.Label
$close.Dock = 'Right'
$close.Width = [int](40 * $scale)
$close.Text = '✕'
$close.TextAlign = 'MiddleCenter'
$close.ForeColor = $muted
$close.Add_MouseEnter({ $close.BackColor = $selectBg; $close.ForeColor = $fg })
$close.Add_MouseLeave({ $close.BackColor = $bg; $close.ForeColor = $muted })
$close.Add_Click({ $form.Close() })
$title.Add_MouseDown({
        param($source, $e)
        if ($e.Button -ne 'Left') { return }
        [void][Win32]::ReleaseCapture()
        [void][Win32]::SendMessage($form.Handle, 0xA1, [IntPtr]2, [IntPtr]::Zero)
    })
$header.Controls.Add($title)
$header.Controls.Add($close)
$form.Controls.Add($header)
# 深色標題列與捲軸（舊版 Windows 不支援的屬性會直接忽略）
$form.Add_Shown({
        # 拿掉 WS_CAPTION，保留可縮放邊框
        $style = [Win32]::GetWindowLong($form.Handle, -16) -band (-bnot 0x00C00000)
        [void][Win32]::SetWindowLong($form.Handle, -16, $style)
        [void][Win32]::SetWindowPos($form.Handle, [IntPtr]::Zero, 0, 0, 0, 0, 0x37)
        $on = 1
        [void][Win32]::DwmSetWindowAttribute($form.Handle, 20, [ref]$on, 4)
        $border = 0x333333
        [void][Win32]::DwmSetWindowAttribute($form.Handle, 34, [ref]$border, 4)
        foreach ($h in $list.Handle, $detail.Handle) {
            try { [void][Win32]::AllowDarkModeForWindow($h, $true) } catch { }
            [void][Win32]::SetWindowTheme($h, 'DarkMode_Explorer', $null)
            # 0x31A = WM_THEMECHANGED，讓已建立的捲軸重新套用主題
            [void][Win32]::SendMessage($h, 0x31A, [IntPtr]::Zero, [IntPtr]::Zero)
        }
    })

$tray = New-Object Windows.Forms.NotifyIcon
$tray.Icon = [Drawing.SystemIcons]::Information
$tray.Visible = $true
$tray.Text = '出事了阿伯!  AI通知工具'

$script:last = @{}
$script:startStamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$script:follow = $true

function Get-ClaudeWindow {
    (Get-Process claude -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1).MainWindowHandle
}
function Show-Claude {
    $h = Get-ClaudeWindow
    if (-not $h) { return }
    if ([Win32]::IsIconic($h)) { [void][Win32]::ShowWindowAsync($h, 9) }
    [void][Win32]::SetForegroundWindow($h)
}
function Set-Seen($hostId) {
    $row = $script:rows | Where-Object HostId -eq $hostId | Select-Object -First 1
    if (-not $row -or -not $row.Unread) { return }
    $script:seen[$hostId] = $row.Stamp
    # 寫不進去(唯讀資料夾、防毒攔截)時只保留在記憶體,不中斷開啟 session
    try { [IO.File]::WriteAllText($seenFile, ($script:seen | ConvertTo-Json), $utf8) } catch { }
}
function Open-Session($hostId) {
    if (-not $hostId) { return }
    Set-Seen $hostId
    if ($hostId -notlike 'local_*') { $banner.Text = '這個 session 只在終端機裡，請切到該終端機'; return }
    # 先把 Claude 拉到前景，協定啟動要一兩秒才會切換 session
    Show-Claude
    Start-Process "claude://claude.ai/epitaxy/$hostId"
}
function Show-Alert($row, $text) {
    $script:alertHost = $row.HostId
    $banner.Text = "$(Get-Date -Format 'HH:mm:ss')  [$($row.Name)] $text（點此跳轉）"
    $banner.LinkArea = New-Object Windows.Forms.LinkArea(0, $banner.Text.Length)
    [Media.SystemSounds]::Exclamation.Play()
    $tip = if ($row.Question) { "$text`n$($row.Question)" } else { $text }
    $tray.ShowBalloonTip(5000, $row.Name, $tip, 'Info')
    if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
    [void][Win32]::FlashWindow($form.Handle, $true)
}
function Set-Position {
    if (-not $script:follow) { return }
    $h = Get-ClaudeWindow
    $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $right = $area.Right; $bottom = $area.Bottom
    if ($h -and -not [Win32]::IsIconic($h)) {
        $r = New-Object RECT
        if ([Win32]::GetWindowRect($h, [ref]$r)) {
            $area = [Windows.Forms.Screen]::FromHandle($h).WorkingArea
            $right = [Math]::Min($r.Right, $area.Right)
            $bottom = [Math]::Min($r.Bottom, $area.Bottom)
        }
    }
    $p = New-Object Drawing.Point(($right - $form.Width - 8), ($bottom - $form.Height - 8))
    if ($form.Location -ne $p) { $form.Location = $p }
}
function Update-Sessions {
    $rows = Get-Rows
    foreach ($row in $rows) {
        # 用狀態加時間比對：不論前一個狀態是什麼，只要進入閒置或等待就通知
        $key = "$($row.Status)/$($row.Stamp)"
        $old = $script:last[$row.Id]
        $changed = if ($old) { $old -ne $key } else { $row.Stamp -gt $script:startStamp }
        if ($changed) {
            if ($row.Status -eq 'waiting') { Show-Alert $row '需要你處理' }
            elseif ($row.Status -eq 'idle') {
                Show-Alert $row $(if ($row.State -match '待') { '工作完成，有事項待你處理' } else { '工作完成' })
            }
        }
        $script:last[$row.Id] = $key
    }

    $script:rows = $rows
    $sig = ($rows | ForEach-Object { "$($_.Id)/$($_.State)/$($_.Name)/$($_.Group)/$($_.Question)" }) -join ';'
    if ($sig -eq $script:sig) { return }
    $script:sig = $sig
    # 沒選過或選的 session 已結束時，預設選第一列
    if (-not ($rows | Where-Object HostId -eq $script:selected)) { $script:selected = @($rows)[0].HostId }
    $script:building = $true
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($row in $rows) {
        $item = New-Object Windows.Forms.ListViewItem($row.Name)
        $item.Tag = $row.HostId
        [void]$list.Items.Add($item)
        if ($row.HostId -eq $script:selected) { $item.Selected = $true; $item.Focused = $true }
    }
    $list.EndUpdate()
    $list.Columns[0].Width = $listHost.ClientSize.Width
    $script:building = $false
    Show-Detail
}

$list.Add_SelectedIndexChanged({
        if ($script:building -or -not $list.SelectedItems.Count) { return }
        $script:selected = $list.SelectedItems[0].Tag
        Show-Detail
    })
# 點到空白處會取消選取，這裡補回原本那列
$list.Add_MouseUp({
        if ($list.SelectedItems.Count) { return }
        foreach ($item in $list.Items) { if ($item.Tag -eq $script:selected) { $item.Selected = $true; $item.Focused = $true } }
    })

$list.Add_DoubleClick({ if ($list.SelectedItems.Count) { Open-Session $list.SelectedItems[0].Tag } })
$banner.Add_LinkClicked({ Open-Session $script:alertHost })
$tray.Add_BalloonTipClicked({ Open-Session $script:alertHost })
$tray.Add_Click({ $form.WindowState = 'Normal'; $form.Activate() })
$form.Add_KeyDown({
        param($source, $e)
        if ($e.KeyCode -eq 'Enter') { if ($list.SelectedItems.Count) { Open-Session $list.SelectedItems[0].Tag } }
        elseif ($e.KeyCode -eq 'Escape') { Show-Claude }
        else { return }
        $e.Handled = $true
        $e.SuppressKeyPress = $true
    })
# 實際點選或用方向鍵看過，才算已讀（預設選取不算）
$list.Add_MouseClick({ Set-Seen $script:selected })
$list.Add_KeyUp({ param($source, $e) if ($e.KeyCode -in 'Up', 'Down') { Set-Seen $script:selected } })
# 手動拖動後就不再跟著 Claude 視窗
$form.Add_ResizeBegin({ $script:start = $form.Location })
$form.Add_ResizeEnd({ if ($form.Location -ne $script:start) { $script:follow = $false } })

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
        try { Update-Sessions; Set-Position }
        catch { $banner.Text = "錯誤：$($_.Exception.Message)" }
    })
$form.Add_Shown({
        # start.cmd 用 /min 啟動主控台，通知視窗會跟著最小化，這裡還原
        [void][Win32]::ShowWindowAsync($form.Handle, 9)
        $list.Columns[0].Width = $listHost.ClientSize.Width
        [void]$list.Focus()
    })
$timer.Start()
Set-Position
[Windows.Forms.Application]::Run($form)
$timer.Stop()
$tray.Dispose()
