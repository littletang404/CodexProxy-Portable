$ErrorActionPreference='Stop'
$dir=$PSScriptRoot
$desktop=[Environment]::GetFolderPath('Desktop')
$link=Join-Path $desktop 'Codex 代理版.lnk'
$ico=Join-Path $dir 'Relay.ico'
$entry=Join-Path $dir 'Desktop.vbs'
$target=Join-Path $env:SystemRoot 'System32\wscript.exe'
$argsText='"'+$entry+'"'
foreach($file in @($target,$entry,$ico,(Join-Path $dir 'Portable.ps1'))){if(!(Test-Path -LiteralPath $file -PathType Leaf)){throw "缺少文件 $file"}}
$ws=New-Object -ComObject WScript.Shell
$lnk=$ws.CreateShortcut($link)
if((Test-Path -LiteralPath $link) -and ($lnk.TargetPath -ne $target -or $lnk.Arguments -ne $argsText)){throw '桌面已有其他同名快捷方式，已停止。'}
$lnk.TargetPath=$target
$lnk.Arguments=$argsText
$lnk.WorkingDirectory=$dir
$lnk.Description='使用本机代理启动 Codex，保留现有会话'
$lnk.IconLocation=$ico+',0'
$lnk.Save()
$check=$ws.CreateShortcut($link)
if($check.TargetPath -ne $target -or $check.Arguments -ne $argsText -or $check.WorkingDirectory -ne $dir -or $check.IconLocation.Replace(', ',',') -ne ($ico+',0')){throw '快捷方式回读校验失败'}
Write-Host "已验证 $link"
