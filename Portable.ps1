param([ValidateSet('Check','Launch','Verify','Preview','Restart','Stop','Desktop','DesktopPreview')][string]$Mode='Check')
$ErrorActionPreference='Stop'

# ---------------------------------------------------------------- 代理端口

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
    $all=@(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    $v4=@($all | Where-Object {$_.LocalAddress -in '127.0.0.1','0.0.0.0'} | Select-Object -ExpandProperty OwningProcess -Unique)
    if ($v4.Count -eq 1) {return Get-Process -Id $v4[0]}
    if ($v4.Count -gt 1) {throw "本机端口 $Port 同时被多个进程监听（PID $($v4 -join ', ')），请检查代理软件。"}
    if ($all.Count) {throw "端口 $Port 只在 IPv6 地址上监听，而 Codex 使用 127.0.0.1。请在代理软件中开启 IPv4 监听。"}
    throw "本机端口 $Port 没有程序在监听。请确认代理软件已启动、端口填写正确。"
}

# 返回 $true/$false，由调用方决定失败时是否继续。
function Test-Tunnel($Proxy,[int]$Attempts=2,[int]$MaxTime=10) {
    $curl=Join-Path $env:SystemRoot 'System32\curl.exe'
    if (!(Test-Path -LiteralPath $curl)) {throw '系统缺少 curl.exe，无法执行代理自检。'}
    $connect=[Math]::Min(6,$MaxTime)
    for ($attempt=1;$attempt -le $Attempts;$attempt++) {
        $result=& $curl -q --proxy $Proxy --noproxy 'localhost,127.0.0.1' --connect-timeout $connect --max-time $MaxTime -sS -o NUL -w '%{http_connect}/%{http_code}' 'https://chatgpt.com/backend-api/codex/responses'
        if ($LASTEXITCODE -eq 0 -and $result -match '^200/(200|401|405)$') {
            Write-Host "HTTPS 通过 ($result)，未验证登录及 WebSocket。"
            return $true
        }
        Write-Host "第 $attempt 次代理检查未通过 ($result)。" -ForegroundColor Yellow
    }
    return $false
}

# ---------------------------------------------------------------- 启动参数

# 与原版入口使用同一个资料目录（同一把单实例锁），避免两套 Codex 同时运行。
function Get-ProfileDir($Pkg) {
    $name='Codex'
    $ini=Join-Path $Pkg.InstallLocation 'app\resources\owl-app.ini'
    if (Test-Path -LiteralPath $ini -PathType Leaf) {
        foreach ($line in (Get-Content -LiteralPath $ini -Encoding UTF8)) {
            if ($line -match '^\s*UserDataDirectoryName\s*=\s*(.+?)\s*$' -and $Matches[1] -notmatch '[\\/:*?"<>|]') {$name=$Matches[1];break}
        }
    }
    Join-Path $env:APPDATA ('Codex\web\'+$name)
}

function New-LaunchInfo($AliasPath,$Proxy,$ProfileDir) {
    $info=New-Object System.Diagnostics.ProcessStartInfo
    $info.UseShellExecute=$false
    $info.WorkingDirectory=$env:USERPROFILE
    $info.FileName=$AliasPath
    # --proxy-server 让界面进程也固定走代理，不依赖系统代理开关。
    $info.Arguments=('--user-data-dir="{0}" --proxy-server="{1}"' -f $ProfileDir,$Proxy)
    foreach ($name in 'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY') {$info.EnvironmentVariables[$name]=$Proxy}
    $exclude=@('localhost','127.0.0.1','::1','[::1]')+@($env:NO_PROXY -split ',')
    $info.EnvironmentVariables['NO_PROXY']=(($exclude | ForEach-Object {$_.Trim()} | Where-Object {$_} | Select-Object -Unique) -join ',')
    return $info
}

# ---------------------------------------------------------------- 进程识别

function Test-AppExe($Row) {
    $Row.Name -eq 'ChatGPT.exe' -and [string]$Row.ExecutablePath -like '*\WindowsApps\OpenAI.Codex_*\app\ChatGPT.exe'
}

# 只有父进程仍在、且比子进程更早创建时才算"活着的父进程"（防 PID 复用）。
function Get-LiveParent($Map,$Row) {
    $parent=$Map[[int]$Row.ParentProcessId]
    if ($parent -and $parent.CreationDate -le $Row.CreationDate) {return $parent}
}

# 父进程已消失的桌面后台进程。只认桌面版特有的启动参数，避免误杀用户自己运行的 codex CLI。
function Test-OrphanHelper($Row) {
    $path=[string]$Row.ExecutablePath
    if (!$path -or !$path.StartsWith($script:codexHome,[StringComparison]::OrdinalIgnoreCase)) {return $false}
    $cmd=[string]$Row.CommandLine
    switch ($Row.Name) {
        'codex.exe' {return $cmd -match '\s(app-server|exec-server)(\s|$)'}
        'codex-code-mode-host.exe' {return $cmd -match '--listen'}
        'codex-computer-use-swift.exe' {return $cmd -match '--parent-pid'}
        'node_repl.exe' {return $path -like ($script:codexHome+'runtimes\*')}
    }
    return $false
}

function Get-MainInfo($Row) {
    $cmd=[string]$Row.CommandLine
    $kind='Foreign'; $mainPort=$null; $dir=$script:profileDir
    if ($cmd -match '--proxy-server="?http://127\.0\.0\.1:([0-9]+)') {$kind='Proxy';$mainPort=[int]$Matches[1]}
    elseif ($cmd -match 'chatgpt-desktop\.exe"?\s*$') {$kind='Legacy'}
    if ($cmd -match '--user-data-dir="([^"]+)"') {$dir=$Matches[1]}
    elseif ($cmd -match '--user-data-dir=(\S+)') {$dir=$Matches[1]}
    elseif ($kind -eq 'Legacy') {$dir=Join-Path $env:APPDATA 'Codex\web\chatgpt-desktop'}
    [pscustomobject]@{Kind=$kind;Port=$mainPort;Profile=$dir.TrimEnd('\')}
}

# 收集当前会话中属于 Codex 桌面版的全部进程：主程序 + 所有后代 + 孤儿后台进程。
function Get-CodexProcesses {
    $map=@{}
    foreach ($row in @(Get-CimInstance Win32_Process)) {$map[[int]$row.ProcessId]=$row}
    $role=@{}
    foreach ($row in $map.Values) {
        if ($row.SessionId -ne $script:session) {continue}
        $id=[int]$row.ProcessId
        $parent=Get-LiveParent $map $row
        if (Test-AppExe $row) {
            if ($parent -and (Test-AppExe $parent)) {continue}
            if ([string]$row.CommandLine -match '\s--type=') {$role[$id]='残留界面进程'} else {$role[$id]='主程序'}
        } elseif (!$parent -and (Test-OrphanHelper $row)) {
            $role[$id]='残留后台进程'
        }
    }
    do {
        $before=$role.Count
        foreach ($row in $map.Values) {
            $id=[int]$row.ProcessId
            if ($row.SessionId -ne $script:session -or $role.ContainsKey($id)) {continue}
            $parent=Get-LiveParent $map $row
            if ($parent -and $role.ContainsKey([int]$parent.ProcessId)) {$role[$id]='子进程'}
        }
    } while ($role.Count -gt $before)
    foreach ($id in $role.Keys) {
        $row=$map[$id]
        $main=$null
        if ($role[$id] -eq '主程序') {$main=Get-MainInfo $row}
        [pscustomobject]@{
            Id=$id; ParentId=[int]$row.ParentProcessId; Name=$row.Name; Role=$role[$id]
            Path=[string]$row.ExecutablePath; Created=$row.CreationDate; IsMain=[bool]$main; Main=$main
        }
    }
}

function Show-Processes($Procs) {
    $Procs | Sort-Object Created | Select-Object Id,@{n='父PID';e={$_.ParentId}},Name,Role,@{n='启动方式';e={
        if ($_.Main) {switch ($_.Main.Kind) {'Proxy' {"代理版 端口 $($_.Main.Port)"} 'Legacy' {'旧版代理启动器'} default {'原版入口（未走代理）'}}}
    }} | Format-Table -AutoSize | Out-Host
}

# None / Residue / Proxied / Duplicate / Stale / Foreign
function Get-InstanceState($Procs) {
    $mains=@($Procs | Where-Object IsMain)
    if (!@($Procs).Count) {return 'None'}
    if (!$mains.Count) {return 'Residue'}
    if ($mains.Count -gt 1) {return 'Duplicate'}
    $m=$mains[0].Main
    if ($m.Kind -eq 'Proxy' -and $m.Port -eq $script:port -and $m.Profile -eq $script:profileDir.TrimEnd('\')) {return 'Proxied'}
    if ($m.Kind -eq 'Foreign') {return 'Foreign'}
    return 'Stale'
}

function Get-StateMessage($State,$Procs) {
    switch ($State) {
        'Duplicate' {"同时运行着 $(@($Procs | Where-Object IsMain).Count) 个 Codex，会互相抢占数据并导致反复重连。"}
        'Foreign' {'当前 Codex 不是代理版启动的（如开始菜单、通知或开机自启），后台不会走代理。'}
        'Stale' {'当前 Codex 用的是旧代理端口或旧资料目录。'}
        'Residue' {'发现上次未退出干净的 Codex 后台进程。'}
        default {''}
    }
}

# ---------------------------------------------------------------- 退出

function ConvertTo-Target($Procs) {
    foreach ($item in @($Procs)) {
        $p=Get-Process -Id $item.Id -ErrorAction SilentlyContinue
        if (!$p) {continue}
        try {$start=$p.StartTime;$path=$p.Path} catch {continue}
        if ($path -ne $item.Path -or [Math]::Abs(($start-$item.Created).TotalSeconds) -ge 1) {continue}
        [pscustomobject]@{Id=$p.Id;Ticks=$start.Ticks;FileTime=$start.ToFileTime();Path=$path;Name=$item.Name;IsMain=$item.IsMain}
    }
}

function Get-Remaining($Targets) {
    foreach ($item in @($Targets)) {
        $proc=Get-Process -Id $item.Id -ErrorAction SilentlyContinue
        if (!$proc) {continue}
        try {if ($proc.StartTime.Ticks -eq $item.Ticks -and $proc.Path -eq $item.Path) {$proc}} catch {}
    }
}

function Wait-ForExit($Targets,$Seconds) {
    $timer=[Diagnostics.Stopwatch]::StartNew()
    do {
        $left=@(Get-Remaining $Targets)
        if (!$left.Count) {return}
        Start-Sleep -Milliseconds 300
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    Get-Remaining $Targets
}

function Stop-Targets($Targets) {
    foreach ($proc in @(Get-Remaining $Targets)) {
        try {$proc.Kill()} catch {if (!$proc.HasExited) {Write-Host "无法结束 PID $($proc.Id)：$($_.Exception.Message)" -ForegroundColor Yellow}}
    }
}

$rmSource=@'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class CodexRm {
    [StructLayout(LayoutKind.Sequential)]
    public struct RM_UNIQUE_PROCESS { public int dwProcessId; public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime; }
    [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)] static extern int RmStartSession(out uint handle, int flags, StringBuilder key);
    [DllImport("rstrtmgr.dll")] static extern int RmEndSession(uint handle);
    [DllImport("rstrtmgr.dll", CharSet=CharSet.Unicode)] static extern int RmRegisterResources(uint handle, uint nFiles, string[] files, uint nApps, RM_UNIQUE_PROCESS[] apps, uint nServices, string[] services);
    [DllImport("rstrtmgr.dll")] static extern int RmShutdown(uint handle, uint flags, IntPtr callback);
    public static int Shutdown(int[] ids, long[] startTimes) {
        uint h; StringBuilder key = new StringBuilder(64);
        int rc = RmStartSession(out h, 0, key);
        if (rc != 0) return rc;
        try {
            RM_UNIQUE_PROCESS[] apps = new RM_UNIQUE_PROCESS[ids.Length];
            for (int i = 0; i < ids.Length; i++) {
                apps[i].dwProcessId = ids[i];
                apps[i].ProcessStartTime.dwLowDateTime = (int)(startTimes[i] & 0xFFFFFFFF);
                apps[i].ProcessStartTime.dwHighDateTime = (int)(startTimes[i] >> 32);
            }
            rc = RmRegisterResources(h, 0, null, (uint)apps.Length, apps, 0, null);
            if (rc != 0) return rc;
            return RmShutdown(h, 0, IntPtr.Zero);
        } finally { RmEndSession(h); }
    }
}
'@

# 用 Windows Restart Manager 模拟"系统要注销"，让 Codex 自己保存并退出；托盘里的也能关掉。
function Invoke-GracefulExit($Mains,[int]$Seconds) {
    if (!('CodexRm' -as [type])) {Add-Type -TypeDefinition $rmSource}
    $ps=[PowerShell]::Create()
    [void]$ps.AddScript({param($ids,$times) [CodexRm]::Shutdown($ids,$times)}).AddArgument([int[]]@($Mains | ForEach-Object Id)).AddArgument([long[]]@($Mains | ForEach-Object FileTime))
    $handle=$ps.BeginInvoke()
    $left=@(Wait-ForExit $Mains $Seconds)
    if ($left.Count) {
        # 兜底：对可见窗口再发一次关闭请求。
        foreach ($proc in $left) {if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {[void]$proc.CloseMainWindow()}}
        $left=@(Wait-ForExit $Mains 3)
    }
    if ($handle.IsCompleted) {$ps.Dispose()}
}

function Wait-ProfileUnlocked($Dir,[int]$Seconds) {
    $lock=Join-Path $Dir 'lockfile'
    $timer=[Diagnostics.Stopwatch]::StartNew()
    do {
        if (!(Test-Path -LiteralPath $lock)) {return}
        try {([IO.File]::Open($lock,'Open','ReadWrite','None')).Dispose();return} catch {}
        Start-Sleep -Milliseconds 250
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    Write-Host "资料目录仍被占用：$Dir" -ForegroundColor Yellow
}

function Confirm-ForceExit {
    Write-Host 'Codex 没有响应退出请求。强制退出可能中断任务、丢失未保存内容。' -ForegroundColor Yellow
    (Read-Host '确认已保存并强制结束？输入 Y 确认，直接回车取消') -eq 'Y'
}

# 清理不含主程序的残留进程；多轮扫描，收尾临死前派生的子进程。
function Clear-Residue([datetime]$Since) {
    for ($round=0;$round -lt 4;$round++) {
        $rest=@(Get-CodexProcesses)
        if (!$rest.Count) {return $true}
        if (@($rest | Where-Object {$_.IsMain -and $_.Created -gt $Since}).Count) {
            Write-Host '检测到刚刚新启动的 Codex，已停止清理。' -ForegroundColor Yellow
            return $false
        }
        if ($round -eq 0) {Write-Host "正在清理 $($rest.Count) 个残留进程…"}
        $targets=@(ConvertTo-Target $rest)
        Stop-Targets $targets
        [void](Wait-ForExit $targets 3)
        Start-Sleep -Milliseconds 500
    }
    return !@(Get-CodexProcesses).Count
}

function Stop-Codex([switch]$Interactive) {
    $since=Get-Date
    $procs=@(Get-CodexProcesses)
    if (!$procs.Count) {Write-Host '没有发现 Codex 进程。';return $true}
    Write-Host "发现 $($procs.Count) 个 Codex 进程："
    Show-Processes $procs
    $profiles=@(@($procs | Where-Object IsMain | ForEach-Object {$_.Main.Profile})+$script:profileDir | Select-Object -Unique)
    $mains=@(ConvertTo-Target @($procs | Where-Object IsMain))
    if ($mains.Count) {
        Write-Host '正在请求 Codex 正常退出（最多约 15 秒）…'
        Invoke-GracefulExit $mains 12
        $left=@(Get-Remaining $mains)
        if ($left.Count) {
            if (!$Interactive -or !(Confirm-ForceExit)) {Write-Host '已取消，Codex 保持运行。';return $false}
            Stop-Targets $mains
            if (@(Wait-ForExit $mains 5).Count) {throw 'Codex 主程序无法结束。'}
        } else {
            Write-Host 'Codex 主程序已正常退出。'
        }
        # 主程序退出后，子进程通常会自己结束，先等一下再清理。
        [void](Wait-ForExit @(ConvertTo-Target $procs) 3)
    }
    if (!(Clear-Residue $since)) {throw '仍有 Codex 进程未退出，请稍后重试。'}
    foreach ($dir in $profiles) {Wait-ProfileUnlocked $dir 8}
    Write-Host 'Codex 已完全退出。' -ForegroundColor Green
    return $true
}

# ---------------------------------------------------------------- 启动

function Start-Desktop {
    if ((Get-ListenerOwner $port).Id -ne $owner.Id) {throw '代理进程已改变，请重试。'}
    $procs=@(Get-CodexProcesses)
    $state=Get-InstanceState $procs
    if ($state -eq 'Proxied') {
        # 同一资料目录的第二次启动会交给已运行的实例，相当于"显示窗口"。
        [void][Diagnostics.Process]::Start($info)
        Write-Host '代理版 Codex 已在运行，已请求显示窗口。'
        return
    }
    if ($state -ne 'None' -and $state -ne 'Residue') {
        throw ((Get-StateMessage $state $procs)+'请保存工作后使用 Restart-Codex.cmd。')
    }
    if ($state -eq 'Residue') {
        Write-Host (Get-StateMessage $state $procs)
        if (!(Clear-Residue (Get-Date))) {throw '残留进程未能清理，请运行 Stop-Codex.cmd。'}
    }
    Wait-ProfileUnlocked $profileDir 5
    $app=[Diagnostics.Process]::Start($info)
    Write-Host "启动请求已发送，PID $($app.Id)。"
}

# ---------------------------------------------------------------- 桌面状态窗口

function Show-CodexWindow {
    $ids=@($procs | Where-Object IsMain | ForEach-Object Id)
    $window=@(Get-Process -Id $ids -ErrorAction SilentlyContinue | Where-Object {$_.MainWindowHandle -ne [IntPtr]::Zero}) | Select-Object -First 1
    if (!$window) {
        if (!@($procs | Where-Object {$_.IsMain -and $_.Main.Profile -eq $profileDir.TrimEnd('\')}).Count) {
            throw 'Codex 正在后台运行，未找到窗口。请点击托盘图标，或使用 Restart-Codex.cmd。'
        }
        # 窗口在托盘：再次启动同一资料目录，由已运行的实例显示窗口。
        [void][Diagnostics.Process]::Start($info)
        for ($i=0;$i -lt 15 -and !$window;$i++) {
            Start-Sleep -Milliseconds 200
            $window=@(Get-Process -Id $ids -ErrorAction SilentlyContinue | Where-Object {$_.MainWindowHandle -ne [IntPtr]::Zero}) | Select-Object -First 1
        }
        if (!$window) {throw '已请求显示窗口，若未出现请点击托盘图标。'}
    }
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
                if ($state.RestartText) {$restart.Text=$state.RestartText}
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

function Get-DesktopAction($State,$Connections) {
    switch ($State) {
        {$_ -in 'None','Residue'} {return 'Launch'}
        'Proxied' {if ($Connections) {return 'Focus'} else {return 'Ask'}}
        default {return 'Fix'}
    }
}

function Invoke-DesktopAction($Action) {
    switch ($Action) {
        'Launch' {
            $notice.Title='正在检查网络…'
            $notice.Detail="本机端口 $port · 检查后启动 Codex。"
            $ok=Test-Tunnel $proxy 1 6
            $notice.Title='正在启动 Codex…'
            if ($state -eq 'Residue') {$notice.Detail='正在清理上次未退出干净的后台进程…'}
            Start-Desktop
            $extra=''
            if (!$ok) {$extra=' 网络检查未通过，若连不上请检查节点。'}
            Complete-Feedback '已发送启动请求' "代理端口 $port。$extra"
        }
        {$_ -in 'Focus','Ask','Fix'} {
            $notice.Title='正在切回 Codex…'
            $shown=$true; $err=''
            try {Show-CodexWindow} catch {$shown=$false; $err=$_.Exception.Message}
            switch ($Action) {
                'Focus' {$notice.Title='已切回 Codex'; $notice.Detail="端口 $port · 检测到 $($links.Count) 条代理连接。"}
                'Ask' {$notice.Title='已切回 Codex'; $notice.Detail="未检测到端口 $port 的活动连接，空闲时也可能如此。"}
                'Fix' {
                    $notice.Title='建议重启为代理版'
                    $notice.Detail=Get-StateMessage $state $procs
                    $notice.RestartText='重启为代理版'
                }
            }
            if (!$shown -and $Action -ne 'Fix') {$notice.Title='Codex 已运行'; $notice.Detail=$err}
            $notice.Until=[DateTime]::UtcNow.AddSeconds(10)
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

# ---------------------------------------------------------------- 主流程

try {
    if ($Mode -eq 'Desktop') {Start-Feedback}
    $pkg=Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
    if (!$pkg) {throw '未找到 Microsoft Store 版 Codex。'}
    $exe=Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
    $aliasPath=Join-Path $env:LOCALAPPDATA ("Microsoft\WindowsApps\"+$pkg.PackageFamilyName+"\chatgpt-desktop.exe")
    if (!(Test-Path -LiteralPath $exe -PathType Leaf) -or !(Test-Path -LiteralPath $aliasPath -PathType Leaf)) {throw '商店版主程序或执行别名缺失。请用原入口启动。'}
    $session=(Get-Process -Id $PID).SessionId
    $codexHome=(Join-Path $env:LOCALAPPDATA 'OpenAI\Codex').TrimEnd('\')+'\'
    $profileDir=Get-ProfileDir $pkg

    # Stop 不需要代理，代理软件关了也能用。
    if ($Mode -eq 'Stop') {
        if (Stop-Codex -Interactive) {exit 0}
        exit 1
    }

    $setting=(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'port.txt') -Raw -Encoding UTF8).Trim()
    $system=$null
    if ($setting -eq 'auto') {$system=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'}
    $port=Resolve-Port $setting $system
    $proxy="http://127.0.0.1:$port"
    $owner=Get-ListenerOwner $port
    Write-Host "Codex $($pkg.Version)  |  $proxy  |  $($owner.ProcessName) PID $($owner.Id)"
    Write-Host "资料目录 $profileDir"
    if ($Mode -eq 'Desktop') {$notice.Detail="检测到 $($owner.ProcessName) · 端口 $port，正在核对 Codex。"}
    $info=New-LaunchInfo $aliasPath $proxy $profileDir

    if ($Mode -eq 'Check') {
        $probe=New-LaunchInfo $aliasPath $proxy $profileDir
        $probe.FileName=Join-Path $PSHOME 'powershell.exe'
        $probe.Arguments='-NoProfile -NonInteractive -Command "if ($env:HTTP_PROXY -ne '''+$proxy+''' -or $env:HTTPS_PROXY -ne $env:HTTP_PROXY -or $env:ALL_PROXY -ne $env:HTTP_PROXY -or $env:NO_PROXY -notlike ''*127.0.0.1*'') {exit 1}"'
        $test=[Diagnostics.Process]::Start($probe)
        $test.WaitForExit()
        if ($test.ExitCode -ne 0) {throw '子进程变量未通过验证。'}
        Write-Host '代理变量继承通过。'
        $procs=@(Get-CodexProcesses)
        $state=Get-InstanceState $procs
        if ($procs.Count) {Show-Processes $procs}
        $msg=Get-StateMessage $state $procs
        if ($msg) {Write-Host $msg -ForegroundColor Yellow}
        if (!(Test-Tunnel $proxy 2 10)) {throw '未通过 HTTPS 检查，请核对节点、规则和端口类型。'}
        exit 0
    }
    if ($Mode -eq 'Restart') {
        if (!(Test-Tunnel $proxy 2 10)) {throw '未通过 HTTPS 检查。未关闭 Codex，请核对节点、规则和端口类型。'}
        if (!(Stop-Codex -Interactive)) {exit 1}
        Start-Desktop
        exit 0
    }
    if ($Mode -eq 'Launch') {
        if (!(Test-Tunnel $proxy 1 6)) {Write-Host '网络检查未通过，仍尝试启动。' -ForegroundColor Yellow}
        Start-Desktop
        exit 0
    }

    $procs=@(Get-CodexProcesses)
    $state=Get-InstanceState $procs
    Write-Host "已识别 $($procs.Count) 个 Codex 进程，状态 $state。"
    if ($Mode -eq 'Preview') {
        if ($procs.Count) {Show-Processes $procs}
        $msg=Get-StateMessage $state $procs
        if ($msg) {Write-Host $msg -ForegroundColor Yellow}
        Write-Host '仅预览，未关闭或启动应用。'
        exit 0
    }
    $ids=@($procs | ForEach-Object Id)
    $conns=@(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object {$_.OwningProcess -in $ids})
    $links=@($conns | Where-Object {$_.RemoteAddress -eq '127.0.0.1' -and $_.RemotePort -eq $port})
    if ($Mode -in 'Desktop','DesktopPreview') {
        $action=Get-DesktopAction $state $links.Count
        Write-Host "Desktop $action ($($links.Count) connections)"
        if ($Mode -eq 'Desktop') {Invoke-DesktopAction $action}
        exit 0
    }
    # Verify：逐个进程列出代理连接和直连外网的连接，直连说明该进程没走代理。
    if ($procs.Count) {Show-Processes $procs}
    $byProc=foreach ($p in $procs) {
        $mine=@($conns | Where-Object OwningProcess -eq $p.Id)
        if (!$mine.Count) {continue}
        $direct=@($mine | Where-Object {$_.RemoteAddress -notmatch '^(127\.|::1$|0\.0\.0\.0$|::$)'})
        [pscustomobject]@{Id=$p.Id;Name=$p.Name;'代理连接'=@($mine | Where-Object {$_.RemoteAddress -eq '127.0.0.1' -and $_.RemotePort -eq $port}).Count;'直连外网'=$direct.Count;'直连目标'=(($direct | ForEach-Object {"$($_.RemoteAddress):$($_.RemotePort)"} | Select-Object -Unique -First 3) -join ' ')}
    }
    if ($byProc) {$byProc | Format-Table -AutoSize | Out-Host}
    Write-Host "Codex 到代理的 TCP 连接数 $($links.Count)。此数不能证明 WebSocket 正常。"
    $msg=Get-StateMessage $state $procs
    if ($msg) {Write-Host $msg -ForegroundColor Yellow}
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
