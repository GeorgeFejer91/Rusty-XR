#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Serial,
    [string]$OutDir = (Join-Path (Get-Location) "quest-camera-metadata"),
    [string]$Adb = "adb",
    [string]$BrokerPackage = "com.example.rustyxr.broker",
    [string]$BrokerActivity = ".BrokerStartActivity",
    [int]$BrokerPort = 8765,
    [switch]$SkipBroker,
    [switch]$RunBrokerAppCameraProbe,
    [switch]$Zip
)

$ErrorActionPreference = "Stop"

function Write-CommandOutput {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [scriptblock]$Command
    )
    try {
        & $Command 2>&1 | Out-File -LiteralPath $Path -Encoding UTF8
    } catch {
        $_ | Out-String | Out-File -LiteralPath $Path -Encoding UTF8
    }
}

function Invoke-Adb {
    param([string[]]$AdbArgs)
    $fullArgs = @("-s", $Serial) + $AdbArgs
    & $Adb @fullArgs
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Write-CommandOutput -Path (Join-Path $OutDir "adb-devices.txt") -Command {
    & $Adb devices -l
}
Write-CommandOutput -Path (Join-Path $OutDir "getprop.txt") -Command {
    Invoke-Adb @("shell", "getprop")
}
Write-CommandOutput -Path (Join-Path $OutDir "wm-size.txt") -Command {
    Invoke-Adb @("shell", "wm", "size")
}
Write-CommandOutput -Path (Join-Path $OutDir "wm-density.txt") -Command {
    Invoke-Adb @("shell", "wm", "density")
}
Write-CommandOutput -Path (Join-Path $OutDir "dumpsys-display.txt") -Command {
    Invoke-Adb @("shell", "dumpsys", "display")
}
Write-CommandOutput -Path (Join-Path $OutDir "dumpsys-media-camera.txt") -Command {
    Invoke-Adb @("shell", "dumpsys", "media.camera")
}
Write-CommandOutput -Path (Join-Path $OutDir "cmd-media-camera-dump.txt") -Command {
    Invoke-Adb @("shell", "cmd", "media.camera", "dump")
}

$baselinePath = Join-Path $OutDir "camera2-stereo-baseline.json"
Write-CommandOutput -Path (Join-Path $OutDir "camera2-stereo-baseline.log") -Command {
    powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "Get-QuestCameraStereoBaseline.ps1") `
        -DumpsysPath (Join-Path $OutDir "dumpsys-media-camera.txt") `
        -IncludeCandidates `
        -OutFile $baselinePath
}

if (-not $SkipBroker) {
    Write-CommandOutput -Path (Join-Path $OutDir "broker-package.txt") -Command {
        Invoke-Adb @("shell", "pm", "path", $BrokerPackage)
    }
    Write-CommandOutput -Path (Join-Path $OutDir "broker-start.txt") -Command {
        Invoke-Adb @("shell", "am", "start", "-n", "$BrokerPackage/$BrokerActivity")
    }
    Write-CommandOutput -Path (Join-Path $OutDir "grant-camera.txt") -Command {
        Invoke-Adb @("shell", "pm", "grant", $BrokerPackage, "android.permission.CAMERA")
    }
    Write-CommandOutput -Path (Join-Path $OutDir "grant-headset-camera.txt") -Command {
        Invoke-Adb @("shell", "pm", "grant", $BrokerPackage, "horizonos.permission.HEADSET_CAMERA")
    }
    Write-CommandOutput -Path (Join-Path $OutDir "adb-forward-broker.txt") -Command {
        Invoke-Adb @("forward", "tcp:$BrokerPort", "tcp:$BrokerPort")
    }
    Start-Sleep -Seconds 2
    Write-CommandOutput -Path (Join-Path $OutDir "broker-status-before.json") -Command {
        curl.exe -sS "http://127.0.0.1:$BrokerPort/status"
    }

    if ($RunBrokerAppCameraProbe) {
        $cargo = Get-Command cargo -ErrorAction SilentlyContinue
        if ($cargo) {
            Write-CommandOutput -Path (Join-Path $OutDir "broker-app-camera-probe.txt") -Command {
                cargo run -p rusty-xr-broker-client-probe -- app-camera-probe --port $BrokerPort
            }
        } else {
            "cargo was not found on PATH; skipped rusty-xr-broker-client-probe app-camera-probe." |
                Out-File -LiteralPath (Join-Path $OutDir "broker-app-camera-probe.skipped.txt") -Encoding UTF8
        }
    }

    Write-CommandOutput -Path (Join-Path $OutDir "broker-status-after.json") -Command {
        curl.exe -sS "http://127.0.0.1:$BrokerPort/status"
    }
}

if ($Zip) {
    $zipPath = "$OutDir.zip"
    if (Test-Path -LiteralPath $zipPath) {
        Remove-Item -LiteralPath $zipPath -Force
    }
    Compress-Archive -Path (Join-Path $OutDir "*") -DestinationPath $zipPath -Force
    Write-Host $zipPath
} else {
    Write-Host $OutDir
}
