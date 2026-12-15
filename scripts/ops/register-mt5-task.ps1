# ══════════════════════════════════════════════════════════════════
# register-mt5-task.ps1 — 注册/更新 MT5 桥用户交互会话计划任务
#
# MT5 终端 IPC 要求桥与已登录 Administrator 同会话；不能改为 SYSTEM/Session 0。
# 已存在任务：导出 XML，仅替换执行命令参数后 RegisterTaskObject 更新，
#             保留 InteractiveToken、登录触发器、失败重启等设置。
# 不存在任务：创建 Administrator 登录触发、最高权限、交互令牌任务。
# 不接受/不保存 Windows 密码；Administrator 保持登录（可断开 RDP，不可注销）。
# ══════════════════════════════════════════════════════════════════
param(
    [string]$TaskName = 'MT5BridgeA',
    [string]$RunnerPath = 'C:\deploy\scripts\win-mt5-bridge-runner.ps1',
    [string]$EnvFile = 'C:\deploy\deploy.env.server-baota-win',
    [string]$PackageDir = '',
    [string]$User = 'Administrator'
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
if (-not (Test-Path $RunnerPath)) { throw "runner 不存在: $RunnerPath" }
$RunnerPath = [IO.Path]::GetFullPath($RunnerPath)
$EnvFile = [IO.Path]::GetFullPath($EnvFile)
if (-not (Test-Path $EnvFile)) { throw "env 不存在: $EnvFile" }
$argString = '-NoProfile -ExecutionPolicy Bypass -File "' + $RunnerPath + '" -EnvFile "' + $EnvFile + '"'
if ($PackageDir) { $argString += ' -PackageDir "' + [IO.Path]::GetFullPath($PackageDir) + '"' }

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    $xml = Export-ScheduledTask -TaskName $TaskName
    $doc = [xml]$xml
    $ns = New-Object Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $exec = $doc.SelectSingleNode('/t:Task/t:Actions/t:Exec', $ns)
    if (-not $exec) { throw "任务 $TaskName 不是 Exec 动作，拒绝覆盖" }
    $exec.Command = 'powershell.exe'
    $exec.Arguments = $argString
    # XmlDocument 保存时会带 XML 声明；RegisterTask -Xml 接受 UTF-16 字符串。
    Register-ScheduledTask -TaskName $TaskName -Xml $doc.OuterXml -Force | Out-Null
    Write-Host "[OK] 已更新计划任务 $TaskName 的 runner 参数（保留原主体/触发器）"
} else {
    $userFull = if ($User.Contains('\')) { $User } else { "$env:COMPUTERNAME\$User" }
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argString
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userFull
    $principal = New-ScheduledTaskPrincipal -UserId $userFull -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "[OK] 已创建交互登录计划任务 $TaskName（$userFull）"
}
$task = Get-ScheduledTask -TaskName $TaskName
if ($task.Principal.LogonType -notin @('Interactive', 'InteractiveToken')) {
    throw "任务 $TaskName 不是 InteractiveToken，MT5 IPC 可能落入 Session 0"
}
Write-Host ("[OK] LogonType={0} RunLevel={1} State={2}" -f $task.Principal.LogonType, $task.Principal.RunLevel, $task.State)
