#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$DiagnosticsPath,

    [string]$LogcatPath = "",
    [string]$BrokerStatusPath = "",
    [string]$Camera2BaselinePath = "",
    [string]$OutFile = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Read-JsonFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    return Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
}

function Get-PropertyValue {
    param(
        [object]$Object,
        [string]$Name
    )
    if ($null -eq $Object) {
        return $null
    }
    $property = $Object.PSObject.Properties.Match($Name) | Select-Object -First 1
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Convert-SizeList {
    param([object]$Sizes)
    $result = @()
    foreach ($size in @($Sizes)) {
        if ($null -eq $size) {
            continue
        }
        $result += [ordered]@{
            width = [int](Get-PropertyValue -Object $size -Name "width")
            height = [int](Get-PropertyValue -Object $size -Name "height")
        }
    }
    return @($result)
}

function Convert-RangeList {
    param([object]$Ranges)
    $result = @()
    foreach ($range in @($Ranges)) {
        if ($null -eq $range) {
            continue
        }
        $result += [ordered]@{
            min = [int](Get-PropertyValue -Object $range -Name "min")
            max = [int](Get-PropertyValue -Object $range -Name "max")
        }
    }
    return @($result)
}

function Convert-NumberList {
    param([object]$Values)
    if ($null -eq $Values) {
        return $null
    }
    $result = @()
    foreach ($value in @($Values)) {
        $result += [double]$value
    }
    return @($result)
}

function Convert-SizeObject {
    param([object]$Size)
    if ($null -eq $Size) {
        return $null
    }
    return [ordered]@{
        width = [int](Get-PropertyValue -Object $Size -Name "width")
        height = [int](Get-PropertyValue -Object $Size -Name "height")
    }
}

function Convert-RectObject {
    param([object]$Rect)
    if ($null -eq $Rect) {
        return $null
    }
    $width = Get-PropertyValue -Object $Rect -Name "width"
    $height = Get-PropertyValue -Object $Rect -Name "height"
    $left = Get-PropertyValue -Object $Rect -Name "left"
    $top = Get-PropertyValue -Object $Rect -Name "top"
    $right = Get-PropertyValue -Object $Rect -Name "right"
    $bottom = Get-PropertyValue -Object $Rect -Name "bottom"

    if ($null -eq $width -and $null -ne $left -and $null -ne $right) {
        $width = [int]$right - [int]$left
    }
    if ($null -eq $height -and $null -ne $top -and $null -ne $bottom) {
        $height = [int]$bottom - [int]$top
    }
    if ($null -eq $width -or $null -eq $height) {
        return $null
    }

    return [ordered]@{
        left = if ($null -ne $left) { [int]$left } else { $null }
        top = if ($null -ne $top) { [int]$top } else { $null }
        right = if ($null -ne $right) { [int]$right } else { $null }
        bottom = if ($null -ne $bottom) { [int]$bottom } else { $null }
        width = [int]$width
        height = [int]$height
    }
}

function Convert-StreamConfigurationList {
    param([object]$Configurations)
    $result = @()
    foreach ($configuration in @($Configurations)) {
        if ($null -eq $configuration) {
            continue
        }
        $result += [ordered]@{
            format = Get-PropertyValue -Object $configuration -Name "format"
            width = [int](Get-PropertyValue -Object $configuration -Name "width")
            height = [int](Get-PropertyValue -Object $configuration -Name "height")
            direction = Get-PropertyValue -Object $configuration -Name "direction"
        }
    }
    return @($result)
}

function First-NonEmptyList {
    param([object[]]$Values)
    foreach ($value in @($Values)) {
        if ($null -ne $value -and @($value).Count -gt 0) {
            return @($value)
        }
    }
    return $null
}

function First-NonNullObject {
    param([object[]]$Values)
    foreach ($value in @($Values)) {
        if ($null -ne $value) {
            return $value
        }
    }
    return $null
}

function Parse-TokenFields {
    param([string]$Line)
    $fields = @{}
    if ([string]::IsNullOrWhiteSpace($Line)) {
        return $fields
    }
    foreach ($match in [regex]::Matches($Line, '(?<key>[A-Za-z][A-Za-z0-9_]*)=(?<value>[^\s]+)')) {
        $fields[$match.Groups["key"].Value] = $match.Groups["value"].Value
    }
    return $fields
}

function Parse-PixelRect {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    $parts = @($Text -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    if ($parts.Count -lt 4) {
        return $null
    }
    return [ordered]@{
        left = [int]$parts[0]
        top = [int]$parts[1]
        right = [int]$parts[2]
        bottom = [int]$parts[3]
        width = [int]$parts[2] - [int]$parts[0]
        height = [int]$parts[3] - [int]$parts[1]
    }
}

function Read-LatestSourceSamplingFields {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{}
    }
    $line = Select-String -LiteralPath $Path -Pattern "Rusty XR HWB source sampling detail" |
        Select-Object -Last 1 -ExpandProperty Line
    return Parse-TokenFields -Line $line
}

function Find-BrokerCameraProvider {
    param([object]$BrokerStatus)
    if ($null -eq $BrokerStatus) {
        return $null
    }

    foreach ($name in @("camera_provider", "cameraProvider", "camera_provider_status", "app_camera_probe")) {
        $value = Get-PropertyValue -Object $BrokerStatus -Name $name
        if ($null -ne $value) {
            return $value
        }
    }
    return $null
}

function Find-BrokerProjectionProfile {
    param([object]$BrokerStatus)
    if ($null -eq $BrokerStatus) {
        return $null
    }

    foreach ($name in @("projectionProfile", "projection_profile", "camera_projection_profile")) {
        $value = Get-PropertyValue -Object $BrokerStatus -Name $name
        if ($null -ne $value) {
            return $value
        }
    }
    return $null
}

function Get-BrokerSelectedPair {
    param(
        [object]$BrokerCameraProvider,
        [object]$BrokerProjectionProfile
    )
    foreach ($container in @($BrokerProjectionProfile, $BrokerCameraProvider)) {
        if ($null -eq $container) {
            continue
        }
        foreach ($name in @("candidate_pair", "candidatePair", "selectedStereoPair", "selected_pair", "stereoPair")) {
            $value = Get-PropertyValue -Object $container -Name $name
            if ($null -ne $value) {
                return $value
            }
        }
    }
    return $null
}

function Test-PoseXIdentifiedPair {
    param(
        [string]$LeftCameraId,
        [string]$RightCameraId,
        [hashtable]$RawSourceById
    )
    if ([string]::IsNullOrWhiteSpace($LeftCameraId) -or
        [string]::IsNullOrWhiteSpace($RightCameraId) -or
        -not $RawSourceById.ContainsKey($LeftCameraId) -or
        -not $RawSourceById.ContainsKey($RightCameraId)) {
        return $null
    }

    $leftPose = Convert-NumberList -Values (Get-PropertyValue -Object $RawSourceById[$LeftCameraId] -Name "lensPoseTranslationMeters")
    $rightPose = Convert-NumberList -Values (Get-PropertyValue -Object $RawSourceById[$RightCameraId] -Name "lensPoseTranslationMeters")
    if ($null -eq $leftPose -or $null -eq $rightPose -or @($leftPose).Count -lt 3 -or @($rightPose).Count -lt 3) {
        return $null
    }

    return [double]$leftPose[0] -lt [double]$rightPose[0]
}

$diagnostics = Read-JsonFile -Path $DiagnosticsPath
if ($null -eq $diagnostics) {
    throw "Diagnostics JSON not found or unreadable: $DiagnosticsPath"
}
$brokerStatus = Read-JsonFile -Path $BrokerStatusPath
$camera2Baseline = Read-JsonFile -Path $Camera2BaselinePath
$rawSourceById = @{}
if ($null -ne $camera2Baseline) {
    foreach ($rawSource in @($camera2Baseline.sources)) {
        $rawCameraId = [string](Get-PropertyValue -Object $rawSource -Name "cameraId")
        if (-not [string]::IsNullOrWhiteSpace($rawCameraId)) {
            $rawSourceById[$rawCameraId] = $rawSource
        }
    }
}
$sourceSamplingFields = Read-LatestSourceSamplingFields -Path $LogcatPath
$selectedPair = Get-PropertyValue -Object $diagnostics -Name "selectedStereoPair"
$selectedRig = Get-PropertyValue -Object $selectedPair -Name "stereoRig"

$cameras = @()
foreach ($source in @($diagnostics.sources)) {
    if ($null -eq $source) {
        continue
    }
    $cameraId = [string](Get-PropertyValue -Object $source -Name "cameraId")
    $cropKey = if ($cameraId -eq [string](Get-PropertyValue -Object $selectedPair -Name "leftCameraId")) {
        "leftSourceCropRectPx"
    } elseif ($cameraId -eq [string](Get-PropertyValue -Object $selectedPair -Name "rightCameraId")) {
        "rightSourceCropRectPx"
    } else {
        $null
    }
    $cropRect = if ($cropKey) { Parse-PixelRect -Text $sourceSamplingFields[$cropKey] } else { $null }
    $rawSource = if ($rawSourceById.ContainsKey($cameraId)) { $rawSourceById[$cameraId] } else { $null }
    $appLensPoseTranslation = Convert-NumberList -Values (Get-PropertyValue -Object $source -Name "lensPoseTranslation")
    $rawLensPoseTranslation = Convert-NumberList -Values (Get-PropertyValue -Object $rawSource -Name "lensPoseTranslationMeters")
    $appLensPoseRotation = Convert-NumberList -Values (Get-PropertyValue -Object $source -Name "lensPoseRotationNormalized")
    $rawLensPoseRotation = Convert-NumberList -Values (Get-PropertyValue -Object $rawSource -Name "lensPoseRotationXyzw")
    $appIntrinsics = Convert-NumberList -Values (Get-PropertyValue -Object $source -Name "intrinsicCalibration")
    $rawIntrinsics = Convert-NumberList -Values (Get-PropertyValue -Object $rawSource -Name "lensIntrinsicCalibration")
    $appFpsRanges = Convert-RangeList -Ranges (Get-PropertyValue -Object $source -Name "fpsRanges")
    $rawFpsRanges = Convert-RangeList -Ranges (Get-PropertyValue -Object $rawSource -Name "fpsRanges")

    $cameras += [ordered]@{
        camera_id = $cameraId
        metadata_sources = [ordered]@{
            app_context_camera2 = $true
            raw_dumpsys_camera2 = $null -ne $rawSource
        }
        lens_facing = Get-PropertyValue -Object $source -Name "lensFacing"
        hardware_level = Get-PropertyValue -Object $source -Name "hardwareLevel"
        concurrent_camera = Get-PropertyValue -Object $source -Name "concurrentCamera"
        logical_multi_camera = Get-PropertyValue -Object $source -Name "logicalMultiCamera"
        sensor_orientation_degrees = Get-PropertyValue -Object $source -Name "sensorOrientationDegrees"
        lens_pose_translation_m = First-NonEmptyList -Values @($appLensPoseTranslation, $rawLensPoseTranslation)
        lens_pose_translation_m_raw_dumpsys = $rawLensPoseTranslation
        lens_pose_rotation_xyzw = First-NonEmptyList -Values @($appLensPoseRotation, $rawLensPoseRotation)
        lens_pose_rotation_xyzw_raw_dumpsys = $rawLensPoseRotation
        lens_pose_reference = Get-PropertyValue -Object $source -Name "lensPoseReference"
        lens_pose_reference_label = Get-PropertyValue -Object $source -Name "lensPoseReferenceLabel"
        lens_pose_usable_for_projection = Get-PropertyValue -Object $source -Name "lensPoseUsableForProjection"
        lens_intrinsic_calibration = First-NonEmptyList -Values @($appIntrinsics, $rawIntrinsics)
        lens_intrinsic_calibration_raw_dumpsys = $rawIntrinsics
        distortion = Convert-NumberList -Values (Get-PropertyValue -Object $source -Name "distortion")
        active_array_size = First-NonNullObject -Values @(
            (Convert-SizeObject -Size (Get-PropertyValue -Object $source -Name "activeArray")),
            (Convert-RectObject -Rect (Get-PropertyValue -Object $rawSource -Name "activeArraySize"))
        )
        active_array_size_raw_dumpsys = Convert-RectObject -Rect (Get-PropertyValue -Object $rawSource -Name "activeArraySize")
        pixel_array_size = First-NonNullObject -Values @(
            (Convert-SizeObject -Size (Get-PropertyValue -Object $source -Name "sensorPixelArray")),
            (Convert-SizeObject -Size (Get-PropertyValue -Object $rawSource -Name "pixelArraySize"))
        )
        pixel_array_size_raw_dumpsys = Convert-SizeObject -Size (Get-PropertyValue -Object $rawSource -Name "pixelArraySize")
        latest_source_crop_rect_px = $cropRect
        stream_configs = [ordered]@{
            private_output_sizes = Convert-SizeList -Sizes (Get-PropertyValue -Object $source -Name "privateOutputSizes")
            yuv_output_sizes = Convert-SizeList -Sizes (Get-PropertyValue -Object $source -Name "yuvOutputSizes")
            output_formats = @((Get-PropertyValue -Object $source -Name "outputFormats"))
            raw_dumpsys_available_stream_configurations = Convert-StreamConfigurationList -Configurations (Get-PropertyValue -Object $rawSource -Name "streamConfigurations")
        }
        fps_ranges = First-NonEmptyList -Values @($appFpsRanges, $rawFpsRanges)
        fps_ranges_raw_dumpsys = $rawFpsRanges
    }
}

$brokerCameraProvider = Find-BrokerCameraProvider -BrokerStatus $brokerStatus
$brokerProjectionProfile = Find-BrokerProjectionProfile -BrokerStatus $brokerStatus
$brokerSelectedPair = Get-BrokerSelectedPair -BrokerCameraProvider $brokerCameraProvider -BrokerProjectionProfile $brokerProjectionProfile
$camera2CanIdentifyByPoseX = Test-PoseXIdentifiedPair `
    -LeftCameraId ([string](Get-PropertyValue -Object $selectedPair -Name "leftCameraId")) `
    -RightCameraId ([string](Get-PropertyValue -Object $selectedPair -Name "rightCameraId")) `
    -RawSourceById $rawSourceById
$summary = [ordered]@{
    schemaVersion = "rusty.xr.quest-camera-alignment-metadata.v1"
    generatedAt = (Get-Date).ToString("o")
    diagnosticsPath = (Resolve-Path -LiteralPath $DiagnosticsPath).Path
    logcatPath = if ($LogcatPath -and (Test-Path -LiteralPath $LogcatPath)) { (Resolve-Path -LiteralPath $LogcatPath).Path } else { $null }
    brokerStatusPath = if ($BrokerStatusPath -and (Test-Path -LiteralPath $BrokerStatusPath)) { (Resolve-Path -LiteralPath $BrokerStatusPath).Path } else { $null }
    camera2BaselinePath = if ($Camera2BaselinePath -and (Test-Path -LiteralPath $Camera2BaselinePath)) { (Resolve-Path -LiteralPath $Camera2BaselinePath).Path } else { $null }
    selected_pair = [ordered]@{
        provider = Get-PropertyValue -Object $diagnostics -Name "selectedProvider"
        left_camera_id = Get-PropertyValue -Object $selectedPair -Name "leftCameraId"
        right_camera_id = Get-PropertyValue -Object $selectedPair -Name "rightCameraId"
        reason = Get-PropertyValue -Object $selectedPair -Name "reason"
        baseline_m = Get-PropertyValue -Object $selectedRig -Name "baselineMeters"
        baseline_mm = Get-PropertyValue -Object $selectedRig -Name "baselineMillimeters"
        baseline_source = Get-PropertyValue -Object $selectedRig -Name "baselineSource"
        pose_ordered_left_right = Get-PropertyValue -Object $selectedRig -Name "poseOrderedLeftRight"
        pose_order_swapped_from_candidate = Get-PropertyValue -Object $selectedRig -Name "poseOrderSwappedFromCandidate"
        left_lens_pose_translation_m = Convert-NumberList -Values (Get-PropertyValue -Object $selectedRig -Name "leftLensPoseTranslationMeters")
        right_lens_pose_translation_m = Convert-NumberList -Values (Get-PropertyValue -Object $selectedRig -Name "rightLensPoseTranslationMeters")
        rig_center_translation_m = Convert-NumberList -Values (Get-PropertyValue -Object $selectedRig -Name "rigCenterTranslationMeters")
    }
    camera_fps_request = Get-PropertyValue -Object $diagnostics -Name "cameraFpsRequest"
    cameras = @($cameras)
    stereo_candidates = @((Get-PropertyValue -Object $diagnostics -Name "stereoCandidates"))
    latest_source_sampling_crop = [ordered]@{
        left_source_crop_rect_px = Parse-PixelRect -Text $sourceSamplingFields["leftSourceCropRectPx"]
        right_source_crop_rect_px = Parse-PixelRect -Text $sourceSamplingFields["rightSourceCropRectPx"]
        source_crop_rect_state = $sourceSamplingFields["sourceCropRectState"]
        source_crop_rect_owner = $sourceSamplingFields["sourceCropRectOwner"]
    }
    broker_camera_provider = [ordered]@{
        status_present = $null -ne $brokerCameraProvider
        provider_status = $brokerCameraProvider
        projection_profile = $brokerProjectionProfile
        selected_pair = $brokerSelectedPair
        can_identify_left_right_pair_by_pose_x = if ($brokerCameraProvider -or $brokerProjectionProfile) { $null -ne $brokerSelectedPair } else { $null }
        evidence_state = if ($brokerCameraProvider) {
            if ($brokerSelectedPair) { "broker-reported-selected-pair" } else { "broker-status-present-no-selected-pair" }
        } elseif ($BrokerStatusPath -and (Test-Path -LiteralPath $BrokerStatusPath -PathType Leaf)) {
            "broker-status-file-present-but-no-camera-provider"
        } else {
            "broker-status-not-provided"
        }
        fallback_camera2_can_identify_left_right_pair_by_pose_x = $camera2CanIdentifyByPoseX
    }
}

$json = $summary | ConvertTo-Json -Depth 20
if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
    $parent = Split-Path -Parent $OutFile
    if ($parent) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    Set-Content -LiteralPath $OutFile -Value $json -Encoding UTF8
}
$json
