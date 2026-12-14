$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$admin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if(-not $admin){
    try{
        Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "'+$PSCommandPath+'"') -Verb RunAs
    }catch{Write-Host ('未获得管理员权限：'+$_.Exception.Message);[void](Read-Host '按回车关闭')}
    return
}
try{
    $old=Join-Path $env:USERPROFILE 'Scripts\UpdateScan\Check-Updates.ps1'
    $new=Join-Path $root 'Check-Updates.ps1'
    if(-not(Test-Path -LiteralPath $new)){throw '缺少新版扫描脚本。'}
    $backup=Join-Path $root ('task-backup-'+(Get-Date -Format 'yyyyMMdd-HHmmss'))
    [void][IO.Directory]::CreateDirectory($backup)
    $changed=0
    foreach($task in @(Get-ScheduledTask -TaskName '*UpdateScan*')){
        if(-not @($task.Actions|Where-Object {$_.Arguments -like ('*'+$old+'*')}).Count){continue}
        Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath | Set-Content -LiteralPath (Join-Path $backup ($task.TaskName+'.xml')) -Encoding Unicode
        $actions=@()
        foreach($action in $task.Actions){
            if($action.Arguments -like ('*'+$old+'*')){
                $actions+=New-ScheduledTaskAction -Execute $action.Execute -Argument $action.Arguments.Replace($old,$new) -WorkingDirectory $root
            }else{$actions+=$action}
        }
        Set-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Action $actions | Out-Null
        $verify=Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath
        if(@($verify.Actions|Where-Object {$_.Arguments -like ('*'+$old+'*')}).Count){throw '计划任务仍引用旧路径，迁移未通过验证。'}
        $changed++
        Write-Host ('已迁移：'+$task.TaskName+'；原运行时间、触发器和自动安装参数保留。')
    }
    if($changed -eq 0){Write-Host '没有找到仍调用旧目录的更新任务。'}
    Write-Host '请关闭旧版更新工具，再双击桌面 UpdateScan 扫描和重试。'
    Write-Host ('任务备份：'+$backup)
}catch{Write-Host ('迁移未完成：'+$_.Exception.Message)}
[void](Read-Host '按回车关闭')
