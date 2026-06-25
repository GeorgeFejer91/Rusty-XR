#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Adb = "adb",
    [string]$Serial,
    [string]$DumpsysPath,
    [string]$LeftCameraId,
    [string]$RightCameraId,
    [double]$MinBaselineMeters = 0.010,
    [double]$MaxBaselineMeters = 0.200,
    [switch]$IncludeCandidates,
    [string]$OutFile
)

$ErrorActionPreference = "Stop"

function Parse-FloatList {
    param([string]$Text)
    $matches = [regex]::Matches($Text, "[-+]?(?:\d+\.\d+|\d+|\.\d+)(?:[eE][-+]?\d+)?")
    $values = @()
    foreach ($match in $matches) {
        $values += [double]::Parse($match.Value, [Globalization.CultureInfo]::InvariantCulture)
    }
    return @($values)
}

function Copy-CameraRecord {
    param([hashtable]$Record)
    if ($null -eq $Record) {
        return $null
    }
    return [pscustomobject]@{
        cameraId = $Record.cameraId
        lensFacing = $Record.lensFacing
        cameraSource = $Record.cameraSource
        position = $Record.position
        lensPoseReference = $Record.lensPoseReference
        lensPoseTranslationMeters = $Record.lensPoseTranslationMeters
        lensPoseRotationXyzw = $Record.lensPoseRotationXyzw
        lensIntrinsicCalibration = $Record.lensIntrinsicCalibration
        activeArraySize = $Record.activeArraySize
        pixelArraySize = $Record.pixelArraySize
        fpsRanges = @($Record.fpsRanges)
        streamConfigurations = @($Record.streamConfigurations)
    }
}

function Add-FpsRangeValues {
    param(
        [System.Collections.IList]$Ranges,
        [double[]]$Values
    )
    for ($index = 0; $index + 1 -lt $Values.Count; $index += 2) {
        $Ranges.Add([pscustomobject]@{
            min = [int]$Values[$index]
            max = [int]$Values[$index + 1]
        }) | Out-Null
    }
}

function Parse-StreamConfiguration {
    param([string]$Line)
    if ($Line -match '\[\s*(?<format>\d+)\s+(?<width>\d+)\s+(?<height>\d+)\s+(?<direction>[A-Za-z_]+)\s*\]') {
        return [pscustomobject]@{
            format = [int]$Matches.format
            width = [int]$Matches.width
            height = [int]$Matches.height
            direction = $Matches.direction
        }
    }
    return $null
}

function Is-MetadataKeyLine {
    param([string]$Line)
    return $Line -match '^\s*(?:android|com\.)\.'
}

function Read-CameraRecords {
    param([string[]]$Lines)
    $records = New-Object System.Collections.Generic.List[object]
    $current = $null
    $pendingField = $null

    foreach ($line in $Lines) {
        if ($line -match '==\s*Camera HAL device .*?/(?<id>[A-Za-z0-9_.-]+)\s+\(v[0-9.]+\)\s+static information:\s*==' -or
            $line -match '^\s*(?:Camera\s+ID|CameraId|Camera\s+device)\s*[:=]?\s*(?<id>[A-Za-z0-9_.-]+)\b' -or
            $line -match '^\s*Camera\s+(?<id>[0-9]+)\s*:') {
            $record = Copy-CameraRecord $current
            if ($null -ne $record) {
                $records.Add($record)
            }
            $pendingField = $null
            $current = @{
                cameraId = $Matches.id
                lensFacing = $null
                cameraSource = $null
                position = $null
                lensPoseReference = $null
                lensPoseTranslationMeters = $null
                lensPoseRotationXyzw = $null
                lensIntrinsicCalibration = $null
                activeArraySize = $null
                pixelArraySize = $null
                fpsRanges = New-Object System.Collections.ArrayList
                streamConfigurations = New-Object System.Collections.ArrayList
            }
            continue
        }

        if ($line -match '==\s*Camera HAL device .*?\s+dumpState:\s*==' -or
            $line -match '^\s*Dumping vendor tag descriptors\b' -or
            $line -match '^\s*==\s*Camera error traces\b') {
            $record = Copy-CameraRecord $current
            if ($null -ne $record) {
                $records.Add($record)
            }
            $current = $null
            $pendingField = $null
            continue
        }

        if ($null -eq $current) {
            continue
        }

        if ($pendingField -eq "streamConfigurations") {
            $configuration = Parse-StreamConfiguration -Line $line
            if ($null -ne $configuration) {
                $current.streamConfigurations.Add($configuration) | Out-Null
                continue
            }
            if (Is-MetadataKeyLine -Line $line) {
                $pendingField = $null
            }
        }

        if ($pendingField -eq "fpsRanges") {
            if (Is-MetadataKeyLine -Line $line) {
                $pendingField = $null
            } elseif ($line -match '\[(?<values>[^\]]*)\]') {
                $values = @(Parse-FloatList $Matches.values)
                Add-FpsRangeValues -Ranges $current.fpsRanges -Values $values
                continue
            }
        }

        if ($pendingField -and $line -match '\[(?<values>[^\]]*)\]') {
            $values = @(Parse-FloatList $Matches.values)
            switch ($pendingField) {
                "poseTranslation" {
                    if ($values.Count -ge 3) {
                        $current.lensPoseTranslationMeters = @($values[0], $values[1], $values[2])
                    }
                }
                "poseRotation" {
                    if ($values.Count -ge 4) {
                        $current.lensPoseRotationXyzw = @($values[0], $values[1], $values[2], $values[3])
                    }
                }
                "intrinsicCalibration" {
                    if ($values.Count -ge 4) {
                        $current.lensIntrinsicCalibration = @($values[0], $values[1], $values[2], $values[3], $(if ($values.Count -ge 5) { $values[4] } else { 0.0 }))
                    }
                }
                "activeArraySize" {
                    if ($values.Count -ge 4) {
                        $current.activeArraySize = [pscustomobject]@{
                            left = [int]$values[0]
                            top = [int]$values[1]
                            right = [int]$values[2]
                            bottom = [int]$values[3]
                            width = [int]$values[2] - [int]$values[0]
                            height = [int]$values[3] - [int]$values[1]
                        }
                    }
                }
                "pixelArraySize" {
                    if ($values.Count -ge 2) {
                        $current.pixelArraySize = [pscustomobject]@{
                            width = [int]$values[0]
                            height = [int]$values[1]
                        }
                    }
                }
                "lensFacing" {
                    $current.lensFacing = $Matches.values.Trim()
                }
                "poseReference" {
                    if ($values.Count -gt 0) {
                        $current.lensPoseReference = [int]$values[0]
                    }
                }
                "cameraSource" {
                    if ($values.Count -gt 0) {
                        $current.cameraSource = [int]$values[0]
                    }
                }
                "position" {
                    if ($values.Count -gt 0) {
                        $current.position = [int]$values[0]
                    }
                }
            }
            $pendingField = $null
            continue
        }

        if ($line -match 'android\.lens\.poseTranslation') {
            $pendingField = "poseTranslation"
            continue
        }
        if ($line -match 'android\.lens\.poseRotation') {
            $pendingField = "poseRotation"
            continue
        }
        if ($line -match 'android\.lens\.intrinsicCalibration') {
            $pendingField = "intrinsicCalibration"
            continue
        }
        if ($line -match 'android\.lens\.facing') {
            $pendingField = "lensFacing"
            continue
        }
        if ($line -match 'android\.lens\.poseReference') {
            $pendingField = "poseReference"
            continue
        }
        if ($line -match 'android\.sensor\.info\.activeArraySize') {
            $pendingField = "activeArraySize"
            continue
        }
        if ($line -match 'android\.sensor\.info\.pixelArraySize') {
            $pendingField = "pixelArraySize"
            continue
        }
        if ($line -match 'android\.control\.aeAvailableTargetFpsRanges') {
            $pendingField = "fpsRanges"
            continue
        }
        if ($line -match 'android\.scaler\.availableStreamConfigurations') {
            $pendingField = "streamConfigurations"
            continue
        }
        if ($line -match 'com\.meta\.extra_metadata\.camera_source\b') {
            $pendingField = "cameraSource"
            continue
        }
        if ($line -match 'com\.meta\.extra_metadata\.position\b') {
            $pendingField = "position"
            continue
        }
    }

    $record = Copy-CameraRecord $current
    if ($null -ne $record) {
        $records.Add($record)
    }
    return @($records.ToArray())
}

function BaselineMeters {
    param([object]$Left, [object]$Right)
    $dx = (PoseComponent $Right.lensPoseTranslationMeters 0) - (PoseComponent $Left.lensPoseTranslationMeters 0)
    $dy = (PoseComponent $Right.lensPoseTranslationMeters 1) - (PoseComponent $Left.lensPoseTranslationMeters 1)
    $dz = (PoseComponent $Right.lensPoseTranslationMeters 2) - (PoseComponent $Left.lensPoseTranslationMeters 2)
    return [Math]::Sqrt(($dx * $dx) + ($dy * $dy) + ($dz * $dz))
}

function PoseComponent {
    param([object]$Pose, [int]$Index)
    $values = @()
    foreach ($value in @($Pose)) {
        if ($value -is [System.Array]) {
            foreach ($nested in $value) {
                $values += [double]$nested
            }
        } else {
            $values += [double]$value
        }
    }
    return [double]($values[$Index])
}

function CandidateScore {
    param([object]$Left, [object]$Right, [double]$Baseline)
    $score = 0.0
    $leftX = PoseComponent $Left.lensPoseTranslationMeters 0
    $leftY = PoseComponent $Left.lensPoseTranslationMeters 1
    $leftZ = PoseComponent $Left.lensPoseTranslationMeters 2
    $rightX = PoseComponent $Right.lensPoseTranslationMeters 0
    $rightY = PoseComponent $Right.lensPoseTranslationMeters 1
    $rightZ = PoseComponent $Right.lensPoseTranslationMeters 2
    $normalizer = [Math]::Max($Baseline, 0.001)

    if ($Left.cameraSource -eq 0 -and $Right.cameraSource -eq 0) {
        $score += 1000000.0
    }
    if (($Left.position -eq 0 -and $Right.position -eq 1) -or ($Left.position -eq 1 -and $Right.position -eq 0)) {
        $score += 800000.0
    }
    if ($leftX -lt 0.0 -and $rightX -gt 0.0) {
        $score += 500000.0
    }
    if ($Baseline -ge $MinBaselineMeters -and $Baseline -le $MaxBaselineMeters) {
        $score += 300000.0
    }
    $xSymmetryError = [Math]::Abs($leftX + $rightX) / $normalizer
    $yMismatch = [Math]::Abs($rightY - $leftY) / $normalizer
    $zMismatch = [Math]::Abs($rightZ - $leftZ) / $normalizer
    $score += [Math]::Max(0.0, 150000.0 * (1.0 - $xSymmetryError))
    $score += [Math]::Max(0.0, 75000.0 * (1.0 - $yMismatch))
    $score += [Math]::Max(0.0, 75000.0 * (1.0 - $zMismatch))
    $score += $Baseline * 1000.0
    return $score
}

if ($DumpsysPath) {
    $lines = Get-Content -LiteralPath $DumpsysPath
} else {
    $adbArgs = @()
    if ($Serial) {
        $adbArgs += @("-s", $Serial)
    }
    $adbArgs += @("shell", "dumpsys", "media.camera")
    $lines = & $Adb @adbArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "adb dumpsys media.camera failed with exit code $LASTEXITCODE"
    }
}

$sources = @(Read-CameraRecords $lines | Where-Object {
    $_.lensPoseTranslationMeters -and $_.lensPoseTranslationMeters.Count -ge 3
})

if ($sources.Count -lt 2) {
    throw "Could not find two Camera2 sources with android.lens.poseTranslation in dumpsys media.camera."
}

$candidates = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $sources.Count; $i++) {
    for ($j = $i + 1; $j -lt $sources.Count; $j++) {
        $a = $sources[$i]
        $b = $sources[$j]
        $left = $a
        $right = $b
        if ((PoseComponent $a.lensPoseTranslationMeters 0) -gt (PoseComponent $b.lensPoseTranslationMeters 0)) {
            $left = $b
            $right = $a
        }
        $baseline = BaselineMeters $left $right
        $candidates.Add([pscustomobject]@{
            leftCameraId = $left.cameraId
            rightCameraId = $right.cameraId
            baselineMeters = $baseline
            score = CandidateScore $left $right $baseline
            leftCameraSource = $left.cameraSource
            rightCameraSource = $right.cameraSource
            leftPosition = $left.position
            rightPosition = $right.position
            leftLensPoseTranslationMeters = $left.lensPoseTranslationMeters
            rightLensPoseTranslationMeters = $right.lensPoseTranslationMeters
        })
    }
}

if ($LeftCameraId -and $RightCameraId) {
    $selected = @($candidates |
        Where-Object { $_.leftCameraId -eq $LeftCameraId -and $_.rightCameraId -eq $RightCameraId } |
        Select-Object -First 1)[0]
    if ($null -eq $selected) {
        $selected = @($candidates |
            Where-Object { $_.leftCameraId -eq $RightCameraId -and $_.rightCameraId -eq $LeftCameraId } |
            Select-Object -First 1)[0]
    }
    if ($null -eq $selected) {
        throw "The requested camera pair was not found with usable lens poses: $LeftCameraId/$RightCameraId"
    }
} else {
    $selected = @($candidates | Sort-Object -Property score, baselineMeters -Descending | Select-Object -First 1)[0]
}

$leftX = [double](PoseComponent $selected.leftLensPoseTranslationMeters 0)
$leftY = [double](PoseComponent $selected.leftLensPoseTranslationMeters 1)
$leftZ = [double](PoseComponent $selected.leftLensPoseTranslationMeters 2)
$rightX = [double](PoseComponent $selected.rightLensPoseTranslationMeters 0)
$rightY = [double](PoseComponent $selected.rightLensPoseTranslationMeters 1)
$rightZ = [double](PoseComponent $selected.rightLensPoseTranslationMeters 2)
$center = @(
    (($leftX + $rightX) * 0.5),
    (($leftY + $rightY) * 0.5),
    (($leftZ + $rightZ) * 0.5)
)

$result = [ordered]@{
    schemaVersion = "rusty.xr.quest-camera-stereo-baseline.v1"
    metadataSource = if ($DumpsysPath) { "dumpsys-file" } else { "adb-dumpsys-media.camera" }
    selectionPolicy = "pose-x-left-right-and-scored-camera2-baseline"
    leftCameraId = $selected.leftCameraId
    rightCameraId = $selected.rightCameraId
    baselineMeters = [Math]::Round([double]$selected.baselineMeters, 9)
    baselineMillimeters = [Math]::Round([double]$selected.baselineMeters * 1000.0, 3)
    baselineSource = "camera2-lens-pose-translation"
    rigCenterTranslationMeters = $center
    leftLensPoseTranslationMeters = $selected.leftLensPoseTranslationMeters
    rightLensPoseTranslationMeters = $selected.rightLensPoseTranslationMeters
    launchOverride = "rustyxr.nativeLeftCameraId=$($selected.leftCameraId),rustyxr.nativeRightCameraId=$($selected.rightCameraId)"
    sources = @($sources)
}

if ($IncludeCandidates) {
    $result.candidates = @($candidates | Sort-Object -Property score, baselineMeters -Descending)
}

$json = $result | ConvertTo-Json -Depth 8
if ($OutFile) {
    $parent = Split-Path -Parent $OutFile
    if ($parent) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    Set-Content -LiteralPath $OutFile -Value $json -Encoding UTF8
}
$json
