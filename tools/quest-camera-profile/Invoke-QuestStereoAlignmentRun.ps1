param(
    [Parameter(Mandatory = $true)]
    [string]$Serial,

    [string]$Adb = "adb",
    [string]$Hzdb = "hzdb",
    [string]$RuntimeProfile = "camera-stereo-gpu-composite-performance-065",
    [string]$RunRoot = "artifacts\adaptive-stereo-runs",
    [ValidateSet("left-right", "right-left")]
    [string]$SourceEyeMapping = "left-right",
    [int]$FreshnessFrames = 4,
    [int]$FreshnessIntervalMs = 750,
    [int]$ReadyTimeoutSeconds = 60,
    [int]$ReadySettleMs = 2000,
    [int]$ProximityOverrideMs = 600000,
    [int]$TrackingReadyTimeoutSeconds = 30,
    [switch]$SkipGuardianTrackingPrep,
    [string[]]$ExtraOverride = @(),
    [switch]$Install,
    [string]$Apk = "",
    [switch]$KeepProximityOverride
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Invoke-HzdbCapture {
    param(
        [string]$HzdbPath,
        [string]$DeviceSerial,
        [string]$Method,
        [string]$OutputPath
    )

    $captureTextPath = [System.IO.Path]::ChangeExtension($OutputPath, ".txt")
    & $HzdbPath capture screenshot --device $DeviceSerial --method $Method --output $OutputPath --format json 2>&1 |
        Set-Content -Encoding utf8 -Path $captureTextPath
}

function Split-StereoImage {
    param(
        [string]$InputPath,
        [string]$LeftOutputPath,
        [string]$RightOutputPath
    )

    Add-Type -AssemblyName System.Drawing
    $image = [System.Drawing.Image]::FromFile($InputPath)
    try {
        $halfWidth = [int][Math]::Floor($image.Width / 2)
        $rightWidth = $image.Width - $halfWidth
        $height = $image.Height

        $left = New-Object System.Drawing.Bitmap $halfWidth, $height
        $right = New-Object System.Drawing.Bitmap $rightWidth, $height
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($left)
            try {
            $graphics.DrawImage(
                    $image,
                    [System.Drawing.Rectangle]::new(0, 0, $halfWidth, $height),
                    0,
                    0,
                    $halfWidth,
                    $height,
                    [System.Drawing.GraphicsUnit]::Pixel)
            }
            finally {
                $graphics.Dispose()
            }

            $graphics = [System.Drawing.Graphics]::FromImage($right)
            try {
            $graphics.DrawImage(
                    $image,
                    [System.Drawing.Rectangle]::new(0, 0, $rightWidth, $height),
                    $halfWidth,
                    0,
                    $rightWidth,
                    $height,
                    [System.Drawing.GraphicsUnit]::Pixel)
            }
            finally {
                $graphics.Dispose()
            }

            $left.Save($LeftOutputPath, [System.Drawing.Imaging.ImageFormat]::Png)
            $right.Save($RightOutputPath, [System.Drawing.Imaging.ImageFormat]::Png)
        }
        finally {
            $left.Dispose()
            $right.Dispose()
        }
    }
    finally {
        $image.Dispose()
    }
}

function Get-FileLengthIfPresent {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    return (Get-Item -LiteralPath $Path).Length
}

function Get-ImageNonBlackStats {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [ordered]@{
            status = "missing"
            width = $null
            height = $null
            samples = 0
            nonBlackSamples = 0
            nonBlackRatio = 0.0
            meanLuma = 0.0
            p95Luma = 0.0
        }
    }
    if ((Get-Item -LiteralPath $Path).Length -le 0) {
        return [ordered]@{
            status = "empty"
            width = $null
            height = $null
            samples = 0
            nonBlackSamples = 0
            nonBlackRatio = 0.0
            meanLuma = 0.0
            p95Luma = 0.0
        }
    }

    Add-Type -AssemblyName System.Drawing
    try {
        $image = [System.Drawing.Bitmap]::FromFile($Path)
    }
    catch {
        return [ordered]@{
            status = "unreadable"
            width = $null
            height = $null
            samples = 0
            nonBlackSamples = 0
            nonBlackRatio = 0.0
            meanLuma = 0.0
            p95Luma = 0.0
            error = $_.Exception.Message
        }
    }

    try {
        $targetSamples = 100000
        $pixelCount = [Math]::Max(1, $image.Width * $image.Height)
        $stride = [Math]::Max(1, [int][Math]::Floor([Math]::Sqrt($pixelCount / $targetSamples)))
        $lumas = New-Object System.Collections.Generic.List[double]
        $nonBlackSamples = 0
        $sumLuma = 0.0

        for ($y = 0; $y -lt $image.Height; $y += $stride) {
            for ($x = 0; $x -lt $image.Width; $x += $stride) {
                $pixel = $image.GetPixel($x, $y)
                $luma = ((0.2126 * $pixel.R) + (0.7152 * $pixel.G) + (0.0722 * $pixel.B)) / 255.0
                $lumas.Add($luma)
                $sumLuma += $luma
                if ($luma -gt 0.03) {
                    $nonBlackSamples += 1
                }
            }
        }

        $sorted = @($lumas | Sort-Object)
        $p95Index = if ($sorted.Count -gt 0) { [Math]::Min($sorted.Count - 1, [int][Math]::Floor($sorted.Count * 0.95)) } else { 0 }
        $meanLuma = if ($lumas.Count -gt 0) { $sumLuma / $lumas.Count } else { 0.0 }
        $nonBlackRatio = if ($lumas.Count -gt 0) { $nonBlackSamples / $lumas.Count } else { 0.0 }
        $visualStatus = if ($lumas.Count -eq 0) {
            "empty"
        }
        elseif ($nonBlackRatio -lt 0.002 -and $meanLuma -lt 0.01) {
            "black"
        }
        else {
            "nonblack"
        }

        return [ordered]@{
            status = $visualStatus
            width = $image.Width
            height = $image.Height
            samples = $lumas.Count
            nonBlackSamples = $nonBlackSamples
            nonBlackRatio = [Math]::Round($nonBlackRatio, 6)
            meanLuma = [Math]::Round($meanLuma, 6)
            p95Luma = if ($sorted.Count -gt 0) { [Math]::Round($sorted[$p95Index], 6) } else { 0.0 }
        }
    }
    finally {
        $image.Dispose()
    }
}

function Read-JsonIfPresent {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    return Get-Content -Raw -Path $Path | ConvertFrom-Json
}

function Get-OptionalProperty {
    param(
        [object]$Object,
        [string]$Name
    )
    if ($null -eq $Object) {
        return $null
    }
    $match = $Object.PSObject.Properties.Match($Name) | Select-Object -First 1
    if ($null -eq $match) {
        return $null
    }
    return $match.Value
}

function Wait-QuestTracking6Dof {
    param(
        [string]$AdbPath,
        [string]$DeviceSerial,
        [int]$TimeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastTracking = ""
    do {
        $trackingText = (& $AdbPath -s $DeviceSerial shell dumpsys tracking 2>&1) -join "`n"
        $hmdLine = ($trackingText -split "`n" |
            Where-Object { $_ -match "Tracking Level:\s+6DOF" -and $_ -match "PosTracked=1" -and $_ -match "PosValid=1" } |
            Select-Object -First 1)
        if ($hmdLine) {
            return [ordered]@{
                status = "ready"
                line = $hmdLine.Trim()
            }
        }
        $lastTracking = (($trackingText -split "`n" |
            Where-Object { $_ -match "Tracking Level:" } |
            Select-Object -Last 1) -as [string])
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    return [ordered]@{
        status = "timeout"
        line = if ($lastTracking) { $lastTracking.Trim() } else { $null }
    }
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = (Resolve-Path (Join-Path $scriptDir "..\..")).Path
$profileRunner = Join-Path $scriptDir "Invoke-QuestCameraProfileRun.ps1"
$alignmentMetadataExporter = Join-Path $scriptDir "Export-QuestCameraAlignmentMetadata.ps1"

$runDir = $null
$guardianTrackingPrep = [ordered]@{
    attempted = -not $SkipGuardianTrackingPrep
    status = "skipped"
    trackingLine = $null
}
try {
    & $Hzdb device wake --device $Serial --format json | Write-Output
    if ($ProximityOverrideMs -gt 0) {
        & $Hzdb device proximity --device $Serial --disable --duration-ms $ProximityOverrideMs --format json | Write-Output
    }
    if (-not $SkipGuardianTrackingPrep) {
        Write-Output "[alignment] preparing Guardian tracking before APK launch"
        & $Adb -s $Serial shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n com.oculus.guardiansetup/.MainActivity | Write-Output
        $guardianReady = Wait-QuestTracking6Dof -AdbPath $Adb -DeviceSerial $Serial -TimeoutSeconds $TrackingReadyTimeoutSeconds
        $guardianTrackingPrep.status = $guardianReady.status
        $guardianTrackingPrep.trackingLine = $guardianReady.line
        Write-Output "[alignment] guardian tracking prep status=$($guardianReady.status) line=$($guardianReady.line)"
        if ($guardianReady.status -eq "ready") {
            & $Adb -s $Serial shell am force-stop com.oculus.guardiansetup | Out-Null
            Start-Sleep -Milliseconds 500
        }
    }

    $profileArgs = @(
        "-Serial", $Serial,
        "-Adb", $Adb,
        "-RuntimeProfile", $RuntimeProfile,
        "-RunRoot", $RunRoot,
        "-LaunchCategory", "android.intent.category.LAUNCHER",
        "-LaunchActivity", ".LauncherActivity",
        "-FreshnessFrames", $FreshnessFrames.ToString(),
        "-FreshnessIntervalMs", $FreshnessIntervalMs.ToString(),
        "-ReadyTimeoutSeconds", $ReadyTimeoutSeconds.ToString(),
        "-ReadySettleMs", $ReadySettleMs.ToString(),
        "-Override", "rustyxr.cameraSourceEyeMapping=$SourceEyeMapping"
    )
    if ($Install) {
        $profileArgs += "-Install"
        if (-not [string]::IsNullOrWhiteSpace($Apk)) {
            $profileArgs += @("-Apk", $Apk)
        }
    }
    foreach ($override in $ExtraOverride) {
        if (-not [string]::IsNullOrWhiteSpace($override)) {
            $profileArgs += @("-Override", $override)
        }
    }

    Push-Location $repoRoot
    try {
        $nativeArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $profileRunner) + $profileArgs
        $profileOutput = & powershell @nativeArgs 2>&1
    }
    finally {
        Pop-Location
    }
    $profileOutput | ForEach-Object { Write-Output $_ }
    $runDir = $profileOutput |
        ForEach-Object { [string]$_ } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Container } |
        Select-Object -Last 1

    if (-not $runDir) {
        throw "Could not find profile run directory in runner output."
    }

    $hzdbScreencap = Join-Path $runDir "alignment-$SourceEyeMapping-hzdb-screencap.png"
    $hzdbMetacam = Join-Path $runDir "alignment-$SourceEyeMapping-hzdb-metacam.png"
    Invoke-HzdbCapture -HzdbPath $Hzdb -DeviceSerial $Serial -Method "screencap" -OutputPath $hzdbScreencap
    Invoke-HzdbCapture -HzdbPath $Hzdb -DeviceSerial $Serial -Method "metacam" -OutputPath $hzdbMetacam

    $leftEye = Join-Path $runDir "alignment-$SourceEyeMapping-left-eye.png"
    $rightEye = Join-Path $runDir "alignment-$SourceEyeMapping-right-eye.png"
    $hzdbScreencapImageStats = Get-ImageNonBlackStats -Path $hzdbScreencap
    $hzdbMetacamImageStats = Get-ImageNonBlackStats -Path $hzdbMetacam
    $splitStatus = "not-run"
    try {
        if ((Get-FileLengthIfPresent -Path $hzdbScreencap) -gt 0) {
            Split-StereoImage -InputPath $hzdbScreencap -LeftOutputPath $leftEye -RightOutputPath $rightEye
            $splitStatus = "ok"
        }
        else {
            $splitStatus = "missing-or-empty-screencap"
        }
    }
    catch {
        $splitStatus = "failed: $($_.Exception.Message)"
        Write-Warning "Failed to split stereo screencap: $($_.Exception.Message)"
    }

    $diagnosticsPath = Get-ChildItem -LiteralPath $runDir -Filter "*camera-source-diagnostics.json" |
        Select-Object -First 1 -ExpandProperty FullName
    $readinessPath = Get-ChildItem -LiteralPath $runDir -Filter "*readiness-summary.json" |
        Select-Object -First 1 -ExpandProperty FullName
    $validationPath = Get-ChildItem -LiteralPath $runDir -Filter "*validation.json" |
        Select-Object -First 1 -ExpandProperty FullName
    $logcatPath = Join-Path $runDir "logcat-window.txt"
    $alignmentMetadataPath = Join-Path $runDir "quest-camera-alignment-metadata.json"

    $diagnostics = Read-JsonIfPresent -Path $diagnosticsPath
    $readiness = Read-JsonIfPresent -Path $readinessPath
    $validation = Read-JsonIfPresent -Path $validationPath
    if ($diagnosticsPath -and (Test-Path -LiteralPath $alignmentMetadataExporter -PathType Leaf)) {
        try {
            & powershell -NoProfile -ExecutionPolicy Bypass `
                -File $alignmentMetadataExporter `
                -DiagnosticsPath $diagnosticsPath `
                -LogcatPath $logcatPath `
                -OutFile $alignmentMetadataPath | Out-Null
        }
        catch {
            Write-Warning "Failed to export Quest camera alignment metadata: $($_.Exception.Message)"
        }
    }
    $selectedPair = Get-OptionalProperty -Object $diagnostics -Name "selectedStereoPair"
    $stereoRig = Get-OptionalProperty -Object $selectedPair -Name "stereoRig"
    $finalProjection = $null
    if (Test-Path -LiteralPath $logcatPath -PathType Leaf) {
        $finalProjection = Select-String -Path $logcatPath -Pattern "Rusty XR final projection status" |
            Select-Object -Last 1 -ExpandProperty Line
    }
    $launchBlockedLine = $null
    $openXrFrameLine = $null
    if (Test-Path -LiteralPath $logcatPath -PathType Leaf) {
        $launchBlockedLine = Select-String -Path $logcatPath -Pattern "Launch is blocked" |
            Select-Object -Last 1 -ExpandProperty Line
        $openXrFrameLine = Select-String -Path $logcatPath -Pattern "Rusty XR OpenXR frame" |
            Select-Object -Last 1 -ExpandProperty Line
    }
    $foregroundEvidenceStatus = if ($launchBlockedLine) {
        "rejected-launch-blocked"
    }
    elseif ($finalProjection -and $openXrFrameLine) {
        "valid-apk-foreground"
    }
    else {
        "incomplete-missing-apk-markers"
    }

    $summary = [ordered]@{
        schemaVersion = "rusty.xr.quest-stereo-alignment-run.v1"
        capturedAt = (Get-Date).ToString("o")
        serial = $Serial
        runtimeProfile = $RuntimeProfile
        sourceEyeMapping = $SourceEyeMapping
        extraOverrides = @($ExtraOverride)
        guardianTrackingPrep = $guardianTrackingPrep
        runDir = $runDir
        readinessStatus = if ($readiness) { $readiness.status } else { $null }
        validationStatus = if ($validation) { $validation.status } else { $null }
        projectionProgressStatus = if ($validation) { $validation.logcat.projectionProgress.status } else { $null }
        foregroundEvidenceStatus = $foregroundEvidenceStatus
        launchBlockedLine = $launchBlockedLine
        openXrFrameLine = $openXrFrameLine
        adbScreencapImageStatus = if ($validation) { $validation.image.status } else { $null }
        hzdbScreencap = $hzdbScreencap
        hzdbMetacam = $hzdbMetacam
        leftEye = $leftEye
        rightEye = $rightEye
        hzdbScreencapBytes = Get-FileLengthIfPresent -Path $hzdbScreencap
        hzdbMetacamBytes = Get-FileLengthIfPresent -Path $hzdbMetacam
        leftEyeBytes = Get-FileLengthIfPresent -Path $leftEye
        rightEyeBytes = Get-FileLengthIfPresent -Path $rightEye
        hzdbScreencapImage = $hzdbScreencapImageStats
        hzdbMetacamImage = $hzdbMetacamImageStats
        stereoSplitStatus = $splitStatus
        headsetStereoScreenshotUsable = ($foregroundEvidenceStatus -eq "valid-apk-foreground" -and $hzdbScreencapImageStats.status -eq "nonblack")
        questCameraAlignmentMetadata = if (Test-Path -LiteralPath $alignmentMetadataPath -PathType Leaf) { $alignmentMetadataPath } else { $null }
        selectedProvider = if ($diagnostics) { $diagnostics.selectedProvider } else { $null }
        selectedLeftCameraId = Get-OptionalProperty -Object $selectedPair -Name "leftCameraId"
        selectedRightCameraId = Get-OptionalProperty -Object $selectedPair -Name "rightCameraId"
        baselineMillimeters = Get-OptionalProperty -Object $stereoRig -Name "baselineMillimeters"
        baselineSource = Get-OptionalProperty -Object $stereoRig -Name "baselineSource"
        poseOrderedLeftRight = Get-OptionalProperty -Object $stereoRig -Name "poseOrderedLeftRight"
        poseOrderSwappedFromCandidate = Get-OptionalProperty -Object $stereoRig -Name "poseOrderSwappedFromCandidate"
        finalProjectionStatusLine = $finalProjection
        humanStereoAccepted = $null
        humanStereoNotes = "Unset: this summary requires a person wearing the headset to confirm comfortable fusion."
    }

    $summaryPath = Join-Path $runDir "alignment-$SourceEyeMapping-summary.json"
    $summary | ConvertTo-Json -Depth 6 | Set-Content -Encoding utf8 -Path $summaryPath
    Write-Output $summaryPath
}
finally {
    if (-not $KeepProximityOverride) {
        try {
            & $Hzdb device proximity --device $Serial --enable --format json | Out-Null
        }
        catch {
            Write-Warning "Failed to restore proximity override: $($_.Exception.Message)"
        }
    }
}
