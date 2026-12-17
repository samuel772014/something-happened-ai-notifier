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
$dataDir = Join-Path $env:LOCALAPPDATA 'something-happened-ai-notifier'
try { [void](New-Item -ItemType Directory -Force $dataDir) } catch { }
$seenFile = Join-Path $dataDir 'seen.json'
$settingsFile = Join-Path $dataDir 'settings.json'
$oldSeen = Join-Path $PSScriptRoot 'seen.json'
if (-not (Test-Path $seenFile) -and (Test-Path $oldSeen)) { try { Copy-Item $oldSeen $seenFile } catch { } }
$script:seen = @{}
# 記住的設定：CLI 開啟路徑、篩選、視窗大小
$script:settings = @{}
if (Test-Path $settingsFile) {
    try {
        foreach ($p in ([IO.File]::ReadAllText($settingsFile, $utf8) | ConvertFrom-Json).PSObject.Properties) { $script:settings[$p.Name] = $p.Value }
    }
    catch { }
}
function Save-Settings {
    try { [IO.File]::WriteAllText($settingsFile, ($script:settings | ConvertTo-Json), $utf8) } catch { }
}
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
    catch { $script:problems['分類'] = $true }
}

# 本輪讀取失敗的資料種類；依賴未公開格式，失敗要讓使用者看得到
$script:problems = @{}
# 「請你做事」的句型；排除「主要我」「不需要你」「不用告訴我」這類誤判
$todoPattern = '(?<!不用|不必|不需要|無需)(請你|請用|請實測|請試|請在|請先|請確認|請手動|請自行|麻煩你|告訴我|跟我說)|(?<![主重不])要我|(?<![不無])需要你'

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
        if ($all.Count -le 2 -and $all[0] -match "^You.ve hit your .*limit|^You.re out of .*usage") {
            $result = @{ kind = 'limit'; text = [string]$all[0] }
            break
        }
        $tail = @($all | Select-Object -Last 5)
        $ask = $tail | Where-Object { $_ -match '[?？]\s*[\)）」』\*_]*$' } | Select-Object -Last 1
        $todo = $tail | Where-Object { $_ -match $todoPattern -and $_ -notmatch '沒有待處理' } | Select-Object -Last 1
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
    $script:problems = @{}
    Update-Groups
    $files = @(Get-ChildItem $sessionDir -Filter *.json -ErrorAction SilentlyContinue)
    $script:readable = 0
    $rows = @(foreach ($f in $files) {
            try { $s = [IO.File]::ReadAllText($f.FullName, $utf8) | ConvertFrom-Json } catch { continue }
            if (-not ($s.pid -and $s.sessionId -and $s.status -and $s.kind)) { continue }
            $script:readable++
            if ($s.kind -ne 'interactive' -or -not (Get-Process -Id $s.pid -ErrorAction SilentlyContinue)) { continue }
            $hostId = [string]$s.hostSessionId
            if (-not $hostId) { $hostId = Find-HostId $s.sessionId }
            # 對不到桌面版的仍要列出和通知，只是無法跳轉
            if (-not $hostId) { $hostId = [string]$s.sessionId }
            $pending = if ($s.status -ne 'busy') { try { Get-PendingQuestion $s.sessionId } catch { $script:problems['對話紀錄'] = $true } }
            $state, $rank = if ($s.status -eq 'waiting') { '● 需要你', 0 }
            elseif ($s.status -eq 'busy') { '執行中', 3 }
            elseif ($pending.kind -eq 'limit') { '⚠ 額度用完', 1 }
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
                RawName = [string]$s.name
                Name = $(if ($s.hostSessionId) { [string]$s.name } else { "$($s.name)（終端機）" })
                State = $state; Rank = $rank; Group = [string]$script:groupOf[$hostId]; Question = $question
                Stamp = $stamp; Unread = $unread
                ProcessId = $s.pid; Terminal = -not $s.hostSessionId; Cwd = [string]$s.cwd
            }
        })
    if (-not (Test-Path $sessionDir) -or ($files.Count -and -not $script:readable)) { $script:problems['session'] = $true }
    # 同名的 session 加上資料夾名稱，仍重複再加 ID 前四碼
    foreach ($dup in @($rows | Group-Object { $_.Name } | Where-Object Count -gt 1)) {
        foreach ($r in $dup.Group) {
            $leaf = if ($r.Cwd) { Split-Path $r.Cwd -Leaf } else { '' }
            if ($leaf) { $r.Name = "$($r.Name) · $leaf" }
        }
    }
    foreach ($dup in @($rows | Group-Object { $_.Name } | Where-Object Count -gt 1)) {
        foreach ($r in $dup.Group) { $r.Name = "$($r.Name) · $($r.Id.Substring(0, 4))" }
    }
    @($rows | Sort-Object @{ Expression = { -not $_.Terminal } }, Rank, Group, Name)
}

if ($Dump) {
    [Console]::OutputEncoding = $utf8
    Get-Rows | ForEach-Object { "$($_.State) | $($_.Name) | $($_.Group) | $($_.Question)" }
    if ($script:problems.Count) { "讀取失敗：$($script:problems.Keys -join '、')" }
    exit 0
}

$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\ClaudeNotifyWindow', [ref]$created)
if (-not $created) {
    # 已有一個在執行：把它叫到前景
    try {
        Add-Type -Name Wake -Namespace Notifier -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string c, string t); [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h, int c);'
        $h = [Notifier.Wake]::FindWindow($null, '出事了阿伯!  AI通知工具')
        if ($h -ne [IntPtr]::Zero) { [void][Notifier.Wake]::ShowWindowAsync($h, 9); [void][Notifier.Wake]::SetForegroundWindow($h) }
    }
    catch { }
    exit 0
}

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
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
    // 找標題完全相符的 Windows Terminal 視窗
    public static IntPtr FindTerminal(string title) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            var c = new System.Text.StringBuilder(64);
            GetClassName(h, c, 64);
            if (c.ToString() != "CASCADIA_HOSTING_WINDOW_CLASS") return true;
            var t = new System.Text.StringBuilder(512);
            GetWindowText(h, t, 512);
            if (t.ToString() == title) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
[void][Win32]::SetProcessDPIAware()
# 深色選單配色：系統預設的反白與左側白條在深色底下看不清楚
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing @'
using System.Drawing;
using System.Windows.Forms;
public class DarkMenuColors : ProfessionalColorTable {
    static Color Back = Color.FromArgb(44, 44, 44);
    static Color Pick = Color.FromArgb(217, 119, 87);
    static Color Edge = Color.FromArgb(85, 85, 85);
    public override Color ToolStripDropDownBackground { get { return Back; } }
    public override Color ImageMarginGradientBegin { get { return Back; } }
    public override Color ImageMarginGradientMiddle { get { return Back; } }
    public override Color ImageMarginGradientEnd { get { return Back; } }
    public override Color MenuItemSelected { get { return Pick; } }
    public override Color MenuItemSelectedGradientBegin { get { return Pick; } }
    public override Color MenuItemSelectedGradientEnd { get { return Pick; } }
    public override Color MenuItemBorder { get { return Pick; } }
    public override Color MenuBorder { get { return Edge; } }
    public override Color SeparatorDark { get { return Edge; } }
    public override Color SeparatorLight { get { return Edge; } }
}
'@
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
$dotLimit = Get-Color 229 83 75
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
        $label, $dot = if ($row.State -match '額度') { '額度用完', $dotLimit }
        elseif ($row.State -match '待|需要') { '需回覆', $dotAsk }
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
        # 最右側留一格給選單箭頭
        $arrowW = [int](26 * $scale)
        $rect = New-Object Drawing.Rectangle(($b.Right - $arrowW), $b.Y, $arrowW, $b.Height)
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, '▾', $smallFont, $rect, $muted, [Windows.Forms.TextFormatFlags]'VerticalCenter, HorizontalCenter, NoPrefix')
        $right = $b.Right - $arrowW
        $rect = New-Object Drawing.Rectangle(($right - $groupW), $b.Y, $groupW, $b.Height)
        $kindText, $kindColor = if ($row.Terminal) { '終端機', $accent }
        elseif ($row.Group) { $row.Group, $muted }
        else { '桌面版', $muted }
        [Windows.Forms.TextRenderer]::DrawText($e.Graphics, $kindText, $smallFont, $rect, $kindColor, $flags)
        # 桌面版與終端機之間畫一條分隔線
        if ($e.ItemIndex -gt 0) {
            $prev = $script:rows | Where-Object HostId -eq $list.Items[$e.ItemIndex - 1].Tag | Select-Object -First 1
            if ($prev -and $prev.Terminal -ne $row.Terminal) {
                $pen = New-Object Drawing.Pen($muted)
                $e.Graphics.DrawLine($pen, $b.X + $pad, $b.Y, $b.Right - $pad, $b.Y)
                $pen.Dispose()
            }
        }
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

# 篩選列：隱藏閒置／完成，並可依名稱或分類搜尋（只影響清單顯示，不影響通知）
$filterBar = New-Object Windows.Forms.Panel
$filterBar.Dock = 'Top'
$filterBar.Height = [int](30 * $scale)
$hideIdle = New-Object Windows.Forms.CheckBox
$hideIdle.Text = '隱藏閒置／完成'
$hideIdle.Dock = 'Left'
$hideIdle.Width = [int](130 * $scale)
$hideIdle.Padding = New-Object Windows.Forms.Padding([int](8 * $scale), 0, 0, 0)
$hideIdle.ForeColor = $fg
$hideIdle.Font = $smallFont
$searchBox = New-Object Windows.Forms.TextBox
$searchBox.Dock = 'Fill'
$searchBox.BorderStyle = 'FixedSingle'
$searchBox.BackColor = $selectBg
$searchBox.ForeColor = $fg
$searchBox.Font = $smallFont
$searchHost = New-Object Windows.Forms.Panel
$searchHost.Dock = 'Fill'
$searchHost.Padding = New-Object Windows.Forms.Padding(0, [int](4 * $scale), [int](8 * $scale), [int](4 * $scale))
$searchHost.Controls.Add($searchBox)
$newBtn = New-Object Windows.Forms.Button
$newBtn.Text = '＋ 新終端機'
$newBtn.Dock = 'Right'
$newBtn.Width = [int](90 * $scale)
$newBtn.FlatStyle = 'Flat'
$newBtn.FlatAppearance.BorderSize = 0
$newBtn.BackColor = $selectBg
$newBtn.ForeColor = $fg
$newBtn.Font = $smallFont
$newBtn.Add_Click({ New-Terminal })
$filterBar.Controls.Add($searchHost)
$filterBar.Controls.Add($newBtn)
$filterBar.Controls.Add($hideIdle)
$form.Controls.Add($filterBar)
$script:filterSig = ''
$hideIdle.Checked = [bool]$script:settings['hideIdle']
$hideIdle.Add_CheckedChanged({
        $script:sig = $null
        $script:settings['hideIdle'] = $hideIdle.Checked
        Save-Settings
        [void]$list.Focus()
    })
$readBtn = New-Object Windows.Forms.Button
$readBtn.Text = '全部已讀'
$readBtn.Dock = 'Right'
$readBtn.Width = [int](70 * $scale)
$readBtn.FlatStyle = 'Flat'
$readBtn.FlatAppearance.BorderSize = 0
$readBtn.BackColor = $selectBg
$readBtn.ForeColor = $fg
$readBtn.Font = $smallFont
$readBtn.Add_Click({ Set-AllSeen; [void]$list.Focus() })
$filterBar.Controls.Add($readBtn)
$filterBar.Controls.SetChildIndex($readBtn, 1)
$searchBox.Add_KeyDown({
        param($source, $e)
        if ($e.KeyCode -in 'Down', 'Enter') { [void]$list.Focus(); $e.Handled = $true; $e.SuppressKeyPress = $true }
    })
$searchBox.Add_TextChanged({ $script:sig = $null })
$form.Controls.Add($card)
$warn = New-Object Windows.Forms.Label
$warn.Dock = 'Top'
$warn.Height = [int](34 * $scale)
$warn.TextAlign = 'MiddleLeft'
$warn.ForeColor = $dotAsk
$warn.Padding = New-Object Windows.Forms.Padding([int](8 * $scale), 0, [int](8 * $scale), 0)
$warn.Visible = $false
$form.Controls.Add($warn)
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
$script:alerted = @{}
$script:problemTicks = 0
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
    if ($hostId) { $script:alerted.Remove($hostId) }
    $row = $script:rows | Where-Object HostId -eq $hostId | Select-Object -First 1
    if (-not $row -or -not $row.Unread) { return }
    $script:seen[$hostId] = $row.Stamp
    Save-Seen
}
# 寫不進去(唯讀資料夾、防毒攔截)時只保留在記憶體,不中斷開啟 session
function Save-Seen {
    # 已結束的 session 不再保留紀錄
    $live = @{}
    foreach ($r in $script:rows) { $live[$r.HostId] = $true }
    foreach ($k in @($script:seen.Keys)) { if (-not $live.ContainsKey($k)) { $script:seen.Remove($k) } }
    try { [IO.File]::WriteAllText($seenFile, ($script:seen | ConvertTo-Json), $utf8) } catch { }
}
function Set-AllSeen {
    foreach ($r in $script:rows) { if ($r.Unread) { $script:seen[$r.HostId] = $r.Stamp } }
    $script:alerted.Clear()
    Save-Seen
    $script:force = $true
    $banner.Text = '已全部標為已讀'
    $banner.LinkArea = New-Object Windows.Forms.LinkArea(0, 0)
}
function Open-Session($hostId) {
    if (-not $hostId) { return }
    Set-Seen $hostId
    $row = $script:rows | Where-Object { $_.HostId -eq $hostId -and $_.Terminal } | Select-Object -First 1
    if ($row) {
        $hit = Show-Terminal $row.ProcessId $row.RawName
        if ($hit -eq 'exact') { return }
        if ($hit -eq 'guess') { $banner.Text = '已切到終端機視窗，但不確定是這一個，請確認'; $banner.LinkArea = New-Object Windows.Forms.LinkArea(0, 0); return }
        if ($hostId -notlike 'local_*') { $banner.Text = '找不到這個終端機的視窗，請手動切換'; return }
    }
    # 先把 Claude 拉到前景，協定啟動要一兩秒才會切換 session
    Show-Claude
    Start-Process "claude://claude.ai/epitaxy/$hostId"
}
# 沿父行程往上找第一個有視窗的行程（主控台、Windows Terminal、編輯器）
function Show-Terminal($processId, $title) {
    $id = $processId
    $h = [IntPtr]::Zero
    # 由通知工具開的終端機，視窗標題就是 session 名稱，可精準找到
    $exact = $false
    if ($title) { $h = [Win32]::FindTerminal($title); $exact = $h -ne [IntPtr]::Zero }
    for ($i = 0; $i -lt 8 -and $id -and $h -eq [IntPtr]::Zero; $i++) {
        $info = Get-CimInstance Win32_Process -Filter "ProcessId=$id" -ErrorAction SilentlyContinue
        if (-not $info -or $info.Name -eq 'explorer.exe') { break }
        $found = (Get-Process -Id $id -ErrorAction SilentlyContinue).MainWindowHandle
        if ($found) { $h = $found; $exact = $true }
        $id = $info.ParentProcessId
    }
    # Windows Terminal 接手主控台時，它不在父行程鏈上，直接找它的視窗
    if ($h -eq [IntPtr]::Zero) {
        $h = (Get-Process WindowsTerminal -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1).MainWindowHandle
    }
    if (-not $h) { return 'none' }
    if ([Win32]::IsIconic($h)) { [void][Win32]::ShowWindowAsync($h, 9) }
    [void][Win32]::SetForegroundWindow($h)
    if ($exact) { 'exact' } else { 'guess' }
}
# 開一個新的 Windows Terminal 視窗跑 claude，標題固定為名稱，之後可精準跳轉
function New-Terminal {
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = '新增終端機 session'
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.ClientSize = New-Object Drawing.Size([int](380 * $scale), [int](150 * $scale))
    $dlg.BackColor = $bg; $dlg.ForeColor = $fg; $dlg.Font = $smallFont
    $y = [int](14 * $scale); $x = [int](12 * $scale)
    $l1 = New-Object Windows.Forms.Label; $l1.Text = '名稱'; $l1.Location = New-Object Drawing.Point($x, ($y + 3)); $l1.AutoSize = $true
    $nameBox = New-Object Windows.Forms.TextBox; $nameBox.Location = New-Object Drawing.Point([int](70 * $scale), $y); $nameBox.Width = [int](290 * $scale)
    $l2 = New-Object Windows.Forms.Label; $l2.Text = '資料夾'; $l2.Location = New-Object Drawing.Point($x, ($y + [int](38 * $scale) + 3)); $l2.AutoSize = $true
    $dirBox = New-Object Windows.Forms.TextBox; $dirBox.Location = New-Object Drawing.Point([int](70 * $scale), ($y + [int](38 * $scale))); $dirBox.Width = [int](250 * $scale)
    $last = [string]$script:settings['lastDir']
    $dirBox.Text = if ($last -and (Test-Path -LiteralPath $last -PathType Container)) { $last } else { $env:USERPROFILE }
    $browse = New-Object Windows.Forms.Button; $browse.Text = '…'; $browse.Width = [int](34 * $scale)
    $browse.Location = New-Object Drawing.Point([int](326 * $scale), ($y + [int](38 * $scale) - 1))
    $browse.FlatStyle = 'Flat'; $browse.BackColor = $selectBg
    $browse.Add_Click({
            $fb = New-Object Windows.Forms.FolderBrowserDialog
            $fb.SelectedPath = $dirBox.Text
            if ($fb.ShowDialog() -eq 'OK') { $dirBox.Text = $fb.SelectedPath }
        }.GetNewClosure())
    $ok = New-Object Windows.Forms.Button; $ok.Text = '開啟'; $ok.DialogResult = 'OK'
    $ok.Location = New-Object Drawing.Point([int](190 * $scale), [int](100 * $scale)); $ok.FlatStyle = 'Flat'; $ok.BackColor = $selectBg
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = '取消'; $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object Drawing.Point([int](280 * $scale), [int](100 * $scale)); $cancel.FlatStyle = 'Flat'; $cancel.BackColor = $selectBg
    foreach ($c in $nameBox, $dirBox) { $c.BackColor = $selectBg; $c.ForeColor = $fg; $c.BorderStyle = 'FixedSingle' }
    $dlg.Controls.AddRange(@($l1, $nameBox, $l2, $dirBox, $browse, $ok, $cancel))
    $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    $dlg.TopMost = $true
    if ($dlg.ShowDialog($form) -ne 'OK') { return }
    $name = $nameBox.Text.Trim(); $dir = $dirBox.Text.Trim()
    # 名稱會原樣交給命令列，只允許安全字元
    if ($name -notmatch '^[\p{L}\p{N} _.()\-]+$') { $banner.Text = '名稱只能用文字、數字、空白與 _ . ( ) -'; return }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $banner.Text = '找不到這個資料夾'; return }
    if (-not (Get-Command wt.exe -ErrorAction SilentlyContinue)) { $banner.Text = '找不到 Windows Terminal（wt.exe）'; return }
    if ([Win32]::FindTerminal($name) -ne [IntPtr]::Zero) { $banner.Text = '已有同名的終端機視窗，請換個名稱'; return }
    $script:settings['lastDir'] = $dir
    Save-Settings
    $argList = '-w new --title "{0}" --suppressApplicationTitle -d "{1}" cmd.exe /k claude -n "{0}"' -f $name, $dir.TrimEnd('\')
    Start-Process wt.exe -ArgumentList $argList
    $banner.Text = "已開啟終端機「$name」，session 出現後即可雙擊跳轉"
}
# 通知氣泡只有一個：累積多個 session 時不猜目標，改讓使用者在清單裡選
function Open-Alert {
    if ($script:alerted.Count -le 1) { Open-Session $script:alertHost; return }
    $form.WindowState = 'Normal'
    [void][Win32]::SetForegroundWindow($form.Handle)
    [void]$list.Focus()
}
function Show-Alert($row, $text) {
    $script:alertHost = $row.HostId
    $script:alerted[$row.HostId] = $true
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
$script:lastPoll = 0
# 讀檔較重，每 2 秒才讀一次；畫面重繪（篩選、搜尋）不重讀
function Update-Sessions {
    if ($script:force -or ([Environment]::TickCount - $script:lastPoll) -ge 2000) {
        $script:force = $false
        $script:lastPoll = [Environment]::TickCount
        Read-Sessions
    }
    Show-Rows
}
function Read-Sessions {
    $rows = Get-Rows
    # 檔案寫到一半會短暫讀失敗，連續 2 次（約 4 秒）才顯示
    $script:problemTicks = if ($script:problems.Count) { $script:problemTicks + 1 } else { 0 }
    $warn.Visible = $script:problemTicks -ge 2
    if ($warn.Visible) { $warn.Text = "⚠ 讀不到$($script:problems.Keys -join '、')資料，可能是 Claude 改版" }
    foreach ($row in $rows) {
        if ($row.Status -eq 'busy') { $script:alerted.Remove($row.HostId) }
        # 用狀態加時間比對：不論前一個狀態是什麼，只要進入閒置或等待就通知
        $key = "$($row.Status)/$($row.Stamp)"
        $old = $script:last[$row.Id]
        $changed = if ($old) { $old -ne $key } else { $row.Stamp -gt $script:startStamp }
        if ($changed) {
            if ($row.Status -eq 'waiting') { Show-Alert $row '需要你處理' }
            elseif ($row.Status -eq 'idle') {
                Show-Alert $row $(if ($row.State -match '額度') { '額度用完，無法繼續' } elseif ($row.State -match '待') { '工作完成，有事項待你處理' } else { '工作完成' })
            }
        }
        $script:last[$row.Id] = $key
    }

    $script:rows = $rows
}
function Show-Rows {
    $rows = $script:rows
    $keyword = $searchBox.Text.Trim()
    $rows = @($rows | Where-Object {
            (-not $hideIdle.Checked -or $_.State -notin '閒置', '★ 完成') -and
            (-not $keyword -or $_.Name.Contains($keyword) -or $_.Group.Contains($keyword))
        })
    $sig = ($rows | ForEach-Object { "$($_.Id)/$($_.State)/$($_.Name)/$($_.Group)/$($_.Question)" }) -join ';'
    if ($sig -eq $script:sig) { return }
    $script:sig = $sig
    # 沒選過或選的 session 已結束或被篩掉時，預設選第一列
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
$tray.Add_BalloonTipClicked({ Open-Alert })
function Show-Window {
    $form.Visible = $true
    $form.WindowState = 'Normal'
    [void][Win32]::SetForegroundWindow($form.Handle)
}
$tray.Add_MouseClick({ param($source, $e) if ($e.Button -eq 'Left') { Show-Window } })
$menu = New-Object Windows.Forms.ContextMenuStrip
$menu.BackColor = $selectBg
$menu.ForeColor = $fg
$menu.Renderer = New-Object Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
$menu.ShowImageMargin = $false
$miShow = $menu.Items.Add('顯示視窗')
$miRead = $menu.Items.Add('全部標為已讀')
$miNew = $menu.Items.Add('新增終端機…')
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('結束')
$miShow.Add_Click({ Show-Window })
$miRead.Add_Click({ Set-AllSeen })
$miNew.Add_Click({ Show-Window; New-Terminal })
$miExit.Add_Click({ $form.Close() })
$tray.ContextMenuStrip = $menu
$form.Add_KeyDown({
        param($source, $e)
        if ($e.KeyCode -eq 'Enter') { if ($list.SelectedItems.Count) { Open-Session $list.SelectedItems[0].Tag } }
        elseif ($e.KeyCode -eq 'Escape') { Show-Claude }
        elseif ($e.KeyCode -eq 'Right' -and $list.Focused) { Open-RowMenu }
        else { return }
        $e.Handled = $true
        $e.SuppressKeyPress = $true
    })
# 實際點選或用方向鍵看過，才算已讀（預設選取不算）
$list.Add_MouseClick({
        param($source, $e)
        $hit = $list.HitTest($e.Location)
        $onArrow = $hit.Item -and $e.X -ge ($list.Columns[0].Width - [int](26 * $scale))
        if ($hit.Item -and ($onArrow -or $e.Button -eq 'Right')) {
            # 箭頭或右鍵：選取該列並開選單
            $hit.Item.Selected = $true
            $script:menuHost = $hit.Item.Tag
            $rowMenu.Show($list, $e.Location)
            return
        }
        Set-Seen $script:selected
    })
$rowMenu = New-Object Windows.Forms.ContextMenuStrip
$rowMenu.BackColor = $selectBg
$rowMenu.ForeColor = $fg
$rowMenu.Renderer = New-Object Windows.Forms.ToolStripProfessionalRenderer((New-Object DarkMenuColors))
$rowMenu.ShowImageMargin = $false
$rowJump = $rowMenu.Items.Add('跳轉')
$rowRead = $rowMenu.Items.Add('標為已讀')
# 鍵盤：→ 展開選單、← 關閉，關閉後焦點回到清單
function Open-RowMenu {
    if (-not $list.SelectedItems.Count) { return }
    $item = $list.SelectedItems[0]
    $script:menuHost = $item.Tag
    $pt = New-Object Drawing.Point(($list.Columns[0].Width - [int](26 * $scale)), $item.Bounds.Bottom)
    $rowMenu.Show($list, $pt)
    $rowMenu.Items[0].Select()
}
$rowMenu.Add_KeyDown({ param($source, $e) if ($e.KeyCode -eq 'Left') { $rowMenu.Close(); $e.Handled = $true } })
$rowMenu.Add_PreviewKeyDown({ param($source, $e) if ($e.KeyCode -eq 'Left') { $rowMenu.Close() } })
$rowMenu.Add_Closed({ [void]$list.Focus() })
$rowJump.Add_Click({ Open-Session $script:menuHost })
$rowRead.Add_Click({ Set-Seen $script:menuHost; $script:force = $true })
$list.Add_KeyUp({ param($source, $e) if ($e.KeyCode -in 'Up', 'Down') { Set-Seen $script:selected } })
# 手動拖動後就不再跟著 Claude 視窗
$form.Add_ResizeBegin({ $script:start = $form.Location })
$form.Add_ResizeEnd({
        if ($form.Location -ne $script:start) { $script:follow = $false }
        if ($form.WindowState -eq 'Normal') {
            $script:settings['width'] = $form.Width
            $script:settings['height'] = $form.Height
            Save-Settings
        }
    })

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
$w = [int]$script:settings['width']; $hgt = [int]$script:settings['height']
if ($w -ge 300 -and $hgt -ge 300) { $form.Size = New-Object Drawing.Size($w, $hgt) }
$script:force = $true
$timer.Start()
Set-Position
[Windows.Forms.Application]::Run($form)
$timer.Stop()
$tray.Dispose()
