param([ValidateSet('Check','Launch','Verify','Preview','Restart','Desktop','DesktopPreview')][string]$Mode='Check')
$ErrorActionPreference='Stop'

function Resolve-Port([string]$Setting,$System) {
    $value=$Setting.Trim()
    if ($value -eq 'auto') {
        if ($System.ProxyEnable -ne 1) {throw '系统手动代理未开启。请把 port.txt 改为本机 HTTP 或混合端口号。'}
        $value=([string]$System.ProxyServer).Trim()
        if ($value.Contains('=')) {
            $entries=@($value -split ';' | Where-Object {$_ -match '^\s*https\s*='})
            if ($entries.Count -ne 1) {throw '找不到唯一的 HTTPS 目标代理，请手动填写 port.txt。'}
            $value=($entries[0] -split '=',2)[1].Trim()
        }
        if ($value -notmatch '^(?:http://)?(?:localhost|127\.0\.0\.1):([0-9]{1,5})/?$') {
            throw '只自动使用本机 IPv4 HTTP 代理。请检查系统代理，或编辑 port.txt。'
        }
        $value=$Matches[1]
    }
    if ($value -notmatch '^[0-9]{1,5}$' -or [int]$value -lt 1 -or [int]$value -gt 65535) {throw 'port.txt 只能填写 auto 或 1 到 65535 的端口号。'}
    return [int]$value
}

function Get-ListenerOwner($Port) {
    $listeners=@(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Where-Object {$_.LocalAddress -in '127.0.0.1','0.0.0.0'})
    if ($listeners.Count -ne 1) {throw "无法确认本机端口 $Port 的唯一监听进程。请检查代理软件。"}
    Get-Process -Id $listeners[0].OwningProcess
}
function Test-Tunnel($Proxy) {
    $curl=Join-Path $env:SystemRoot 'System32\curl.exe'
    if (!(Test-Path -LiteralPath $curl)) {throw '系统缺少 curl.exe，无法执行代理自检。'}
    foreach ($attempt in 1,2) {
        $result=& $curl -q --proxy $Proxy --noproxy 'localhost,127.0.0.1' --connect-timeout 6 --max-time 10 -sS -o NUL -w '%{http_connect}/%{http_code}' 'https://chatgpt.com/backend-api/codex/responses'
        if ($LASTEXITCODE -eq 0 -and $result -match '^200/(200|401|405)$') {
            Write-Host "HTTPS 通过 ($result)，未验证登录及 WebSocket。"
            return
        }
        Write-Host "第 $attempt 次代理检查未通过 ($result)。" -ForegroundColor Yellow
    }
    throw '未通过 HTTPS 检查。未关闭或启动 Codex，请核对节点、规则和端口类型。'
}
function New-LaunchInfo($AliasPath,$Proxy) {
    $info=New-Object System.Diagnostics.ProcessStartInfo
    $info.UseShellExecute=$false
    $info.WorkingDirectory=$env:USERPROFILE
    $info.FileName=$AliasPath
    foreach ($name in 'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY') {$info.EnvironmentVariables[$name]=$Proxy}
    $exclude=@('localhost','127.0.0.1','::1','[::1]')+@($env:NO_PROXY -split ',')
    $info.EnvironmentVariables['NO_PROXY']=(($exclude | ForEach-Object {$_.Trim()} | Where-Object {$_} | Select-Object -Unique) -join ',')
    return $info
}
function Start-Desktop {
    if ((Get-ListenerOwner $port).Id -ne $owner.Id) {throw '代理进程已改变，请重试。'}
    if (Get-Process -Name ChatGPT -ErrorAction SilentlyContinue | Where-Object {$_.SessionId -eq $session -and $_.Path -like '*\WindowsApps\OpenAI.Codex_*\app\ChatGPT.exe'}) {
        throw '仍有 Codex 窗口或进程，未重复启动。请保存工作后使用 Restart-Codex.cmd。'
    }
    $app=[Diagnostics.Process]::Start($info)
    Write-Host "启动请求已发送，PID $($app.Id)。"
}
function Select-CodexTree($Rows,$Exe,$Session,$Bin) {
    $selected=@{}
    foreach ($row in $Rows) {
        if ($row.SessionId -eq $Session -and $row.ExecutablePath -eq $Exe) {
            $selected[$row.ProcessId]=$row
        }
    }
    do {
        $before=$selected.Count
        foreach ($row in $Rows) {
            if ($row.SessionId -ne $Session -or $selected.ContainsKey($row.ProcessId)) {continue}
            $parent=$selected[$row.ParentProcessId]
            if (!$parent -or $row.CreationDate -lt $parent.CreationDate) {continue}
            if ($row.ExecutablePath -match ('^'+[regex]::Escape($Bin)+'\\[^\\]+\\codex(?:-code-mode-host)?\.exe$')) {
                $selected[$row.ProcessId]=$row
            }
        }
    } while ($selected.Count -gt $before)
    $selected.Values | Sort-Object CreationDate
}

function Get-Remaining($Targets) {
    foreach ($item in $Targets) {
        $proc=Get-Process -Id $item.Id -ErrorAction SilentlyContinue
        if ($proc -and $proc.StartTime.Ticks -eq $item.Ticks -and $proc.Path -eq $item.Path) { $proc }
    }
}

function Wait-ForExit($Targets,$Seconds) {
    $timer=[Diagnostics.Stopwatch]::StartNew()
    do {
        $left=@(Get-Remaining $Targets)
        if (!$left.Count) {return}
        Start-Sleep -Milliseconds 400
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    Get-Remaining $Targets
}

function Request-Close($Targets) {
    foreach ($proc in (Get-Remaining $Targets)) {
        if ($proc.ProcessName -eq 'ChatGPT' -and $proc.MainWindowHandle -ne [IntPtr]::Zero) {
            [void]$proc.CloseMainWindow()
        }
    }
}
function Confirm-ForceExit {
    Write-Host '仍有 Codex 进程。强制退出可能中断任务、丢失未保存内容。' -ForegroundColor Yellow
    (Read-Host '确认已保存并强制结束这些进程？输入 Y 确认，直接回车取消') -eq 'Y'
}
function Stop-Remaining($Targets) {
    foreach ($proc in (Get-Remaining $Targets)) {
        if (!$proc.HasExited) {
            try { $proc.Kill() } catch { if (!$proc.HasExited) {throw} }
        }
    }
}
function Invoke-Restart($Targets) {
    if ($Targets.Count) {
        Write-Host '正在请求 Codex 正常关闭，最多等待 10 秒…'
        Request-Close $Targets
        $left=@(Wait-ForExit $Targets 10)
        if ($left.Count) {
            $left | Select-Object Id,ProcessName | Format-Table | Out-Host
            if (!(Confirm-ForceExit)) {Write-Host '已取消强制退出和重新启动。';return}
            Stop-Remaining $Targets
            if (@(Wait-ForExit $Targets 6).Count) {throw '仍有进程未退出，已停止重启。'}
        }
    }
    Start-Desktop
}

function Get-DesktopAction($Count,$Connections) {
    if (!$Count) {return 'Launch'}
    if ($Connections) {return 'Focus'}
    return 'Ask'
}

function Show-CodexWindow {
    $window=Get-Remaining $targets | Where-Object {$_.Path -eq $exe -and $_.MainWindowHandle -ne [IntPtr]::Zero} | Select-Object -First 1
    if (!$window) {throw 'Codex 正在后台运行，未找到可显示的窗口。请稍后重试，或保存工作后使用 Restart-Codex.cmd。'}
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CodexWindow {
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr h,int cmd);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@
    $h=$window.MainWindowHandle
    if ([CodexWindow]::IsIconic($h)) {
        [void][CodexWindow]::ShowWindowAsync($h,9)
        Start-Sleep -Milliseconds 200
    }
    [void][CodexWindow]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 150
    if ([CodexWindow]::GetForegroundWindow() -ne $h) {
        [void](New-Object -ComObject WScript.Shell).AppActivate([int]$window.Id)
        Start-Sleep -Milliseconds 200
    }
    if ([CodexWindow]::GetForegroundWindow() -ne $h) {throw 'Windows 未切到 Codex，请点击任务栏中的 Codex 窗口。'}
}

function Start-Feedback {
    $script:notice = [hashtable]::Synchronized(@{
        Title='正在检查代理…'; Detail='正在查找 Codex 和本机代理端口。'; Done=$false; Ready=$false
    })
    $script:ui=[PowerShell]::Create()
    $script:uiSpace=[runspacefactory]::CreateRunspace()
    $uiSpace.ApartmentState='STA'
    $uiSpace.ThreadOptions='ReuseThread'
    $uiSpace.Open()
    $ui.Runspace=$uiSpace
    [void]$ui.AddScript({
        param($state,$icon)
        $ErrorActionPreference='Stop'
        Add-Type -AssemblyName System.Windows.Forms
        [Windows.Forms.Application]::EnableVisualStyles()
        $f=New-Object Windows.Forms.Form
        $f.Text='Codex 代理版'
        $f.Font=[Drawing.Font]::new('Microsoft YaHei UI',10)
        $f.ClientSize=[Drawing.Size]::new(448,182)
        $f.StartPosition='CenterScreen'
        $f.FormBorderStyle='FixedDialog'
        $f.ControlBox=$false
        $f.TopMost=$true
        if (Test-Path -LiteralPath $icon) {$f.Icon=[Drawing.Icon]::new($icon)}
        $f.BackColor=[Drawing.Color]::FromArgb(18,34,59)
        $headline=New-Object Windows.Forms.Label
        $headline.SetBounds(22,18,412,36)
        $headline.Font=[Drawing.Font]::new('Microsoft YaHei UI',15,[Drawing.FontStyle]::Bold)
        $headline.ForeColor=[Drawing.Color]::White
        $detail=New-Object Windows.Forms.Label
        $detail.SetBounds(24,58,404,62)
        $detail.ForeColor=[Drawing.Color]::FromArgb(153,236,229)
        $f.Controls.AddRange(@($headline,$detail))
        $restart=New-Object Windows.Forms.Button
        $restart.SetBounds(218,124,208,38)
        $restart.FlatStyle='Flat'
        $restart.BackColor=[Drawing.Color]::FromArgb(116,231,209)
        $restart.ForeColor=$f.BackColor
        $restart.Text='重启并重载代理'
        $restart.Visible=$false
        $close=New-Object Windows.Forms.Button
        $close.SetBounds(24,124,170,38)
        $close.FlatStyle='Flat'
        $close.ForeColor=[Drawing.Color]::White
        $close.Text='关闭提示'
        $close.Visible=$false
        $f.Controls.AddRange(@($close,$restart))
        $restart.add_Click({
            $timer.Stop()
            $answer=[Windows.Forms.MessageBox]::Show($f,"重启会中断正在进行的任务，请先保存工作。`n`n确定要重启 Codex 并重新读取代理设置吗？",'确认重启 Codex','YesNo','Warning','Button2')
            if ($answer -eq [Windows.Forms.DialogResult]::Yes) {
                $state.Restart=$true
                $f.Close()
            } else {
                $state.Title='已取消重启'
                $state.Detail='当前会话保持不变。'
                $state.Until=[DateTime]::UtcNow.AddSeconds(5)
                $timer.Start()
            }
        })
        $close.add_Click({$timer.Stop();$f.Close()})
        $f.CancelButton=$close
        $timer=New-Object Windows.Forms.Timer
        $timer.Interval=100
        $timer.add_Tick({
            if($state.Done){$timer.Stop();$f.Close();return}
            if ($state.Offer) {
                $restart.Visible=$true
                $close.Visible=$true
                if ($restart.Bounds.Contains($f.PointToClient([Windows.Forms.Cursor]::Position))) {
                    $state.Until=[DateTime]::UtcNow.AddSeconds(8)
                }
                if ([DateTime]::UtcNow -ge $state.Until) {$timer.Stop();$f.Close();return}
            }
            $headline.Text=$state.Title
            $detail.Text=$state.Detail
            if (!$state.Ready) {
                if (![RelayNotice]::IsWindowVisible($f.Handle)) {[void][RelayNotice]::ShowWindow($f.Handle,4)}
                $state.Ready=[RelayNotice]::IsWindowVisible($f.Handle)
            }
        })
        $headline.Text=$state.Title
        $detail.Text=$state.Detail
        Add-Type 'using System;using System.Runtime.InteropServices;public static class RelayNotice { [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr w,int cmd); [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr w); }'
        $f.add_Shown({
            # WScript launches PowerShell with SW_HIDE. The first ShowWindow may inherit it.
            [void][RelayNotice]::ShowWindow($f.Handle,4)
        })
        $timer.Start()
        try {[void]$f.ShowDialog()} finally {$timer.Dispose();$f.Dispose()}
    }).AddArgument($notice).AddArgument((Join-Path $PSScriptRoot 'Relay.ico'))
    $script:pending=$ui.BeginInvoke()
    for($i=0;$i -lt 80 -and !$notice.Ready -and !$pending.IsCompleted;$i++){Start-Sleep -Milliseconds 50}
    if(!$notice.Ready){throw '无法显示代理状态窗口，请运行 Check.cmd 检查。'}
}

function Stop-Feedback {
    if($script:notice){$notice.Done=$true}
    if($script:pending){
        [void]$pending.AsyncWaitHandle.WaitOne(1500)
        $ui.Dispose()
        $uiSpace.Dispose()
        $script:pending=$null
    }
}

function Complete-Feedback($Title,$Detail) {
    if(!$notice -or $pending.IsCompleted){
        [void](New-Object -ComObject WScript.Shell).Popup("$Title`n$Detail",4,'Codex 代理版',64)
    } else {
        $notice.Detail=$Detail
        $notice.Title=$Title
        Start-Sleep -Milliseconds 3200
    }
    Stop-Feedback
}

function Invoke-DesktopAction($Action) {
    switch ($Action) {
        'Launch' {
            $notice.Title='正在检查网络…'
            $notice.Detail="本机端口 $port · 网络通过后启动 Codex。"
            Test-Tunnel $proxy
            $notice.Title='正在启动 Codex…'
            Start-Desktop
            Complete-Feedback '已发送启动请求' "代理端口 $port · 若窗口迟迟未出现，请运行 Check.cmd 检查。"
        }
        {$_ -in 'Focus','Ask'} {
            $notice.Title='正在切回 Codex…'
            try {
                Show-CodexWindow
                $notice.Title='已切回 Codex'
                $notice.Detail="端口 $port · 检测到 $($links.Count) 条连接。需要刷新代理时，请先保存工作。"
            } catch {
                $notice.Title='Codex 已运行'
                $notice.Detail=$_.Exception.Message
            }
            if ($Action -eq 'Ask') {
                $notice.Detail="未检测到端口 $port 的活动连接。空闲时也可能出现这种情况。"
            }
            $notice.Until=[DateTime]::UtcNow.AddSeconds(8)
            $notice.Offer=$true
            while (!$pending.IsCompleted) {Start-Sleep -Milliseconds 100}
            Stop-Feedback
            if ($notice.Restart -eq $true) {
                if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'Restart-Codex.cmd') -PathType Leaf)) {throw '缺少 Restart-Codex.cmd，请检查启动器目录。'}
                Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -WorkingDirectory $PSScriptRoot -ArgumentList '/d /c .\Restart-Codex.cmd' -WindowStyle Normal
            }
        }
        default {throw '未知桌面操作。'}
    }
}

try {
    if ($Mode -eq 'Desktop') {Start-Feedback}
    $pkg=Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
    if (!$pkg) {throw '未找到 Microsoft Store 版 Codex。'}
    $exe=Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
    $aliasPath=Join-Path $env:LOCALAPPDATA ("Microsoft\WindowsApps\"+$pkg.PackageFamilyName+"\chatgpt-desktop.exe")
    if (!(Test-Path -LiteralPath $exe -PathType Leaf) -or !(Test-Path -LiteralPath $aliasPath -PathType Leaf)) {throw '商店版主程序或执行别名缺失。请用原入口启动。'}
    $setting=(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'port.txt') -Raw -Encoding UTF8).Trim()
    $system=$null
    if ($setting -eq 'auto') {$system=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'}
    $port=Resolve-Port $setting $system
    $proxy="http://127.0.0.1:$port"
    $owner=Get-ListenerOwner $port
    Write-Host "Codex $($pkg.Version)  |  $proxy  |  $($owner.ProcessName) PID $($owner.Id)"
    if ($Mode -eq 'Desktop') {$notice.Detail="检测到 $($owner.ProcessName) · 端口 $port，正在核对 Codex 连接。"}
    $info=New-LaunchInfo $aliasPath $proxy
    $session=(Get-Process -Id $PID).SessionId
    if ($Mode -eq 'Check') {
        $probe=New-LaunchInfo $aliasPath $proxy
        $probe.FileName=Join-Path $PSHOME 'powershell.exe'
        $probe.Arguments='-NoProfile -NonInteractive -Command "if ($env:HTTP_PROXY -ne '''+$proxy+''' -or $env:HTTPS_PROXY -ne $env:HTTP_PROXY -or $env:ALL_PROXY -ne $env:HTTP_PROXY -or $env:NO_PROXY -notlike ''*127.0.0.1*'') {exit 1}"'
        $test=[Diagnostics.Process]::Start($probe)
        $test.WaitForExit()
        if ($test.ExitCode -ne 0) {throw '子进程变量未通过验证。'}
        Write-Host '代理变量继承通过。'
        Test-Tunnel $proxy
        exit 0
    }
    if ($Mode -in 'Launch','Restart') {Test-Tunnel $proxy}
    if ($Mode -eq 'Launch') {Start-Desktop;exit 0}
    $rows=Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' OR Name='codex.exe' OR Name='codex-code-mode-host.exe'"
    $tree=@(Select-CodexTree $rows $exe $session (Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'))
    $targets=@(foreach ($row in $tree) {
        $p=Get-Process -Id $row.ProcessId -ErrorAction SilentlyContinue
        if ($p -and $p.Path -eq $row.ExecutablePath -and [Math]::Abs(($p.StartTime-$row.CreationDate).TotalMilliseconds) -lt 5) {
            [pscustomobject]@{Id=$p.Id;Ticks=$p.StartTime.Ticks;Path=$p.Path}
        }
    })
    if ($targets.Count -ne $tree.Count) {throw '进程列表发生变化，请稍后重试。'}
    Write-Host "已识别 $($targets.Count) 个 Codex 桌面及关联进程。"
    if ($Mode -in 'Verify','Desktop','DesktopPreview') {
        $links=@(Get-NetTCPConnection -State Established -RemoteAddress 127.0.0.1 -RemotePort $port -ErrorAction SilentlyContinue | Where-Object {$_.OwningProcess -in $targets.Id})
        if ($Mode -ne 'Verify') {
            $action=Get-DesktopAction $targets.Count $links.Count
            Write-Host "Desktop $action ($($links.Count) connections)"
            if ($Mode -eq 'Desktop') {Invoke-DesktopAction $action}
            exit 0
        }
        Write-Host "当前 Codex 到代理的 TCP 连接数 $($links.Count)。此数不能证明 WebSocket 正常。"
        exit 0
    }
    if ($Mode -eq 'Preview') {Write-Host '仅预览，未关闭或启动应用。';exit 0}
    if ($Mode -ne 'Restart') {throw '无效模式。'}
    Invoke-Restart $targets
    exit 0
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    if ($Mode -eq 'Desktop') {
        $reason=$_.Exception.Message
        Stop-Feedback
        [void](New-Object -ComObject WScript.Shell).Popup($reason,0,'Codex 代理版',65584)
        exit 3
    }
    exit 1
}
