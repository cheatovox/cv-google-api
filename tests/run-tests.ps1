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

    $draftTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cv-google-draft-test-{0}" -f [Guid]::NewGuid().ToString('N'))
    [System.IO.Directory]::CreateDirectory($draftTestRoot) | Out-Null
    $draftVideoPath = Join-Path $draftTestRoot 'fixture.mp4'
    $draftPath = Join-Path $draftTestRoot 'upload-draft.json'
    [System.IO.File]::WriteAllBytes($draftVideoPath, [System.Text.Encoding]::UTF8.GetBytes('local test video fixture'))
    $draftVideo = Get-Item -LiteralPath $draftVideoPath
    $draft = [ordered]@{
        schemaVersion = 1
        source = [ordered]@{
            path = $draftVideo.FullName
            size = [Int64]$draftVideo.Length
            lastWriteTimeUtc = $draftVideo.LastWriteTimeUtc.ToString('o')
            sha256 = (Get-FileHash -LiteralPath $draftVideoPath -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        metadata = [ordered]@{
            title = 'Validated Qwen draft'
            description = 'Review this generated description before uploading.'
            tags = @('CheatoVox', 'Qwen draft')
            category_id = '20'
            privacy_status = 'private'
            made_for_kids = $false
            notify_subscribers = $false
            default_language = 'en'
        }
    }
    [System.IO.File]::WriteAllText($draftPath, ($draft | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File $uiPath -SmokeTest -DraftPath $draftPath -OpenUploadDialog
    if ($LASTEXITCODE -ne 0) { throw 'Draft-prefill UI smoke test failed.' }
} finally {
    if ($draftPath -and (Test-Path -LiteralPath $draftPath -PathType Leaf)) { Remove-Item -LiteralPath $draftPath -Force }
    if ($draftVideoPath -and (Test-Path -LiteralPath $draftVideoPath -PathType Leaf)) { Remove-Item -LiteralPath $draftVideoPath -Force }
    if ($draftTestRoot -and (Test-Path -LiteralPath $draftTestRoot -PathType Container)) { Remove-Item -LiteralPath $draftTestRoot -Force }
    Pop-Location
}
