[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$pythonPath = Join-Path $projectRoot '.venv\Scripts\python.exe'
$uiPath = Join-Path $projectRoot 'ui.ps1'

if (-not (Test-Path -LiteralPath $pythonPath -PathType Leaf)) {
    throw "Python environment not found: $pythonPath"
}

Push-Location $projectRoot
try {
    & $pythonPath -m unittest discover -s tests -p 'test_*.py' -v
    if ($LASTEXITCODE -ne 0) { throw 'Python tests failed.' }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File $uiPath -SmokeTest
    if ($LASTEXITCODE -ne 0) { throw 'UI smoke test failed.' }
} finally {
    Pop-Location
}
