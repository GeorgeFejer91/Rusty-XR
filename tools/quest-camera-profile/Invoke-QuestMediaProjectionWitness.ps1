param(
    [Parameter(Mandatory = $true)]
    [string]$Serial,

    [string]$Adb = "adb",
    [string]$Hzdb = "hzdb",
    [string]$Python = "",
    [string]$RuntimeProfile = "camera-stereo-gpu-composite-performance-065",
    [ValidateSet("left-right", "right-left")]
    [string]$SourceEyeMapping = "left-right",
    [string]$RunRoot = "artifacts\adaptive-stereo-runs",
    [int]$Port = 8787,
    [int]$Width = 2048,
    [int]$Height = 1096,
    [int]$MediaProjectionDelayMs = 2500,
    [int]$ConsentTimeoutSeconds = 90,
    [int]$ReceiverMaxFrames = 10,
    [string[]]$ExtraOverride = @(),
    [switch]$Install,
    [string]$Apk = "",
    [switch]$KeepProximityOverride
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Resolve-PythonExecutable {
    param([string]$Requested)

    if (-not [string]::IsNullOrWhiteSpace($Requested)) {
        return $Requested
    }

    foreach ($candidate in @("python", "py")) {
        try {
            $version = & $candidate --version 2>&1
            if ($LASTEXITCODE -eq 0 -and $version) {
                return $candidate
            }
        }
        catch {
        }
    }

    throw "Could not find python or py on PATH for tools\media-pipeline\frame_receiver.py."
}

function Add-RgbaPngWriterType {
    if ("RustyXr.MediaProjectionWitness.RgbaPngWriter" -as [type]) {
        return
    }

    Add-Type -ReferencedAssemblies "System.Drawing" -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

namespace RustyXr.MediaProjectionWitness {
    public static class RgbaPngWriter {
        public static void Save(string rgbaPath, string pngPath, int width, int height) {
            byte[] rgba = File.ReadAllBytes(rgbaPath);
            int expected = checked(width * height * 4);
            if (rgba.Length != expected) {
                throw new InvalidOperationException(
                    "RGBA payload length " + rgba.Length + " did not match " + expected +
                    " for " + width + "x" + height);
            }
            byte[] bgra = new byte[rgba.Length];
            for (int i = 0; i < rgba.Length; i += 4) {
                bgra[i] = rgba[i + 2];
                bgra[i + 1] = rgba[i + 1];
                bgra[i + 2] = rgba[i];
                bgra[i + 3] = rgba[i + 3];
            }

            using (Bitmap bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb)) {
                Rectangle rect = new Rectangle(0, 0, width, height);
                BitmapData data = bitmap.LockBits(rect, ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
                try {
                    if (data.Stride == width * 4) {
                        Marshal.Copy(bgra, 0, data.Scan0, bgra.Length);
                    } else {
                        for (int y = 0; y < height; y++) {
                            IntPtr row = IntPtr.Add(data.Scan0, y * data.Stride);
                            Marshal.Copy(bgra, y * width * 4, row, width * 4);
                        }
                    }
                } finally {
                    bitmap.UnlockBits(data);
                }
                bitmap.Save(pngPath, ImageFormat.Png);
            }
        }
    }
}
'@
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

function Read-LatestFrameRecord {
    param([string]$LedgerPath)

    if (-not (Test-Path -LiteralPath $LedgerPath -PathType Leaf)) {
        return $null
    }

    $line = Get-Content -LiteralPath $LedgerPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1
    if (-not $line) {
        return $null
    }
    return $line | ConvertFrom-Json
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = (Resolve-Path (Join-Path $scriptDir "..\..")).Path
$alignmentRunner = Join-Path $scriptDir "Invoke-QuestStereoAlignmentRun.ps1"
$frameReceiver = Join-Path $repoRoot "tools\media-pipeline\frame_receiver.py"
if (-not (Test-Path -LiteralPath $frameReceiver -PathType Leaf)) {
    throw "Missing frame receiver: $frameReceiver"
}

$runId = (Get-Date -Format "yyyyMMdd-HHmmss") + "-mediaprojection-$SourceEyeMapping"
$witnessRoot = Join-Path $repoRoot (Join-Path $RunRoot $runId)
$receiverRoot = Join-Path $witnessRoot "mediaprojection-display-composite"
New-Item -ItemType Directory -Force -Path $receiverRoot | Out-Null

$pythonExe = Resolve-PythonExecutable -Requested $Python
$receiverStdout = Join-Path $receiverRoot "receiver-stdout.txt"
$receiverStderr = Join-Path $receiverRoot "receiver-stderr.txt"
$ledgerPath = Join-Path $receiverRoot "frames.jsonl"
$receiverArgs = @(
    $frameReceiver,
    "--host", "127.0.0.1",
    "--port", $Port.ToString(),
    "--output", $receiverRoot,
    "--once",
    "--max-frames", $ReceiverMaxFrames.ToString(),
    "--prune-previous-payloads"
)

Write-Output "[witness] reversing tcp:$Port to host and starting MediaProjection receiver"
& $Adb -s $Serial reverse "tcp:$Port" "tcp:$Port" | Write-Output
$receiverProcess = Start-Process `
    -FilePath $pythonExe `
    -ArgumentList $receiverArgs `
    -RedirectStandardOutput $receiverStdout `
    -RedirectStandardError $receiverStderr `
    -WindowStyle Hidden `
    -PassThru

try {
    $overrides = @(
        "rustyxr.mediaProjection=true",
        "rustyxr.mediaProjectionPort=$Port",
        "rustyxr.mediaProjectionWidth=$Width",
        "rustyxr.mediaProjectionHeight=$Height",
        "rustyxr.mediaProjectionDelayMs=$MediaProjectionDelayMs"
    ) + @($ExtraOverride)

    Write-Output "[witness] launching APK profile with MediaProjection enabled"
    Write-Output "[witness] when the headset asks, select Entire view and Share"
    $alignmentArgs = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", $alignmentRunner,
        "-Serial", $Serial,
        "-Adb", $Adb,
        "-Hzdb", $Hzdb,
        "-RuntimeProfile", $RuntimeProfile,
        "-RunRoot", $RunRoot,
        "-SourceEyeMapping", $SourceEyeMapping,
        "-ExtraOverride"
    ) + $overrides
    if ($Install) {
        $alignmentArgs += "-Install"
        if (-not [string]::IsNullOrWhiteSpace($Apk)) {
            $alignmentArgs += @("-Apk", $Apk)
        }
    }
    if ($KeepProximityOverride) {
        $alignmentArgs += "-KeepProximityOverride"
    }

    Push-Location $repoRoot
    try {
        $alignmentOutput = & powershell @alignmentArgs 2>&1
    }
    finally {
        Pop-Location
    }
    $alignmentOutput | ForEach-Object { Write-Output $_ }

    $deadline = (Get-Date).AddSeconds($ConsentTimeoutSeconds)
    $record = $null
    do {
        $record = Read-LatestFrameRecord -LedgerPath $ledgerPath
        if ($record) {
            break
        }
        if ($receiverProcess.HasExited) {
            break
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    $pngPath = $null
    $leftPath = $null
    $rightPath = $null
    $status = "no-frame"
    if ($record) {
        Add-RgbaPngWriterType
        $payloadPath = [string]$record.payload_path
        $pngPath = Join-Path $receiverRoot "display-composite-latest.png"
        $leftPath = Join-Path $receiverRoot "display-composite-left.png"
        $rightPath = Join-Path $receiverRoot "display-composite-right.png"
        [RustyXr.MediaProjectionWitness.RgbaPngWriter]::Save(
            $payloadPath,
            $pngPath,
            [int]$record.width,
            [int]$record.height)
        Split-StereoImage -InputPath $pngPath -LeftOutputPath $leftPath -RightOutputPath $rightPath
        $status = "frame-captured"
    }

    $summary = [ordered]@{
        schemaVersion = "rusty.xr.quest-mediaprojection-witness.v1"
        capturedAt = (Get-Date).ToString("o")
        serial = $Serial
        runtimeProfile = $RuntimeProfile
        sourceEyeMapping = $SourceEyeMapping
        route = "mediaprojection_display_composite"
        routeLimit = "Flattened app/display witness after Android MediaProjection consent; not a raw compositor layer graph and not lens-timewarp output."
        status = $status
        receiverRoot = $receiverRoot
        ledger = $ledgerPath
        latestFrame = $record
        png = $pngPath
        leftEye = $leftPath
        rightEye = $rightPath
        consentInstruction = "If status is no-frame, put on the headset, select Entire view, then Share on the MediaProjection prompt, and rerun."
    }
    $summaryPath = Join-Path $witnessRoot "mediaprojection-witness-summary.json"
    $summary | ConvertTo-Json -Depth 8 | Set-Content -Encoding utf8 -Path $summaryPath
    Write-Output $summaryPath
}
finally {
    if ($receiverProcess -and -not $receiverProcess.HasExited) {
        Stop-Process -Id $receiverProcess.Id -Force
    }
}
