[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('pre', 'post', 'uninstall')]
    [string] $Phase,

    [Parameter(Mandatory = $true)]
    [string] $PackageDir
)

$ErrorActionPreference = 'Stop'
$PackageDir = [IO.Path]::GetFullPath($PackageDir)
$taskName = 'GeminiWorkspace'
$statePath = Join-Path ([IO.Path]::GetTempPath()) 'gemini-workspace-scoop-state.json'

function Get-GeminiWorkspaceProcesses {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -eq 'node.exe' -and $_.CommandLine -match 'gemini-workspace' -and $_.CommandLine -match 'dist[/\\]cli\.js\s+serve') -or
        ($_.Name -eq 'wscript.exe' -and $_.CommandLine -match 'gemini-workspace' -and $_.CommandLine -match 'start-hidden\.vbs')
    })
}

function Stop-GeminiWorkspaceService {
    $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq 'Running') {
        & schtasks.exe /end /tn "\$taskName" 2>$null | Out-Null
        Start-Sleep -Milliseconds 1200
    }

    $procs = Get-GeminiWorkspaceProcesses
    foreach ($p in $procs) {
        try {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        } catch {
            # ignore already exited
        }
    }
    if ($procs.Count -gt 0) {
        Start-Sleep -Milliseconds 800
    }
}

function Resolve-NodeExe {
    $scoopNode = 'D:\Programs\Scoop\apps\nodejs-lts\current\node.exe'
    if (Test-Path -LiteralPath $scoopNode -PathType Leaf) {
        return $scoopNode
    }
    $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'node.exe not found. Ensure nodejs-lts is installed.'
}

if ($Phase -eq 'pre') {
    $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
    $wasRunning = ($null -ne $task -and $task.State -eq 'Running') -or ((Get-GeminiWorkspaceProcesses).Count -gt 0)
    @{ wasRunning = $wasRunning } | ConvertTo-Json -Compress | Set-Content -LiteralPath $statePath -Encoding UTF8
    Stop-GeminiWorkspaceService
    return
}

if ($Phase -eq 'uninstall') {
    Stop-GeminiWorkspaceService
    if (Test-Path -LiteralPath $statePath) {
        Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
    }
    return
}

if ($Phase -eq 'post') {
    $nodeExe = Resolve-NodeExe
    $vbsPath = Join-Path $PackageDir 'start-hidden.vbs'
    if (!(Test-Path -LiteralPath $vbsPath -PathType Leaf)) {
        throw "Missing launcher script: $vbsPath"
    }

    # Verify config, auth.json, skills, and MCP tools before starting daemon
    Push-Location $PackageDir
    try {
        & $nodeExe --import ./bin/silence-sqlite-warning.js ./dist/cli.js doctor
        if ($LASTEXITCODE -ne 0) {
            throw "gemini-workspace doctor failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }

    # Point \GeminiWorkspace scheduled task to Scoop's stable current directory
    $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($task) {
        $action = New-ScheduledTaskAction `
            -Execute 'C:\Windows\System32\wscript.exe' `
            -Argument "//B //Nologo `"$vbsPath`"" `
            -WorkingDirectory $PackageDir
        Set-ScheduledTask -TaskName $taskName -TaskPath '\' -Action $action -ErrorAction Stop | Out-Null
    }

    $shouldStart = $null -ne $task
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            if ($null -ne $state.wasRunning) {
                $shouldStart = [bool]$state.wasRunning -or ($null -ne $task)
            }
        } catch {
            # keep default
        } finally {
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        }
    }

    if ($shouldStart -and $task) {
        & schtasks.exe /run /tn "\$taskName" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to start scheduled task \$taskName (exit code $LASTEXITCODE)"
        }
        Start-Sleep -Seconds 2
        $updatedTask = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
        if ($updatedTask -and $updatedTask.State -ne 'Running') {
            Write-Warning "Scheduled task \$taskName state is $($updatedTask.State) after start."
        }
    }
}
