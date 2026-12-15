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
$taskName = '\GeminiWorkspace'
$statePath = Join-Path ([IO.Path]::GetTempPath()) 'gemini-workspace-scoop-state.json'

function Test-IsAdmin {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Resolve-StablePackageDir {
    param([string] $Dir)

    $full = [IO.Path]::GetFullPath($Dir).TrimEnd('\')
    if ((Split-Path -Leaf $full) -ieq 'current') {
        return $full
    }
    $parent = Split-Path -Parent $full
    if ($parent) {
        $currentDir = Join-Path $parent 'current'
        if (Test-Path -LiteralPath $currentDir -PathType Container) {
            return $currentDir
        }
    }
    return $full
}

function Get-TaskInfo {
    $out = & schtasks.exe /query /tn $taskName /fo LIST 2>$null
    if ($LASTEXITCODE -ne 0) {
        return @{ exists = $false; running = $false }
    }
    $text = ($out -join "`n")
    $running = $text -match '(?im)^Status:\s*Running\b' -or $text -match '(?m)^状态:\s*正在运行'
    return @{ exists = $true; running = $running }
}

function Get-GeminiWorkspaceProcesses {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -eq 'node.exe' -and $_.CommandLine -match 'silence-sqlite-warning\.js' -and $_.CommandLine -match 'dist[/\\]cli\.js\s+serve') -or
        ($_.Name -eq 'wscript.exe' -and $_.CommandLine -match 'gemini-workspace' -and $_.CommandLine -match 'start-hidden\.vbs')
    })
}

function Stop-GeminiWorkspaceService {
    $info = Get-TaskInfo
    if ($info.exists -and $info.running) {
        & schtasks.exe /end /tn $taskName 2>$null | Out-Null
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
    $scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
    $scoopNode = Join-Path $scoopRoot 'apps\nodejs-lts\current\node.exe'
    if (Test-Path -LiteralPath $scoopNode -PathType Leaf) {
        return $scoopNode
    }
    $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'node.exe not found. Ensure nodejs-lts is installed.'
}

function Update-TaskTarget {
    param([string] $TargetDir, [string] $VbsPath)

    $rawXml = (& schtasks.exe /query /tn $taskName /xml 2>$null) -join "`r`n"
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($rawXml)) {
        return $false
    }

    [xml]$doc = $rawXml
    $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $exec = $doc.SelectSingleNode('//t:Actions/t:Exec', $ns)
    if ($null -eq $exec) { return $false }

    $desiredArgs = "//B //Nologo `"$VbsPath`""
    if ($exec.Command -eq 'C:\Windows\System32\wscript.exe' -and
        $exec.Arguments -eq $desiredArgs -and
        $exec.WorkingDirectory -eq $TargetDir) {
        return $true
    }

    $exec.Command = 'C:\Windows\System32\wscript.exe'
    $exec.Arguments = $desiredArgs
    $exec.WorkingDirectory = $TargetDir

    $tmpXml = Join-Path ([IO.Path]::GetTempPath()) 'gemini-workspace-task-update.xml'
    try {
        $doc.Save($tmpXml)
        & schtasks.exe /create /tn $taskName /xml $tmpXml /f 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            if (-not (Test-IsAdmin)) {
                Write-Warning "Skipping scheduled task $taskName update (exit code $LASTEXITCODE): task requires Administrator privileges."
                return $true
            }
            throw "Failed to update scheduled task $taskName (exit code $LASTEXITCODE)"
        }
    } finally {
        Remove-Item -LiteralPath $tmpXml -Force -ErrorAction SilentlyContinue
    }
    return $true
}

if ($Phase -eq 'pre') {
    $info = Get-TaskInfo
    $wasRunning = $info.running -or ((Get-GeminiWorkspaceProcesses).Count -gt 0)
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
    $stableDir = Resolve-StablePackageDir -Dir $PackageDir
    $vbsPath = Join-Path $stableDir 'start-hidden.vbs'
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

    $taskExists = Update-TaskTarget -TargetDir $stableDir -VbsPath $vbsPath

    $shouldStart = $taskExists
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            if ($null -ne $state.wasRunning) {
                $shouldStart = [bool]$state.wasRunning -or $taskExists
            }
        } catch {
            # keep default
        } finally {
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        }
    }

    if ($shouldStart -and $taskExists) {
        if (-not (Test-IsAdmin) -and (Get-GeminiWorkspaceProcesses).Count -gt 0) {
            Write-Warning "New version installed to $stableDir, but the running elevated $taskName service could not be restarted without Administrator privileges. Restart $taskName as Administrator or on next logon."
            return
        }
        & schtasks.exe /run /tn $taskName 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            if (-not (Test-IsAdmin)) {
                Write-Warning "New version installed to $stableDir, but starting elevated task $taskName requires Administrator privileges (exit code $LASTEXITCODE)."
                return
            }
            throw "Failed to start scheduled task $taskName (exit code $LASTEXITCODE)"
        }
        Start-Sleep -Seconds 2
        $after = Get-TaskInfo
        if (-not $after.running) {
            Write-Warning "Scheduled task $taskName is not Running after start."
        }
    }
}
