if (!$env:SCOOP) {
    $scoopCmd = Get-Command scoop.ps1 -ErrorAction SilentlyContinue
    if ($scoopCmd) {
        $env:SCOOP = Split-Path (Split-Path $scoopCmd.Source -Parent) -Parent
    } else {
        $env:SCOOP = Join-Path $env:USERPROFILE 'scoop'
    }
}

if (!$env:SCOOP_HOME) {
    $env:SCOOP_HOME = Join-Path $env:SCOOP 'apps\scoop\current'
}

$scoopShims = Join-Path $env:SCOOP 'shims'
if ((Test-Path $scoopShims) -and $env:Path -notlike "*$scoopShims*") {
    $env:Path = "$scoopShims;$env:Path"
}

$checkver = Join-Path $env:SCOOP_HOME 'bin\checkver.ps1'
if (!(Test-Path $checkver)) {
    throw "Scoop checkver was not found at $checkver"
}

$dir = Join-Path $PSScriptRoot '..\bucket'
& $checkver -Dir $dir @args
