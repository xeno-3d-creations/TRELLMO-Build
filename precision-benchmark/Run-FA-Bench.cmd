@echo off
cd /d "%~dp0"
set "gpu=%~1"
if not defined gpu set "gpu=0"
echo Close TRELLMO first. Testing BF16 and FP16 storage with FP32 accumulation.
set "GGML_VK_PERF_LOGGER="
for %%Q in (512 6933) do (
    echo Testing %%Q queries. Results will print as each configuration finishes.
    powershell.exe -NoProfile -Command "& '.\trellmo-fa-bench.exe' '%gpu%' '%%Q' 2>&1 | Tee-Object -FilePath 'kv-precision-%%Q.log'; exit $LASTEXITCODE"
    if errorlevel 1 echo Test exited with an error. Send the log.
)
echo Send both kv-precision CSVs and logs.
echo Results folder: "%~dp0"
start "" explorer.exe "%~dp0."
pause
