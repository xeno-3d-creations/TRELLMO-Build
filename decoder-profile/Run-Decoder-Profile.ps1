param(
    [string]$App = "$env:USERPROFILE\OneDrive\Desktop\Xeno3D_FULL_APP\TRELLMO_ISNET_EXISTING_FOLDER_LINK_FIXED_WINDOWS\TRELLMO_MATRIX_REBUILD",
    [string]$Runtime,
    [string]$Image
)

$ErrorActionPreference = 'Stop'

function Save-DecoderSummary {
    param([Parameter(Mandatory = $true)][string]$RunDirectory)
    $ErrorActionPreference = 'Stop'
    $lines = Get-Content -LiteralPath (Join-Path $RunDirectory 'native-stdout.log')
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $rows = foreach ($line in $lines) {
        if ($line -match '\[cond-v\] (shape_dec|tex_dec|sparse_upsample) stage(\d+) C=(\d+) N=(\d+): neighbor_table ([\d.]+) \| convnext x(\d+) ([\d.]+) \| c2s(\+head)? ([\d.]+)\s*-> N=(\d+)') {
            [pscustomobject]@{
                Decoder = $Matches[1]
                Stage = [int]$Matches[2]
                Channels = [int]$Matches[3]
                VoxelsIn = [int]$Matches[4]
                NeighborTableSeconds = [double]::Parse($Matches[5], $culture)
                ConvNeXtBlocks = [int]$Matches[6]
                ConvNeXtSeconds = [double]::Parse($Matches[7], $culture)
                SubdivisionIncludesFinalHead = [bool]$Matches[8]
                SubdivisionSeconds = [double]::Parse($Matches[9], $culture)
                VoxelsOut = [int]$Matches[10]
            }
        }
    }
    if (-not $rows) { throw 'The worker logged no decoder stage laps. Keep native-stdout.log and native-stderr.log.' }
    $rows | Export-Csv -NoTypeInformation -LiteralPath (Join-Path $RunDirectory 'decoder-stages.csv')
    $summary = foreach ($decoder in 'sparse_upsample', 'shape_dec', 'tex_dec') {
        $stages = @($rows | Where-Object Decoder -eq $decoder)
        if ($stages.Count -eq 0) { continue }
        [pscustomobject]@{
            Decoder = $decoder
            Stages = $stages.Count
            NeighborTableSeconds = [math]::Round(($stages | Measure-Object NeighborTableSeconds -Sum).Sum, 2)
            ConvNeXtSeconds = [math]::Round(($stages | Measure-Object ConvNeXtSeconds -Sum).Sum, 2)
            SubdivisionSeconds = [math]::Round(($stages | Measure-Object SubdivisionSeconds -Sum).Sum, 2)
        }
    }
    $summary | Export-Csv -NoTypeInformation -LiteralPath (Join-Path $RunDirectory 'decoder-summary.csv')
    $summary | Format-Table -AutoSize
    foreach ($decoder in 'shape_dec', 'tex_dec') {
        $stages = @($rows | Where-Object Decoder -eq $decoder)
        if (($stages.Stage | Sort-Object) -join ',' -ne '0,1,2,3') {
            Write-Warning "Missing or repeated stages for $decoder. Treat the CSV as partial."
        }
    }
}

function Read-NewLines($Path, $State) {
    # Read complete lines only. Some progress updates use carriage returns.
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $stream.Position = $State.Offset
        $reader = New-Object IO.StreamReader -ArgumentList $stream
        try {
            $newText = $reader.ReadToEnd()
            $State.Offset = $stream.Position
        } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
    $lines = ($State.Pending + $newText) -split '[\r\n]+'
    $State.Pending = $lines[-1]
    for ($i = 0; $i -lt $lines.Count - 1; $i++) {
        if ($lines[$i]) { $lines[$i] }
    }
}

if (Get-Process -Name 'trellis-server*' -ErrorAction SilentlyContinue) {
    throw 'Close TRELLMO and its server before starting the trial so the GPU is available.'
}
if (-not $Runtime) { $Runtime = Join-Path $App 'Pixal3D_Installed\runtime-XENO-SV' }
$Runtime = (Resolve-Path -LiteralPath $Runtime).ProviderPath
$mvModels = Join-Path $App 'Pixal3D_Installed\models'
$svModels = Join-Path $App 'Pixal3D_Installed\models-sv'
foreach ($directory in $mvModels, $svModels) {
    if (-not (Test-Path -LiteralPath (Join-Path $directory 'pixal3d-models.json') -PathType Leaf)) {
        throw "Missing model manifest in $directory"
    }
}

if (-not $Image) {
    $savedImage = Join-Path $env:USERPROFILE 'TRELLMO-HR-Trial-20261212-142953-901\input.png'
    if (-not (Test-Path -LiteralPath $savedImage -PathType Leaf)) {
        $savedImage = Join-Path $env:USERPROFILE 'TRELLMO-Sparse-Experiments-20261212-114601\isnet-output\view0.png'
    }
    if (Test-Path -LiteralPath $savedImage -PathType Leaf) {
        $Image = $savedImage
    } else {
        Add-Type -AssemblyName System.Windows.Forms
        $picker = New-Object Windows.Forms.OpenFileDialog
        try {
            $picker.Title = 'Choose the prepared single-view PNG from the earlier TRELLMO test'
            $picker.Filter = 'PNG image (*.png)|*.png'
            if ($picker.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
            $Image = $picker.FileName
        } finally { $picker.Dispose() }
    }
}
$Image = (Resolve-Path -LiteralPath $Image).ProviderPath
if ([IO.Path]::GetExtension($Image) -ine '.png') { throw 'Choose a prepared PNG.' }

$port = 18080
if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
    throw "Local port $port is occupied."
}
$runDir = Join-Path $env:USERPROFILE ("TRELLMO-Decoder-Profile-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
$runtimeCopy = Join-Path $runDir 'trial-runtime'
New-Item -ItemType Directory -Path $runtimeCopy -Force | Out-Null
foreach ($name in 'trellis-server.exe', 'trellis-server-native.exe') {
    Copy-Item -LiteralPath (Join-Path $Runtime $name) -Destination $runtimeCopy
}
Get-ChildItem -LiteralPath $Runtime -File -Filter '*.dll' | Copy-Item -Destination $runtimeCopy
$inputPng = Join-Path $runDir 'input.png'
Copy-Item -LiteralPath $Image -Destination $inputPng
$server = Join-Path $runtimeCopy 'trellis-server.exe'
$steps = 1

$baseUrl = "http://127.0.0.1:$port"
$serverArgs = '--host 127.0.0.1 --port {0} --models "{1}" --models-sv "{2}" --profile-cond' -f $port, $mvModels, $svModels

[ordered]@{
    Runtime = $Runtime
    NativeSHA256 = (Get-FileHash -LiteralPath (Join-Path $runtimeCopy 'trellis-server-native.exe')).Hash
    AdapterSHA256 = (Get-FileHash -LiteralPath $server).Hash
    Image = $Image
    ImageSHA256 = (Get-FileHash -LiteralPath $inputPng).Hash
    Seed = 42
    Fov = 0.514355
    RequestedResolution = 1024
    TokenBudget = 8333
    Steps = "$steps/$steps/$steps"
    HRQueryChunk = 512
    Profiler = "Native per-stage decoder wall time"
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $runDir 'settings.json')
Write-Host "Image $Image"
Write-Host "Results $runDir"

$stdout = Join-Path $runDir 'native-stdout.log'
$stderr = Join-Path $runDir 'native-stderr.log'
$glb = Join-Path $runDir 'result.glb'
$serverProcess = $null
$requestProcess = $null
$timer = [Diagnostics.Stopwatch]::new()
$profileEnv = @{
    TRELLMO_FA_QUERY_CHUNK = '512'
    GGML_VK_PERF_LOGGER = $null
}
Write-Host 'One normal-guidance single-view run through shape and texture decode. Stops before GLB export.'
try {
    $previous = @{}
    try {
        foreach ($name in $profileEnv.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $profileEnv[$name], 'Process')
        }
        $serverProcess = Start-Process -FilePath $server -ArgumentList $serverArgs -WorkingDirectory $runtimeCopy -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    } finally {
        foreach ($name in $previous.Keys) {
            [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
        }
    }
    $ready = $false
    for ($i = 0; $i -lt 45; $i++) {
        if ($serverProcess.HasExited) { throw 'Trial server exited during startup.' }
        try {
            $ready = (Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/health" -TimeoutSec 2).StatusCode -eq 200
            if ($ready) { break }
        } catch { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw 'Trial server did not become ready.' }

    $curlArgs = '--silent --show-error --fail --max-time 5400 --form "image=@{0};type=image/png" --form-string resolution=1024 --form-string seed=42 --form-string fov=0.514355 --form-string uv=xatlas --form-string steps_ss={1} --form-string steps_shape={1} --form-string steps_texture={1} --form-string refinement_tokens=8333 --output "{2}" {3}/generate-sv' -f $inputPng, $steps, $glb, $baseUrl
    $timer.Start()
    $requestProcess = Start-Process -FilePath (Get-Command curl.exe).Source -ArgumentList $curlArgs -RedirectStandardError (Join-Path $runDir 'request-error.log') -PassThru
    $outState = @{ Offset = 0L; Pending = '' }
    $errState = @{ Offset = 0L; Pending = '' }
    $nextHeartbeat = 20
    $textureFinished = $false
    while ($true) {
        $requestExited = $requestProcess.HasExited
        foreach ($line in @((Read-NewLines $stdout $outState); (Read-NewLines $stderr $errState))) {
            if ($line -match '\[cond\] tex_decode \(decoder stages\) \([\d.]+s\)') {
                $textureFinished = $true
            }
            if ($line -match '\[[1-6]/6\]|\[flow\]|HR FA query chunk|Vulkan refinement:|ErrorDeviceLost|exception|\[budget\]|\[cond-v\] (shape_dec|tex_dec|sparse_upsample)|\[cond\] (shape_decode|tex_decode)') {
                Write-Host $line
            }
        }
        if ($textureFinished) {
            Write-Host 'Texture decode finished. Ending the trial before export.'
            break
        }
        if ($requestExited) {
            throw "The request ended before texture decode completed. See request-error.log and the native logs in $runDir."
        }
        if ($timer.Elapsed.TotalSeconds -ge $nextHeartbeat) {
            Write-Host ('Native request elapsed {0:mm\:ss}' -f $timer.Elapsed)
            $nextHeartbeat += 20
        }
        Start-Sleep -Seconds 1
    }
} finally {
    if ($null -ne $serverProcess -and -not $serverProcess.HasExited) {
        & taskkill.exe /PID $serverProcess.Id /T /F | Out-Null
        if (-not $serverProcess.WaitForExit(10000)) { Write-Warning 'Trial server is still running.' }
    }
    if ($null -ne $requestProcess -and -not $requestProcess.HasExited) { $requestProcess.Kill() }
}

try {
    Save-DecoderSummary -RunDirectory $runDir
} finally {
    Write-Host "Results and logs $runDir"
    Invoke-Item -LiteralPath $runDir
}
