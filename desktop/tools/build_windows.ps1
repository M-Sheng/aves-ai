$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$desktop = Split-Path -Parent $here
$repo = Split-Path -Parent $desktop
$workspace = Split-Path -Parent $repo
$buildVenv = Join-Path $workspace 'work\aves-desktop-build-venv\Scripts\python.exe'
if (Test-Path -LiteralPath $buildVenv) {
  $python = $buildVenv
} else {
  $python = 'python'
}

$distRoot = Join-Path $desktop 'dist'
$workRoot = Join-Path $workspace 'work\aves-desktop-pyinstaller'
$appDir = Join-Path $distRoot 'AvesAIDesktop'

Push-Location $desktop
try {
  & $python -m PyInstaller `
    --noconfirm --clean --onedir --windowed `
    --name AvesAIDesktop `
    --icon (Join-Path $desktop 'aves_desktop\data\logo.ico') `
    --add-data (Join-Path $desktop 'aves_desktop\data;aves_desktop\data') `
    --paths $desktop `
    --collect-all onnxruntime `
    --hidden-import onnxruntime.capi._pybind_state `
    --distpath $distRoot `
    --workpath $workRoot `
    --specpath $workRoot `
    (Join-Path $desktop 'entrypoint.py')
  if ($LASTEXITCODE -ne 0) { throw "PyInstaller 失败，退出码 $LASTEXITCODE" }
} finally {
  Pop-Location
}

$modelsTarget = Join-Path $appDir 'models'
if (Test-Path -LiteralPath $modelsTarget) { Remove-Item -LiteralPath $modelsTarget -Recurse -Force }
Copy-Item -LiteralPath (Join-Path $desktop 'models') -Destination $modelsTarget -Recurse -Force
Copy-Item -LiteralPath (Join-Path $here 'PORTABLE_README.txt') -Destination (Join-Path $appDir '使用说明.txt') -Force

$outputs = Join-Path $workspace 'outputs'
New-Item -ItemType Directory -Force -Path $outputs | Out-Null
$portable = Join-Path $outputs 'AvesAIDesktop-win64'
if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Recurse -Force }
Copy-Item -LiteralPath $appDir -Destination $portable -Recurse -Force
$zip = Join-Path $outputs 'AvesAIDesktop-1.0.0-win64.zip'
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Compress-Archive -Path (Join-Path $portable '*') -DestinationPath $zip -CompressionLevel Optimal

Write-Host "便携目录：$portable"
Write-Host "压缩包：$zip"
