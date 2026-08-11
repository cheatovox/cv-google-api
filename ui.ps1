[CmdletBinding()]
param(
    # Constructs and disposes the form without contacting Google.
    [switch]$SmokeTest
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ActiveProcess = $null
$script:StdOutTask = $null
$script:StdErrTask = $null
$script:VideoUrl = $null
$script:UploadProcess = $null
$script:UploadStdOutTask = $null
$script:UploadStdErrTask = $null
$script:UploadOperationDirectory = $null
$script:UploadEventsPath = $null
$script:UploadCancelPath = $null
$script:UploadEventLineCount = 0
$script:UploadedVideoUrl = $null

function ConvertTo-NativeArgument {
    param([AllowEmptyString()][string]$Argument)

    if ($Argument.Length -eq 0) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashCount = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq [char]92) {
            $backslashCount++
            continue
        }
        if ($character -eq [char]34) {
            [void]$builder.Append([char]92, (($backslashCount * 2) + 1))
            [void]$builder.Append($character)
            $backslashCount = 0
            continue
        }
        if ($backslashCount -gt 0) {
            [void]$builder.Append([char]92, $backslashCount)
            $backslashCount = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashCount -gt 0) {
        [void]$builder.Append([char]92, ($backslashCount * 2))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Join-NativeArguments {
    param([string[]]$Arguments)
    return (($Arguments | ForEach-Object { ConvertTo-NativeArgument -Argument $_ }) -join ' ')
}

function Format-Count {
    param($Value)
    if ($null -eq $Value) { return '--' }
    try { return ([UInt64]$Value).ToString('N0') } catch { return [string]$Value }
}

function Format-DateTime {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'Unknown' }
    try {
        return ([DateTimeOffset]::Parse($Value)).ToLocalTime().ToString('MMM d, yyyy h:mm tt')
    } catch {
        return $Value
    }
}

function Format-ByteCount {
    param([UInt64]$Bytes)
    if ($Bytes -ge 1TB) { return '{0:N1} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N1} KB' -f ($Bytes / 1KB) }
    return "$Bytes bytes"
}

function Show-UploadError {
    param([string]$Message)
    [void][System.Windows.Forms.MessageBox]::Show(
        $uploadForm,
        $Message,
        'Upload One Video',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    )
}

function Set-UploadBusy {
    param([bool]$Busy)

    $txtUploadFile.Enabled = -not $Busy
    $btnBrowseUpload.Enabled = -not $Busy
    $txtUploadTitle.Enabled = -not $Busy
    $txtUploadDescription.Enabled = -not $Busy
    $txtUploadTags.Enabled = -not $Busy
    $cmbUploadCategory.Enabled = -not $Busy
    $cmbUploadPrivacy.Enabled = -not $Busy
    $cmbUploadAudience.Enabled = -not $Busy
    $chkNotifySubscribers.Enabled = -not $Busy
    $btnStartUpload.Enabled = -not $Busy
    $btnCancelUpload.Enabled = $Busy
    $btnCloseUpload.Enabled = -not $Busy
    $btnUploadOne.Enabled = -not $Busy

    if ($Busy) {
        $uploadProgress.Style = [System.Windows.Forms.ProgressBarStyle]::Blocks
        $uploadProgress.Value = 0
        $lblUploadStatus.Text = 'Preparing upload...'
        $lblUploadStatus.ForeColor = [System.Drawing.Color]::FromArgb(48, 87, 130)
    }
}

function Remove-UploadOperationDirectory {
    if ([string]::IsNullOrWhiteSpace($script:UploadOperationDirectory) -or
        -not [System.IO.Directory]::Exists($script:UploadOperationDirectory)) {
        $script:UploadOperationDirectory = $null
        return
    }

    $operationsRoot = [System.IO.Path]::GetFullPath(
        (Join-Path ([System.IO.Path]::GetTempPath()) 'CheatoVoxYouTube')
    ).TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $candidate = [System.IO.Path]::GetFullPath($script:UploadOperationDirectory)
    if (-not $candidate.StartsWith($operationsRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $lblUploadStatus.Text = 'Refusing to clean an unexpected temporary path.'
        return
    }

    try {
        Remove-Item -LiteralPath $candidate -Recurse -Force -ErrorAction Stop
    } catch {
        $lblUploadStatus.Text = "Temporary upload data could not be removed: $($_.Exception.Message)"
    }
    $script:UploadOperationDirectory = $null
    $script:UploadEventsPath = $null
    $script:UploadCancelPath = $null
    $script:UploadEventLineCount = 0
}

function Read-UploadEvents {
    if ([string]::IsNullOrWhiteSpace($script:UploadEventsPath) -or
        -not (Test-Path -LiteralPath $script:UploadEventsPath -PathType Leaf)) {
        return
    }

    try { $lines = [System.IO.File]::ReadAllLines($script:UploadEventsPath) } catch { return }
    if ($script:UploadEventLineCount -gt $lines.Count) { $script:UploadEventLineCount = 0 }

    for ($index = $script:UploadEventLineCount; $index -lt $lines.Count; $index++) {
        if ([string]::IsNullOrWhiteSpace($lines[$index])) { continue }
        try { $uploadEvent = $lines[$index] | ConvertFrom-Json -ErrorAction Stop } catch { continue }

        if ($uploadEvent.event -eq 'cancelled') {
            $lblUploadStatus.Text = $uploadEvent.message
            $lblUploadStatus.ForeColor = [System.Drawing.Color]::DarkOrange
        } elseif (-not [string]::IsNullOrWhiteSpace($uploadEvent.message)) {
            $lblUploadStatus.Text = $uploadEvent.message
        }

        if ($null -ne $uploadEvent.current -and $null -ne $uploadEvent.total -and [UInt64]$uploadEvent.total -gt 0) {
            $current = [Math]::Min([UInt64]$uploadEvent.current, [UInt64]$uploadEvent.total)
            $total = [UInt64]$uploadEvent.total
            $percent = [Math]::Min(100, [Math]::Floor(($current / [double]$total) * 100))
            $uploadProgress.Value = [int]$percent
            $lblUploadStatus.Text = "$($uploadEvent.message) $percent% ($(Format-ByteCount $current) / $(Format-ByteCount $total))"
        }
        if (-not [string]::IsNullOrWhiteSpace($uploadEvent.url)) {
            $script:UploadedVideoUrl = $uploadEvent.url
        }
    }
    $script:UploadEventLineCount = $lines.Count
}

function Get-UploadTags {
    $tags = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($value in $txtUploadTags.Text.Split(',')) {
        $tag = $value.Trim()
        $key = $tag.ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($tag) -and -not $seen.ContainsKey($key)) {
            $tags.Add($tag)
            $seen[$key] = $true
        }
    }
    return $tags.ToArray()
}

function Get-UploadTagCharacterCount {
    param([string[]]$Tags)
    $total = [Math]::Max(0, $Tags.Count - 1)
    foreach ($tag in $Tags) {
        $total += $tag.Length
        if ($tag.Contains(' ')) { $total += 2 }
    }
    return $total
}

function Start-SingleVideoUpload {
    if ($null -ne $script:UploadProcess -and -not $script:UploadProcess.HasExited) { return }
    if ($null -ne $script:ActiveProcess -and -not $script:ActiveProcess.HasExited) {
        Show-UploadError 'Wait for the channel refresh to finish before uploading.'
        return
    }

    $videoPath = $txtUploadFile.Text.Trim()
    if (-not (Test-Path -LiteralPath $videoPath -PathType Leaf)) {
        Show-UploadError 'Choose one existing local video file.'
        return
    }
    $videoPath = [System.IO.Path]::GetFullPath($videoPath)
    $fileInfo = Get-Item -LiteralPath $videoPath
    if ($fileInfo.Length -le 0) {
        Show-UploadError 'The selected video file is empty.'
        return
    }
    if ([UInt64]$fileInfo.Length -gt [UInt64](256GB)) {
        Show-UploadError "The selected file exceeds YouTube's 256 GB limit."
        return
    }

    $title = $txtUploadTitle.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($title)) {
        Show-UploadError 'Enter a video title.'
        return
    }
    if ($title.Length -gt 100) {
        Show-UploadError 'The video title cannot exceed 100 characters.'
        return
    }
    if ($txtUploadDescription.Text.Length -gt 5000) {
        Show-UploadError 'The video description cannot exceed 5,000 characters.'
        return
    }

    $tags = @(Get-UploadTags)
    if ((Get-UploadTagCharacterCount -Tags $tags) -gt 500) {
        Show-UploadError "The combined tags exceed YouTube's 500-character limit."
        return
    }
    if ($cmbUploadCategory.SelectedItem -notmatch '^(\d+)\s+\|') {
        Show-UploadError 'Choose a video category.'
        return
    }
    $categoryId = $Matches[1]
    if ($cmbUploadAudience.SelectedIndex -eq 0) {
        Show-UploadError 'Choose whether this video is made for children.'
        return
    }

    $privacyStatus = ([string]$cmbUploadPrivacy.SelectedItem).ToLowerInvariant()
    $madeForKids = $cmbUploadAudience.SelectedIndex -eq 2
    $summary = @(
        "File: $videoPath",
        "Size: $(Format-ByteCount -Bytes ([UInt64]$fileInfo.Length))",
        "Title: $title",
        "Privacy: $privacyStatus",
        "Category: $($cmbUploadCategory.SelectedItem)",
        "Tags: $($tags.Count)",
        "Audience: $($cmbUploadAudience.SelectedItem)",
        "Notify subscribers: $($chkNotifySubscribers.Checked)",
        '',
        'Playlist assignment is not included in this single-video version.',
        '',
        'Start this single-video upload?'
    ) -join "`r`n"
    $choice = [System.Windows.Forms.MessageBox]::Show(
        $uploadForm,
        $summary,
        'Confirm YouTube Upload',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Warning,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    )
    if ($choice -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $pythonPath = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
    $workerPath = Join-Path $PSScriptRoot 'youtube_client.py'
    $tokenPath = Join-Path $PSScriptRoot 'token.json'
    foreach ($requiredPath in @($pythonPath, $workerPath, $tokenPath)) {
        if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
            Show-UploadError "Required local file not found: $requiredPath"
            return
        }
    }

    $operationsRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'CheatoVoxYouTube'
    [System.IO.Directory]::CreateDirectory($operationsRoot) | Out-Null
    $script:UploadOperationDirectory = Join-Path $operationsRoot ([Guid]::NewGuid().ToString('N'))
    [System.IO.Directory]::CreateDirectory($script:UploadOperationDirectory) | Out-Null
    $metadataPath = Join-Path $script:UploadOperationDirectory 'metadata.json'
    $script:UploadEventsPath = Join-Path $script:UploadOperationDirectory 'events.jsonl'
    $script:UploadCancelPath = Join-Path $script:UploadOperationDirectory 'cancel.requested'
    $script:UploadEventLineCount = 0
    $script:UploadedVideoUrl = $null

    $metadata = [ordered]@{
        title = $title
        description = $txtUploadDescription.Text
        tags = $tags
        category_id = $categoryId
        privacy_status = $privacyStatus
        made_for_kids = $madeForKids
        notify_subscribers = [bool]$chkNotifySubscribers.Checked
    }
    $json = $metadata | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($metadataPath, $json, (New-Object System.Text.UTF8Encoding($false)))

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $pythonPath
    $startInfo.Arguments = Join-NativeArguments -Arguments @(
        '-u', $workerPath, 'upload', '--token-file', $tokenPath,
        '--video-file', $videoPath, '--metadata-file', $metadataPath,
        '--events-file', $script:UploadEventsPath, '--cancel-file', $script:UploadCancelPath
    )
    $startInfo.WorkingDirectory = $PSScriptRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $script:UploadProcess = $process
        $script:UploadStdOutTask = $process.StandardOutput.ReadToEndAsync()
        $script:UploadStdErrTask = $process.StandardError.ReadToEndAsync()
        Set-UploadBusy -Busy $true
        $uploadTimer.Start()
    } catch {
        $process.Dispose()
        $script:UploadProcess = $null
        Remove-UploadOperationDirectory
        Set-UploadBusy -Busy $false
        Show-UploadError "Could not start the upload worker: $($_.Exception.Message)"
    }
}

function Set-Busy {
    param([bool]$Busy)
    $btnRefresh.Enabled = -not $Busy
    $btnUploadOne.Enabled = -not $Busy
    if ($Busy) {
        $progress.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
        $progress.MarqueeAnimationSpeed = 24
        $lblStatus.Text = 'Contacting YouTube...'
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(48, 87, 130)
    } else {
        $progress.MarqueeAnimationSpeed = 0
        $progress.Style = [System.Windows.Forms.ProgressBarStyle]::Blocks
        $progress.Value = 0
    }
}

function Show-SnapshotError {
    param([string]$Message)

    Set-Busy -Busy $false
    $lblStatus.Text = $Message
    $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
    $lblChannelName.Text = 'Channel unavailable'
    $lblChannelIdentity.Text = 'The saved token and API response were left unchanged.'
    $lblVideoTitle.Text = 'No video data loaded'
    $txtDescription.Text = ''
    $btnOpenVideo.Enabled = $false
    $script:VideoUrl = $null
}

function Show-Snapshot {
    param($Snapshot)

    $channel = $Snapshot.channel
    $lblChannelName.Text = if ([string]::IsNullOrWhiteSpace($channel.title)) { 'Unnamed channel' } else { $channel.title }
    $identityParts = @()
    if (-not [string]::IsNullOrWhiteSpace($channel.handle)) { $identityParts += $channel.handle }
    if (-not [string]::IsNullOrWhiteSpace($channel.id)) { $identityParts += "Channel ID: $($channel.id)" }
    $lblChannelIdentity.Text = $identityParts -join '  |  '
    $lblViewsValue.Text = Format-Count $channel.view_count
    if ($channel.subscribers_hidden) {
        $lblSubscribersValue.Text = 'Hidden'
    } else {
        $lblSubscribersValue.Text = Format-Count $channel.subscriber_count
    }
    $lblVideosValue.Text = Format-Count $channel.video_count

    $video = $Snapshot.video
    if ($null -eq $video) {
        $lblVideoTitle.Text = 'No uploaded video was returned'
        $lblVideoMeta.Text = 'The channel uploads playlist is empty or unavailable.'
        $lblVideoCounts.Text = ''
        $txtDescription.Text = ''
        $btnOpenVideo.Enabled = $false
        $script:VideoUrl = $null
    } else {
        $lblVideoTitle.Text = if ([string]::IsNullOrWhiteSpace($video.title)) { 'Untitled video' } else { $video.title }
        $privacy = if ([string]::IsNullOrWhiteSpace($video.privacy_status)) { 'unknown privacy' } else { $video.privacy_status }
        $lblVideoMeta.Text = "$(Format-DateTime $video.published_at)  |  $privacy  |  $($video.duration)"
        $lblVideoCounts.Text = "$(Format-Count $video.view_count) views   $(Format-Count $video.like_count) likes   $(Format-Count $video.comment_count) comments"
        $txtDescription.Text = $video.description
        $script:VideoUrl = $video.url
        $btnOpenVideo.Enabled = -not [string]::IsNullOrWhiteSpace($script:VideoUrl)
    }

    Set-Busy -Busy $false
    $lblStatus.Text = "Loaded $(Get-Date -Format 'h:mm:ss tt')"
    $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(42, 112, 62)
}

function Start-SnapshotLoad {
    if ($null -ne $script:ActiveProcess -and -not $script:ActiveProcess.HasExited) {
        return
    }

    $pythonPath = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
    $workerPath = Join-Path $PSScriptRoot 'youtube_client.py'
    $tokenPath = Join-Path $PSScriptRoot 'token.json'

    if (-not (Test-Path -LiteralPath $pythonPath -PathType Leaf)) {
        Show-SnapshotError 'Python environment not found. See README.md for the one-time setup command.'
        return
    }
    if (-not (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
        Show-SnapshotError 'The YouTube worker is missing.'
        return
    }
    if (-not (Test-Path -LiteralPath $tokenPath -PathType Leaf)) {
        Show-SnapshotError 'token.json was not found. No browser authorization was attempted.'
        return
    }

    Set-Busy -Busy $true
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $pythonPath
    $startInfo.Arguments = Join-NativeArguments -Arguments @('-u', $workerPath, 'snapshot', '--token-file', $tokenPath)
    $startInfo.WorkingDirectory = $PSScriptRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $script:ActiveProcess = $process
        $script:StdOutTask = $process.StandardOutput.ReadToEndAsync()
        $script:StdErrTask = $process.StandardError.ReadToEndAsync()
        $processTimer.Start()
    } catch {
        $process.Dispose()
        $script:ActiveProcess = $null
        Show-SnapshotError "Could not start the local YouTube worker: $($_.Exception.Message)"
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Cheato Vox YouTube'
$form.ClientSize = New-Object System.Drawing.Size(820, 588)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
$form.MaximizeBox = $false
$form.MinimizeBox = $true
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.BackColor = [System.Drawing.Color]::FromArgb(247, 248, 250)

$header = New-Object System.Windows.Forms.Panel
$header.Location = New-Object System.Drawing.Point(0, 0)
$header.Size = New-Object System.Drawing.Size(820, 76)
$header.BackColor = [System.Drawing.Color]::FromArgb(29, 37, 53)
$form.Controls.Add($header)

$lblAppTitle = New-Object System.Windows.Forms.Label
$lblAppTitle.Text = 'Cheato Vox YouTube'
$lblAppTitle.Location = New-Object System.Drawing.Point(20, 13)
$lblAppTitle.AutoSize = $true
$lblAppTitle.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 17)
$lblAppTitle.ForeColor = [System.Drawing.Color]::White
$header.Controls.Add($lblAppTitle)

$lblAppSubtitle = New-Object System.Windows.Forms.Label
$lblAppSubtitle.Text = 'Channel snapshot  |  one recent upload  |  single-video uploader'
$lblAppSubtitle.Location = New-Object System.Drawing.Point(22, 47)
$lblAppSubtitle.AutoSize = $true
$lblAppSubtitle.ForeColor = [System.Drawing.Color]::FromArgb(202, 211, 225)
$header.Controls.Add($lblAppSubtitle)

$grpChannel = New-Object System.Windows.Forms.GroupBox
$grpChannel.Text = 'Authenticated channel'
$grpChannel.Location = New-Object System.Drawing.Point(12, 88)
$grpChannel.Size = New-Object System.Drawing.Size(796, 143)
$grpChannel.BackColor = [System.Drawing.Color]::White
$form.Controls.Add($grpChannel)

$lblChannelName = New-Object System.Windows.Forms.Label
$lblChannelName.Text = 'Loading channel...'
$lblChannelName.Location = New-Object System.Drawing.Point(18, 25)
$lblChannelName.Size = New-Object System.Drawing.Size(748, 27)
$lblChannelName.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 14)
$lblChannelName.AutoEllipsis = $true
$grpChannel.Controls.Add($lblChannelName)

$lblChannelIdentity = New-Object System.Windows.Forms.Label
$lblChannelIdentity.Location = New-Object System.Drawing.Point(20, 54)
$lblChannelIdentity.Size = New-Object System.Drawing.Size(748, 20)
$lblChannelIdentity.ForeColor = [System.Drawing.Color]::DimGray
$lblChannelIdentity.AutoEllipsis = $true
$grpChannel.Controls.Add($lblChannelIdentity)

$lblViewsValue = New-Object System.Windows.Forms.Label
$lblViewsValue.Location = New-Object System.Drawing.Point(20, 82)
$lblViewsValue.Size = New-Object System.Drawing.Size(205, 23)
$lblViewsValue.Text = '--'
$lblViewsValue.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
$grpChannel.Controls.Add($lblViewsValue)

$lblViews = New-Object System.Windows.Forms.Label
$lblViews.Location = New-Object System.Drawing.Point(20, 107)
$lblViews.Size = New-Object System.Drawing.Size(205, 18)
$lblViews.Text = 'Channel views'
$lblViews.ForeColor = [System.Drawing.Color]::DimGray
$grpChannel.Controls.Add($lblViews)

$lblSubscribersValue = New-Object System.Windows.Forms.Label
$lblSubscribersValue.Location = New-Object System.Drawing.Point(287, 82)
$lblSubscribersValue.Size = New-Object System.Drawing.Size(205, 23)
$lblSubscribersValue.Text = '--'
$lblSubscribersValue.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
$grpChannel.Controls.Add($lblSubscribersValue)

$lblSubscribers = New-Object System.Windows.Forms.Label
$lblSubscribers.Location = New-Object System.Drawing.Point(287, 107)
$lblSubscribers.Size = New-Object System.Drawing.Size(205, 18)
$lblSubscribers.Text = 'Subscribers'
$lblSubscribers.ForeColor = [System.Drawing.Color]::DimGray
$grpChannel.Controls.Add($lblSubscribers)

$lblVideosValue = New-Object System.Windows.Forms.Label
$lblVideosValue.Location = New-Object System.Drawing.Point(554, 82)
$lblVideosValue.Size = New-Object System.Drawing.Size(205, 23)
$lblVideosValue.Text = '--'
$lblVideosValue.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
$grpChannel.Controls.Add($lblVideosValue)

$lblVideos = New-Object System.Windows.Forms.Label
$lblVideos.Location = New-Object System.Drawing.Point(554, 107)
$lblVideos.Size = New-Object System.Drawing.Size(205, 18)
$lblVideos.Text = 'Uploaded videos'
$lblVideos.ForeColor = [System.Drawing.Color]::DimGray
$grpChannel.Controls.Add($lblVideos)

$grpVideo = New-Object System.Windows.Forms.GroupBox
$grpVideo.Text = 'Most recent upload'
$grpVideo.Location = New-Object System.Drawing.Point(12, 242)
$grpVideo.Size = New-Object System.Drawing.Size(796, 282)
$grpVideo.BackColor = [System.Drawing.Color]::White
$form.Controls.Add($grpVideo)

$lblVideoTitle = New-Object System.Windows.Forms.Label
$lblVideoTitle.Text = 'Loading video...'
$lblVideoTitle.Location = New-Object System.Drawing.Point(18, 25)
$lblVideoTitle.Size = New-Object System.Drawing.Size(620, 29)
$lblVideoTitle.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 12)
$lblVideoTitle.AutoEllipsis = $true
$grpVideo.Controls.Add($lblVideoTitle)

$btnOpenVideo = New-Object System.Windows.Forms.Button
$btnOpenVideo.Text = 'Open video'
$btnOpenVideo.Location = New-Object System.Drawing.Point(658, 23)
$btnOpenVideo.Size = New-Object System.Drawing.Size(110, 30)
$btnOpenVideo.Enabled = $false
$grpVideo.Controls.Add($btnOpenVideo)

$lblVideoMeta = New-Object System.Windows.Forms.Label
$lblVideoMeta.Location = New-Object System.Drawing.Point(20, 59)
$lblVideoMeta.Size = New-Object System.Drawing.Size(748, 20)
$lblVideoMeta.ForeColor = [System.Drawing.Color]::DimGray
$grpVideo.Controls.Add($lblVideoMeta)

$lblVideoCounts = New-Object System.Windows.Forms.Label
$lblVideoCounts.Location = New-Object System.Drawing.Point(20, 83)
$lblVideoCounts.Size = New-Object System.Drawing.Size(748, 22)
$lblVideoCounts.ForeColor = [System.Drawing.Color]::FromArgb(48, 87, 130)
$grpVideo.Controls.Add($lblVideoCounts)

$lblDescription = New-Object System.Windows.Forms.Label
$lblDescription.Text = 'Description'
$lblDescription.Location = New-Object System.Drawing.Point(17, 115)
$lblDescription.AutoSize = $true
$grpVideo.Controls.Add($lblDescription)

$txtDescription = New-Object System.Windows.Forms.TextBox
$txtDescription.Location = New-Object System.Drawing.Point(20, 138)
$txtDescription.Size = New-Object System.Drawing.Size(748, 121)
$txtDescription.Multiline = $true
$txtDescription.ReadOnly = $true
$txtDescription.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtDescription.BackColor = [System.Drawing.Color]::White
$grpVideo.Controls.Add($txtDescription)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(14, 546)
$lblStatus.Size = New-Object System.Drawing.Size(315, 23)
$lblStatus.Text = 'Ready'
$lblStatus.AutoEllipsis = $true
$form.Controls.Add($lblStatus)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Location = New-Object System.Drawing.Point(334, 548)
$progress.Size = New-Object System.Drawing.Size(104, 17)
$form.Controls.Add($progress)

$btnUploadOne = New-Object System.Windows.Forms.Button
$btnUploadOne.Location = New-Object System.Drawing.Point(448, 541)
$btnUploadOne.Size = New-Object System.Drawing.Size(140, 31)
$btnUploadOne.Text = 'Upload one video...'
$btnUploadOne.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$form.Controls.Add($btnUploadOne)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Location = New-Object System.Drawing.Point(596, 541)
$btnRefresh.Size = New-Object System.Drawing.Size(94, 31)
$btnRefresh.Text = 'Refresh'
$form.Controls.Add($btnRefresh)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Location = New-Object System.Drawing.Point(706, 541)
$btnClose.Size = New-Object System.Drawing.Size(102, 31)
$btnClose.Text = 'Close'
$form.Controls.Add($btnClose)
$form.CancelButton = $btnClose

$uploadForm = New-Object System.Windows.Forms.Form
$uploadForm.Text = 'Upload One Video - Cheato Vox YouTube'
$uploadForm.ClientSize = New-Object System.Drawing.Size(780, 735)
$uploadForm.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
$uploadForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
$uploadForm.MaximizeBox = $false
$uploadForm.MinimizeBox = $false
$uploadForm.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$uploadForm.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$uploadForm.BackColor = [System.Drawing.Color]::FromArgb(247, 248, 250)

$uploadHeader = New-Object System.Windows.Forms.Panel
$uploadHeader.Location = New-Object System.Drawing.Point(0, 0)
$uploadHeader.Size = New-Object System.Drawing.Size(780, 66)
$uploadHeader.BackColor = [System.Drawing.Color]::FromArgb(29, 37, 53)
$uploadForm.Controls.Add($uploadHeader)

$lblUploadHeading = New-Object System.Windows.Forms.Label
$lblUploadHeading.Text = 'Upload one video'
$lblUploadHeading.Location = New-Object System.Drawing.Point(18, 9)
$lblUploadHeading.AutoSize = $true
$lblUploadHeading.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 16)
$lblUploadHeading.ForeColor = [System.Drawing.Color]::White
$uploadHeader.Controls.Add($lblUploadHeading)

$lblUploadSubheading = New-Object System.Windows.Forms.Label
$lblUploadSubheading.Text = 'One local file, reviewed metadata, and an explicit confirmation'
$lblUploadSubheading.Location = New-Object System.Drawing.Point(20, 39)
$lblUploadSubheading.AutoSize = $true
$lblUploadSubheading.ForeColor = [System.Drawing.Color]::FromArgb(202, 211, 225)
$uploadHeader.Controls.Add($lblUploadSubheading)

$lblUploadFile = New-Object System.Windows.Forms.Label
$lblUploadFile.Text = 'Local video file'
$lblUploadFile.Location = New-Object System.Drawing.Point(17, 78)
$lblUploadFile.AutoSize = $true
$uploadForm.Controls.Add($lblUploadFile)

$txtUploadFile = New-Object System.Windows.Forms.TextBox
$txtUploadFile.Location = New-Object System.Drawing.Point(20, 99)
$txtUploadFile.Size = New-Object System.Drawing.Size(618, 23)
$uploadForm.Controls.Add($txtUploadFile)

$btnBrowseUpload = New-Object System.Windows.Forms.Button
$btnBrowseUpload.Text = 'Browse...'
$btnBrowseUpload.Location = New-Object System.Drawing.Point(648, 97)
$btnBrowseUpload.Size = New-Object System.Drawing.Size(112, 28)
$uploadForm.Controls.Add($btnBrowseUpload)

$lblUploadTitle = New-Object System.Windows.Forms.Label
$lblUploadTitle.Text = 'Title'
$lblUploadTitle.Location = New-Object System.Drawing.Point(17, 136)
$lblUploadTitle.AutoSize = $true
$uploadForm.Controls.Add($lblUploadTitle)

$lblUploadTitleCount = New-Object System.Windows.Forms.Label
$lblUploadTitleCount.Text = '0 / 100'
$lblUploadTitleCount.Location = New-Object System.Drawing.Point(685, 136)
$lblUploadTitleCount.Size = New-Object System.Drawing.Size(75, 18)
$lblUploadTitleCount.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblUploadTitleCount.ForeColor = [System.Drawing.Color]::DimGray
$uploadForm.Controls.Add($lblUploadTitleCount)

$txtUploadTitle = New-Object System.Windows.Forms.TextBox
$txtUploadTitle.Location = New-Object System.Drawing.Point(20, 157)
$txtUploadTitle.Size = New-Object System.Drawing.Size(740, 23)
$txtUploadTitle.MaxLength = 100
$uploadForm.Controls.Add($txtUploadTitle)

$lblUploadDescription = New-Object System.Windows.Forms.Label
$lblUploadDescription.Text = 'Description'
$lblUploadDescription.Location = New-Object System.Drawing.Point(17, 193)
$lblUploadDescription.AutoSize = $true
$uploadForm.Controls.Add($lblUploadDescription)

$lblUploadDescriptionCount = New-Object System.Windows.Forms.Label
$lblUploadDescriptionCount.Text = '0 / 5,000'
$lblUploadDescriptionCount.Location = New-Object System.Drawing.Point(670, 193)
$lblUploadDescriptionCount.Size = New-Object System.Drawing.Size(90, 18)
$lblUploadDescriptionCount.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblUploadDescriptionCount.ForeColor = [System.Drawing.Color]::DimGray
$uploadForm.Controls.Add($lblUploadDescriptionCount)

$txtUploadDescription = New-Object System.Windows.Forms.TextBox
$txtUploadDescription.Location = New-Object System.Drawing.Point(20, 214)
$txtUploadDescription.Size = New-Object System.Drawing.Size(740, 140)
$txtUploadDescription.Multiline = $true
$txtUploadDescription.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtUploadDescription.MaxLength = 5000
$uploadForm.Controls.Add($txtUploadDescription)

$lblUploadTags = New-Object System.Windows.Forms.Label
$lblUploadTags.Text = 'Tags (comma-separated)'
$lblUploadTags.Location = New-Object System.Drawing.Point(17, 382)
$lblUploadTags.AutoSize = $true
$uploadForm.Controls.Add($lblUploadTags)

$lblUploadTagsCount = New-Object System.Windows.Forms.Label
$lblUploadTagsCount.Text = '0 / 500'
$lblUploadTagsCount.Location = New-Object System.Drawing.Point(670, 382)
$lblUploadTagsCount.Size = New-Object System.Drawing.Size(90, 18)
$lblUploadTagsCount.TextAlign = [System.Drawing.ContentAlignment]::TopRight
$lblUploadTagsCount.ForeColor = [System.Drawing.Color]::DimGray
$uploadForm.Controls.Add($lblUploadTagsCount)

$txtUploadTags = New-Object System.Windows.Forms.TextBox
$txtUploadTags.Location = New-Object System.Drawing.Point(20, 403)
$txtUploadTags.Size = New-Object System.Drawing.Size(740, 23)
$uploadForm.Controls.Add($txtUploadTags)

$lblUploadTagsNote = New-Object System.Windows.Forms.Label
$lblUploadTagsNote.Text = 'Duplicate and blank tags are removed. Spaces and separators count toward YouTube''s limit.'
$lblUploadTagsNote.Location = New-Object System.Drawing.Point(20, 431)
$lblUploadTagsNote.Size = New-Object System.Drawing.Size(740, 20)
$lblUploadTagsNote.ForeColor = [System.Drawing.Color]::DimGray
$uploadForm.Controls.Add($lblUploadTagsNote)

$grpUploadSettings = New-Object System.Windows.Forms.GroupBox
$grpUploadSettings.Text = 'Upload settings'
$grpUploadSettings.Location = New-Object System.Drawing.Point(20, 460)
$grpUploadSettings.Size = New-Object System.Drawing.Size(740, 112)
$grpUploadSettings.BackColor = [System.Drawing.Color]::White
$uploadForm.Controls.Add($grpUploadSettings)

$lblUploadCategory = New-Object System.Windows.Forms.Label
$lblUploadCategory.Text = 'Category'
$lblUploadCategory.Location = New-Object System.Drawing.Point(14, 23)
$lblUploadCategory.AutoSize = $true
$grpUploadSettings.Controls.Add($lblUploadCategory)

$cmbUploadCategory = New-Object System.Windows.Forms.ComboBox
$cmbUploadCategory.Location = New-Object System.Drawing.Point(17, 44)
$cmbUploadCategory.Size = New-Object System.Drawing.Size(205, 23)
$cmbUploadCategory.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
foreach ($category in @(
    '20 | Gaming',
    '24 | Entertainment',
    '22 | People & Blogs',
    '28 | Science & Technology',
    '27 | Education',
    '26 | Howto & Style',
    '1 | Film & Animation',
    '10 | Music'
)) { [void]$cmbUploadCategory.Items.Add($category) }
$cmbUploadCategory.SelectedIndex = 0
$grpUploadSettings.Controls.Add($cmbUploadCategory)

$lblUploadPrivacy = New-Object System.Windows.Forms.Label
$lblUploadPrivacy.Text = 'Privacy'
$lblUploadPrivacy.Location = New-Object System.Drawing.Point(239, 23)
$lblUploadPrivacy.AutoSize = $true
$grpUploadSettings.Controls.Add($lblUploadPrivacy)

$cmbUploadPrivacy = New-Object System.Windows.Forms.ComboBox
$cmbUploadPrivacy.Location = New-Object System.Drawing.Point(242, 44)
$cmbUploadPrivacy.Size = New-Object System.Drawing.Size(115, 23)
$cmbUploadPrivacy.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
[void]$cmbUploadPrivacy.Items.Add('Private')
[void]$cmbUploadPrivacy.Items.Add('Unlisted')
[void]$cmbUploadPrivacy.Items.Add('Public')
$cmbUploadPrivacy.SelectedIndex = 0
$grpUploadSettings.Controls.Add($cmbUploadPrivacy)

$lblUploadAudience = New-Object System.Windows.Forms.Label
$lblUploadAudience.Text = 'Audience (required)'
$lblUploadAudience.Location = New-Object System.Drawing.Point(374, 23)
$lblUploadAudience.AutoSize = $true
$grpUploadSettings.Controls.Add($lblUploadAudience)

$cmbUploadAudience = New-Object System.Windows.Forms.ComboBox
$cmbUploadAudience.Location = New-Object System.Drawing.Point(377, 44)
$cmbUploadAudience.Size = New-Object System.Drawing.Size(342, 23)
$cmbUploadAudience.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
[void]$cmbUploadAudience.Items.Add('Choose...')
[void]$cmbUploadAudience.Items.Add('No, it is not made for children')
[void]$cmbUploadAudience.Items.Add('Yes, it is made for children')
$cmbUploadAudience.SelectedIndex = 0
$grpUploadSettings.Controls.Add($cmbUploadAudience)

$chkNotifySubscribers = New-Object System.Windows.Forms.CheckBox
$chkNotifySubscribers.Text = 'Notify subscribers (off by default)'
$chkNotifySubscribers.Location = New-Object System.Drawing.Point(17, 79)
$chkNotifySubscribers.Size = New-Object System.Drawing.Size(280, 22)
$chkNotifySubscribers.Checked = $false
$grpUploadSettings.Controls.Add($chkNotifySubscribers)

$lblPlaylistHeading = New-Object System.Windows.Forms.Label
$lblPlaylistHeading.Text = 'Playlist after upload'
$lblPlaylistHeading.Location = New-Object System.Drawing.Point(17, 585)
$lblPlaylistHeading.AutoSize = $true
$lblPlaylistHeading.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$uploadForm.Controls.Add($lblPlaylistHeading)

$lblPlaylistNote = New-Object System.Windows.Forms.Label
$lblPlaylistNote.Text = 'Not implemented in this single-video version. The expanded authorization can support playlist assignment in a later UI revision.'
$lblPlaylistNote.Location = New-Object System.Drawing.Point(20, 607)
$lblPlaylistNote.Size = New-Object System.Drawing.Size(740, 35)
$lblPlaylistNote.ForeColor = [System.Drawing.Color]::FromArgb(151, 91, 16)
$uploadForm.Controls.Add($lblPlaylistNote)

$lblUploadStatus = New-Object System.Windows.Forms.Label
$lblUploadStatus.Text = 'Ready. No data is sent until the final confirmation.'
$lblUploadStatus.Location = New-Object System.Drawing.Point(20, 648)
$lblUploadStatus.Size = New-Object System.Drawing.Size(740, 21)
$lblUploadStatus.AutoEllipsis = $true
$uploadForm.Controls.Add($lblUploadStatus)

$uploadProgress = New-Object System.Windows.Forms.ProgressBar
$uploadProgress.Location = New-Object System.Drawing.Point(20, 674)
$uploadProgress.Size = New-Object System.Drawing.Size(740, 14)
$uploadForm.Controls.Add($uploadProgress)

$btnOpenUploadedVideo = New-Object System.Windows.Forms.Button
$btnOpenUploadedVideo.Text = 'Open uploaded video'
$btnOpenUploadedVideo.Location = New-Object System.Drawing.Point(248, 697)
$btnOpenUploadedVideo.Size = New-Object System.Drawing.Size(145, 30)
$btnOpenUploadedVideo.Enabled = $false
$uploadForm.Controls.Add($btnOpenUploadedVideo)

$btnStartUpload = New-Object System.Windows.Forms.Button
$btnStartUpload.Text = 'Upload one video'
$btnStartUpload.Location = New-Object System.Drawing.Point(402, 697)
$btnStartUpload.Size = New-Object System.Drawing.Size(125, 30)
$btnStartUpload.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
$uploadForm.Controls.Add($btnStartUpload)

$btnCancelUpload = New-Object System.Windows.Forms.Button
$btnCancelUpload.Text = 'Cancel upload'
$btnCancelUpload.Location = New-Object System.Drawing.Point(536, 697)
$btnCancelUpload.Size = New-Object System.Drawing.Size(108, 30)
$btnCancelUpload.Enabled = $false
$uploadForm.Controls.Add($btnCancelUpload)

$btnCloseUpload = New-Object System.Windows.Forms.Button
$btnCloseUpload.Text = 'Close'
$btnCloseUpload.Location = New-Object System.Drawing.Point(653, 697)
$btnCloseUpload.Size = New-Object System.Drawing.Size(107, 30)
$uploadForm.Controls.Add($btnCloseUpload)
$uploadForm.AcceptButton = $btnStartUpload
$uploadForm.CancelButton = $btnCloseUpload

$processTimer = New-Object System.Windows.Forms.Timer
$processTimer.Interval = 200
$processTimer.Add_Tick({
    if ($null -eq $script:ActiveProcess -or -not $script:ActiveProcess.HasExited) {
        return
    }

    $processTimer.Stop()
    $process = $script:ActiveProcess
    $exitCode = $process.ExitCode
    try {
        $stdout = $script:StdOutTask.Result
        $stderr = $script:StdErrTask.Result
    } catch {
        $stdout = ''
        $stderr = $_.Exception.Message
    }
    $process.Dispose()
    $script:ActiveProcess = $null
    $script:StdOutTask = $null
    $script:StdErrTask = $null

    if ($exitCode -ne 0) {
        $message = $stderr.Trim()
        if ([string]::IsNullOrWhiteSpace($message)) { $message = "YouTube worker exited with code $exitCode." }
        Show-SnapshotError $message
        return
    }

    try {
        $snapshot = $stdout | ConvertFrom-Json -ErrorAction Stop
        Show-Snapshot $snapshot
    } catch {
        Show-SnapshotError 'The local worker returned an unreadable response.'
    }
})

$uploadTimer = New-Object System.Windows.Forms.Timer
$uploadTimer.Interval = 250
$uploadTimer.Add_Tick({
    Read-UploadEvents
    if ($null -eq $script:UploadProcess -or -not $script:UploadProcess.HasExited) {
        return
    }

    $uploadTimer.Stop()
    Read-UploadEvents
    $process = $script:UploadProcess
    $exitCode = $process.ExitCode
    try {
        $stdout = $script:UploadStdOutTask.Result
        $stderr = $script:UploadStdErrTask.Result
    } catch {
        $stdout = ''
        $stderr = $_.Exception.Message
    }
    $process.Dispose()
    $script:UploadProcess = $null
    $script:UploadStdOutTask = $null
    $script:UploadStdErrTask = $null

    if ($exitCode -eq 0) {
        try {
            $result = $stdout | ConvertFrom-Json -ErrorAction Stop
            $script:UploadedVideoUrl = $result.url
            $lblUploadStatus.Text = "Upload complete. Video ID: $($result.id)"
            $lblUploadStatus.ForeColor = [System.Drawing.Color]::FromArgb(42, 112, 62)
            $uploadProgress.Value = 100
            Set-UploadBusy -Busy $false
            $btnStartUpload.Enabled = $false
            $btnOpenUploadedVideo.Enabled = -not [string]::IsNullOrWhiteSpace($script:UploadedVideoUrl)
            Remove-UploadOperationDirectory
            Start-SnapshotLoad
        } catch {
            Set-UploadBusy -Busy $false
            $lblUploadStatus.Text = 'The upload worker returned an unreadable completion response.'
            $lblUploadStatus.ForeColor = [System.Drawing.Color]::Firebrick
            Remove-UploadOperationDirectory
        }
        return
    }

    Set-UploadBusy -Busy $false
    $message = $stderr.Trim()
    if ([string]::IsNullOrWhiteSpace($message)) { $message = "Upload worker exited with code $exitCode." }
    if ($exitCode -eq 4) {
        $lblUploadStatus.Text = $message
        $lblUploadStatus.ForeColor = [System.Drawing.Color]::DarkOrange
    } else {
        $lblUploadStatus.Text = $message
        $lblUploadStatus.ForeColor = [System.Drawing.Color]::Firebrick
        Show-UploadError $message
    }
    Remove-UploadOperationDirectory
})

$btnRefresh.Add_Click({ Start-SnapshotLoad })
$btnUploadOne.Add_Click({ [void]$uploadForm.ShowDialog($form) })
$btnClose.Add_Click({ $form.Close() })
$btnOpenVideo.Add_Click({
    if ([string]::IsNullOrWhiteSpace($script:VideoUrl)) { return }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $script:VideoUrl
        $startInfo.UseShellExecute = $true
        [void][System.Diagnostics.Process]::Start($startInfo)
    } catch {
        Show-SnapshotError "Could not open the video URL: $($_.Exception.Message)"
    }
})
$btnBrowseUpload.Add_Click({
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Title = 'Choose one video to upload'
    $dialog.Filter = 'Video files|*.mp4;*.mov;*.mkv;*.avi;*.wmv;*.m4v;*.webm;*.mpeg;*.mpg|All files|*.*'
    $dialog.Multiselect = $false
    if ($dialog.ShowDialog($uploadForm) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtUploadFile.Text = $dialog.FileName
        if ([string]::IsNullOrWhiteSpace($txtUploadTitle.Text)) {
            $txtUploadTitle.Text = [System.IO.Path]::GetFileNameWithoutExtension($dialog.FileName)
        }
        if ($null -eq $script:UploadProcess) { $btnStartUpload.Enabled = $true }
        $btnOpenUploadedVideo.Enabled = $false
        $script:UploadedVideoUrl = $null
    }
    $dialog.Dispose()
})
$txtUploadTitle.Add_TextChanged({
    $lblUploadTitleCount.Text = "$($txtUploadTitle.Text.Length) / 100"
})
$txtUploadDescription.Add_TextChanged({
    $lblUploadDescriptionCount.Text = "$($txtUploadDescription.Text.Length) / 5,000"
})
$txtUploadTags.Add_TextChanged({
    $count = Get-UploadTagCharacterCount -Tags @(Get-UploadTags)
    $lblUploadTagsCount.Text = "$count / 500"
    $lblUploadTagsCount.ForeColor = if ($count -gt 500) { [System.Drawing.Color]::Firebrick } else { [System.Drawing.Color]::DimGray }
})
$btnStartUpload.Add_Click({ Start-SingleVideoUpload })
$btnCancelUpload.Add_Click({
    if ($null -eq $script:UploadProcess -or $script:UploadProcess.HasExited) { return }
    try {
        [System.IO.File]::WriteAllText($script:UploadCancelPath, 'cancel')
        $btnCancelUpload.Enabled = $false
        $lblUploadStatus.Text = 'Cancellation requested; waiting for the active upload chunk to finish...'
        $lblUploadStatus.ForeColor = [System.Drawing.Color]::DarkOrange
    } catch {
        Show-UploadError "Could not request cancellation: $($_.Exception.Message)"
    }
})
$btnOpenUploadedVideo.Add_Click({
    if ([string]::IsNullOrWhiteSpace($script:UploadedVideoUrl)) { return }
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $script:UploadedVideoUrl
        $startInfo.UseShellExecute = $true
        [void][System.Diagnostics.Process]::Start($startInfo)
    } catch {
        Show-UploadError "Could not open the video URL: $($_.Exception.Message)"
    }
})
$btnCloseUpload.Add_Click({ $uploadForm.Close() })
$uploadForm.Add_FormClosing({
    param($sender, $eventArgs)
    if ($null -ne $script:UploadProcess -and -not $script:UploadProcess.HasExited) {
        $eventArgs.Cancel = $true
        [void][System.Windows.Forms.MessageBox]::Show(
            $uploadForm,
            'An upload is active. Use Cancel upload and wait for the worker to acknowledge it before closing this window.',
            'Upload In Progress',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
    }
})
$form.Add_FormClosing({
    $processTimer.Stop()
    $uploadTimer.Stop()
    if ($null -ne $script:ActiveProcess -and -not $script:ActiveProcess.HasExited) {
        try { $script:ActiveProcess.Kill() } catch { }
    }
    if ($null -ne $script:ActiveProcess) { $script:ActiveProcess.Dispose() }
    $script:ActiveProcess = $null
    if ($null -ne $script:UploadProcess -and -not $script:UploadProcess.HasExited) {
        try { [System.IO.File]::WriteAllText($script:UploadCancelPath, 'cancel') } catch { }
    }
})

if ($SmokeTest) {
    [void]$form.CreateControl()
    [void]$uploadForm.CreateControl()
    if ($btnUploadOne.Text -ne 'Upload one video...' -or
        $cmbUploadCategory.SelectedItem -ne '20 | Gaming' -or
        $cmbUploadPrivacy.SelectedItem -ne 'Private' -or
        $cmbUploadAudience.SelectedIndex -ne 0 -or
        $chkNotifySubscribers.Checked) {
        throw 'Upload UI defaults did not match the expected safe single-video configuration.'
    }
    $uploadForm.Dispose()
    $form.Dispose()
    Write-Output 'UI smoke test passed.'
    return
}

$form.Add_Shown({ Start-SnapshotLoad })
[void]$form.ShowDialog()
