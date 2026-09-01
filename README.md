# Cheato Vox YouTube Desktop

A small Windows desktop UI for common Cheato Vox YouTube tasks. It shows the
authenticated channel, exactly one recent upload, and a separate form for
uploading one local video with reviewed metadata.

## Start the UI

Double-click `Launch YouTube UI.vbs`. It opens the Windows Forms app without a
PowerShell or Python console window.

Alternatively:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\ui.ps1
```

The overview contacts YouTube when it opens and when **Refresh** is clicked.
Nothing is uploaded until **Upload one video...** is opened, all required fields
are completed, **Upload one video** is clicked, and the final confirmation is
accepted.

The YouTube preparation workflow can open the same uploader directly with a
validated JSON draft:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\ui.ps1 `
  -DraftPath 'D:\Media\YouTubePrep\<job-id>\upload-draft.json' `
  -OpenUploadDialog
```

The draft binds the generated fields to the source video's absolute path, byte
length, and SHA-256. The UI verifies that fingerprint when the draft is loaded
and again before showing the final upload confirmation. Browsing to a different
video clears the generated title, description, and tags. Loading a draft never
starts an upload by itself.

## Upload one video

The uploader accepts one local file and these initial YouTube fields:

- Title, limited to 100 characters.
- Description, limited to 5,000 UTF-8 bytes.
- Comma-separated tags, limited by YouTube's combined 500-character rule.
- Video category, defaulting to `20 | Gaming` for Cheato Vox.
- Privacy, defaulting to `Private`.
- Default language, set to English.
- The required made-for-children audience declaration, defaulting to not made
  for children.
- Optional subscriber notification, off by default.

The tracked `upload.defaults.json` pre-fills `CheatoVox` and `Cheato Vox` as
brand tags, leaves the description blank, and supplies the other defaults above.
These choices came from an aggregate review of 30 recent uploads: all used the
Gaming category, 29 explicitly used the not-made-for-children setting, and 28
declared English. Historical description reuse was content-specific, so no
description boilerplate is applied. **Restore defaults** reapplies the file at
any time; every field remains editable before upload.

The confirmation dialog displays the exact file, size, title, privacy,
category, language, tag count, audience choice, and notification choice before
the worker contacts the upload endpoint.

Uploads use `videos.insert` with an 8 MB chunked, resumable media request and
three client-library retries per chunk. Progress is displayed in the form. A
cancellation request is honored between chunks; if YouTube has already accepted
the final chunk, the completed video can still exist. Closing the uploader is
blocked while its worker is active.

Temporary metadata and progress events are stored under
`%TEMP%\CheatoVoxYouTube` for the active operation and removed afterward. The
original video file is only read and is never modified or deleted.

- <https://developers.google.com/youtube/v3/docs/videos/insert>
- <https://developers.google.com/youtube/v3/guides/using_resumable_upload_protocol>

## Authorization and private data

During normal use, the app reuses `token.json` and never starts a browser consent
flow or rewrites the token file. An expired access token is refreshed in memory
using the saved refresh token. The separate `reauthorize.py` maintenance helper
is the only component that can start a new consent flow or install a token.

`token.json`, `client_secret.json`, local settings, Python environments, logs,
and common OAuth cache formats are excluded by `.gitignore`. Do not rename a
credential to a generic filename that is not covered by those rules.

The app accepts the original transition scopes:

- `https://www.googleapis.com/auth/youtube.readonly`
- `https://www.googleapis.com/auth/youtube.upload`

The intended replacement token requests this complete set:

- `https://www.googleapis.com/auth/youtube.force-ssl`
- `https://www.googleapis.com/auth/yt-analytics-monetary.readonly`

`youtube.force-ssl` is a broad grant that includes viewing, editing, and
permanently deleting YouTube videos, ratings, comments, and captions. This app
does not implement delete operations. The monetary Analytics scope covers both
monetary and non-monetary reports, so the separate non-monetary scope is not
requested.

### One-time expanded authorization

Before running the helper, use the Google Cloud project associated with the
existing `client_secret.json` to:

1. Enable the **YouTube Data API v3** and **YouTube Analytics API**.
2. Add the two intended scopes above to the OAuth consent screen's data-access
   configuration.
3. Confirm the Google account is allowed by the app audience configuration.
4. Check the publishing status. Google states that an External app in Testing
   issues refresh tokens that expire after seven days for these scopes.

Create a candidate token:

```powershell
.\.venv\Scripts\python.exe .\reauthorize.py authorize
```

The helper opens Google's system-browser consent flow using a loopback address,
requests offline access, and forces a fresh consent prompt. Select the Google
account and YouTube identity that owns **Cheato Vox**. It writes
`token_reauthorized.json`, then verifies both scopes, the Cheato Vox channel,
a normal Analytics query, and a monetary Analytics query. A monetary query can
remain unavailable when the channel has no revenue-report access; that does not
mean the scope grant failed.

At this point `token.json` is still unchanged. After reviewing the result,
validate it again and install it with a separate explicit command:

```powershell
.\.venv\Scripts\python.exe .\reauthorize.py install
```

Installation moves the prior token to an ignored timestamped
`token_legacy_backup_*.json` rollback file and atomically installs the validated
candidate as `token.json`. Candidate and rollback files are covered by
`.gitignore` and must still be treated as live secrets. Once the new token has
been used successfully and its lifetime is understood, the rollback copy can be
removed manually.

Official references:

- <https://developers.google.com/youtube/v3/guides/auth/installed-apps>
- <https://developers.google.com/youtube/reporting/guides/authorization/installed-apps>
- <https://developers.google.com/youtube/analytics/reference/reports/query>
- <https://developers.google.com/identity/protocols/oauth2>

### Current scope boundary

The original saved scopes are enough to upload a video and set its initial
metadata in the same `videos.insert` request. They are not enough to add the new
video to a playlist: `playlistItems.insert` is a separate write operation
requiring the broader `youtube` or `youtube.force-ssl` scope. The expanded token
will satisfy that authorization requirement, but playlist assignment remains
unimplemented in the current single-video interface.

The same broader scope would also be needed for later metadata edits through
`videos.update`. This version only sets metadata during initial upload and does
not update or delete existing videos.

- <https://developers.google.com/youtube/v3/docs/videos/update>
- <https://developers.google.com/youtube/v3/docs/playlistItems/insert>

## Data requested

Each refresh performs only these calls:

1. `channels.list` with `mine=true` and `maxResults=1`.
2. `playlistItems.list` against that channel's uploads playlist with
   `maxResults=1`.
3. `videos.list` for that one video ID.

This avoids the broader and separately limited `search.list` endpoint. The UI
does not enumerate additional channels, pages, playlists, or videos.

Defaults can be reassessed manually with:

```powershell
.\.venv\Scripts\python.exe .\metadata_analysis.py --limit 30
```

That command is capped at one page of at most 50 uploads. At the default limit
it makes three read calls and prints aggregate category, privacy, audience,
language, tag-frequency, and description-pattern information. It does not save
raw API responses, titles, descriptions, video IDs, or token data.

Google references:

- <https://developers.google.com/youtube/v3/docs/channels/list>
- <https://developers.google.com/youtube/v3/docs/playlistItems/list>
- <https://developers.google.com/youtube/v3/docs/videos/list>
- <https://developers.google.com/youtube/v3/guides/auth/installed-apps>

## Local Python environment

The existing `.venv` is used automatically. To recreate it on this workstation:

```powershell
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r .\requirements.txt
```

## Tests

The unit tests use fake API responses and do not contact Google. The UI smoke
test constructs and closes the form without reading the token.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
```

To validate the real saved authorization while still fetching no more than one
video:

```powershell
.\.venv\Scripts\python.exe .\youtube_client.py snapshot --pretty
```

## Current limits

- One file per upload operation; there is no queue or multi-video mode.
- Maximum file size is 256 GB.
- Playlist assignment is not implemented yet; the expanded token can authorize
  it in a later UI revision.
- Google notes that uploads from some unaudited API projects are forced to
  private visibility even if another privacy option is requested.
- Normal UI use does not reauthorize, rewrite the token, edit existing videos,
  or delete videos. Only the explicit maintenance helper can install a new token.
