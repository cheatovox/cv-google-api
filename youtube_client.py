"""Small YouTube Data API worker for the desktop UI.

This process intentionally returns one channel and at most one video. It never
starts an OAuth consent flow and never rewrites the saved token.
"""

from __future__ import annotations

import argparse
import json
import mimetypes
import re
import sys
from pathlib import Path
from typing import Any

from google.auth.exceptions import RefreshError
from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from googleapiclient.discovery import build
from googleapiclient.errors import HttpError
from googleapiclient.http import MediaFileUpload


LEGACY_DATA_SCOPES = frozenset(
    {
        "https://www.googleapis.com/auth/youtube.readonly",
        "https://www.googleapis.com/auth/youtube.upload",
    }
)
EXPANDED_SCOPES = frozenset(
    {
        "https://www.googleapis.com/auth/youtube.force-ssl",
        "https://www.googleapis.com/auth/yt-analytics-monetary.readonly",
    }
)
FORCE_SSL_SCOPE = "https://www.googleapis.com/auth/youtube.force-ssl"

# Retained as a stable public name for local tooling that imports this module.
SCOPES = (
    *sorted(EXPANDED_SCOPES),
)
ISO_DURATION = re.compile(
    r"^P(?:(?P<days>\d+)D)?(?:T(?:(?P<hours>\d+)H)?"
    r"(?:(?P<minutes>\d+)M)?(?:(?P<seconds>\d+)S)?)?$"
)
MAX_UPLOAD_BYTES = 256 * 1024 * 1024 * 1024
UPLOAD_CHUNK_BYTES = 8 * 1024 * 1024


class YouTubeClientError(RuntimeError):
    """An expected error suitable for showing in the local UI."""


class UploadCancelled(YouTubeClientError):
    """The user requested cooperative cancellation between upload chunks."""


def format_duration(value: str | None) -> str:
    """Convert the ISO 8601 duration returned by YouTube to a compact label."""
    if not value:
        return "Unknown"

    match = ISO_DURATION.match(value)
    if not match:
        return value

    days = int(match.group("days") or 0)
    hours = int(match.group("hours") or 0) + (days * 24)
    minutes = int(match.group("minutes") or 0)
    seconds = int(match.group("seconds") or 0)
    if hours:
        return f"{hours}:{minutes:02d}:{seconds:02d}"
    return f"{minutes}:{seconds:02d}"


def _thumbnail_url(snippet: dict[str, Any]) -> str | None:
    thumbnails = snippet.get("thumbnails", {})
    for size in ("maxres", "standard", "high", "medium", "default"):
        url = thumbnails.get(size, {}).get("url")
        if url:
            return str(url)
    return None


def _count(statistics: dict[str, Any], name: str) -> int | None:
    value = statistics.get(name)
    return int(value) if value is not None else None


def fetch_snapshot(youtube: Any) -> dict[str, Any]:
    """Fetch one owned channel and no more than its latest uploaded video."""
    channel_response = (
        youtube.channels()
        .list(
            part="snippet,contentDetails,statistics",
            mine=True,
            maxResults=1,
        )
        .execute()
    )
    channels = channel_response.get("items", [])
    if not channels:
        raise YouTubeClientError(
            "The saved Google account did not return an owned YouTube channel."
        )

    channel = channels[0]
    channel_snippet = channel.get("snippet", {})
    channel_statistics = channel.get("statistics", {})
    uploads_playlist = (
        channel.get("contentDetails", {})
        .get("relatedPlaylists", {})
        .get("uploads")
    )

    result: dict[str, Any] = {
        "channel": {
            "id": channel.get("id"),
            "title": channel_snippet.get("title"),
            "handle": channel_snippet.get("customUrl"),
            "thumbnail_url": _thumbnail_url(channel_snippet),
            "view_count": _count(channel_statistics, "viewCount"),
            "subscriber_count": _count(channel_statistics, "subscriberCount"),
            "subscribers_hidden": bool(
                channel_statistics.get("hiddenSubscriberCount", False)
            ),
            "video_count": _count(channel_statistics, "videoCount"),
        },
        "video": None,
    }

    if not uploads_playlist:
        return result

    playlist_response = (
        youtube.playlistItems()
        .list(
            part="contentDetails",
            playlistId=uploads_playlist,
            maxResults=1,
        )
        .execute()
    )
    playlist_items = playlist_response.get("items", [])
    if not playlist_items:
        return result

    video_id = playlist_items[0].get("contentDetails", {}).get("videoId")
    if not video_id:
        return result

    video_response = (
        youtube.videos()
        .list(
            part="snippet,contentDetails,statistics,status",
            id=video_id,
        )
        .execute()
    )
    videos = video_response.get("items", [])
    if not videos:
        return result

    video = videos[0]
    snippet = video.get("snippet", {})
    statistics = video.get("statistics", {})
    status = video.get("status", {})
    result["video"] = {
        "id": video.get("id"),
        "title": snippet.get("title"),
        "description": snippet.get("description") or "",
        "published_at": snippet.get("publishedAt"),
        "privacy_status": status.get("privacyStatus"),
        "upload_status": status.get("uploadStatus"),
        "duration": format_duration(
            video.get("contentDetails", {}).get("duration")
        ),
        "view_count": _count(statistics, "viewCount"),
        "like_count": _count(statistics, "likeCount"),
        "comment_count": _count(statistics, "commentCount"),
        "thumbnail_url": _thumbnail_url(snippet),
        "url": f"https://www.youtube.com/watch?v={video.get('id')}",
    }
    return result


def _tag_character_count(tags: list[str]) -> int:
    # YouTube counts separators and treats tags containing spaces as quoted.
    return sum(len(tag) + (2 if " " in tag else 0) for tag in tags) + max(
        0, len(tags) - 1
    )


def validate_upload_metadata(metadata: Any) -> dict[str, Any]:
    """Validate and normalize the fields accepted by this single-video UI."""
    if not isinstance(metadata, dict):
        raise YouTubeClientError("Upload metadata must be a JSON object.")

    title = str(metadata.get("title") or "").strip()
    if not title:
        raise YouTubeClientError("A video title is required.")
    if len(title) > 100:
        raise YouTubeClientError("The video title cannot exceed 100 characters.")
    if "<" in title or ">" in title:
        raise YouTubeClientError("The video title cannot contain < or >.")

    description = str(metadata.get("description") or "")
    if len(description.encode("utf-8")) > 5000:
        raise YouTubeClientError(
            "The video description cannot exceed 5,000 UTF-8 bytes."
        )
    if "<" in description or ">" in description:
        raise YouTubeClientError("The video description cannot contain < or >.")

    raw_tags = metadata.get("tags", [])
    if not isinstance(raw_tags, list):
        raise YouTubeClientError("Video tags must be supplied as a list.")
    tags: list[str] = []
    seen_tags: set[str] = set()
    for value in raw_tags:
        tag = str(value).strip()
        folded = tag.casefold()
        if tag and folded not in seen_tags:
            tags.append(tag)
            seen_tags.add(folded)
    if _tag_character_count(tags) > 500:
        raise YouTubeClientError(
            "YouTube's combined tag limit is 500 characters."
        )

    category_id = str(metadata.get("category_id") or "").strip()
    if not category_id.isdigit():
        raise YouTubeClientError("A numeric YouTube category ID is required.")

    privacy_status = str(metadata.get("privacy_status") or "").lower()
    if privacy_status not in {"private", "unlisted", "public"}:
        raise YouTubeClientError(
            "Privacy must be private, unlisted, or public."
        )

    made_for_kids = metadata.get("made_for_kids")
    if not isinstance(made_for_kids, bool):
        raise YouTubeClientError(
            "Choose whether the video is made for children before uploading."
        )

    notify_subscribers = metadata.get("notify_subscribers", False)
    if not isinstance(notify_subscribers, bool):
        raise YouTubeClientError("Notify subscribers must be true or false.")

    default_language = str(metadata.get("default_language") or "").strip()
    if default_language and (
        len(default_language) > 20
        or re.fullmatch(r"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*", default_language)
        is None
    ):
        raise YouTubeClientError("The default language code is not valid.")

    return {
        "title": title,
        "description": description,
        "tags": tags,
        "category_id": category_id,
        "privacy_status": privacy_status,
        "made_for_kids": made_for_kids,
        "notify_subscribers": notify_subscribers,
        "default_language": default_language,
    }


def _write_event(events_file: Path | None, event: str, message: str, **data: Any) -> None:
    if events_file is None:
        return
    payload = {"event": event, "message": message, **data}
    events_file.parent.mkdir(parents=True, exist_ok=True)
    with events_file.open("a", encoding="utf-8", newline="\n") as stream:
        stream.write(json.dumps(payload, ensure_ascii=False) + "\n")


def upload_video(
    youtube: Any,
    video_file: Path,
    metadata: Any,
    *,
    events_file: Path | None = None,
    cancel_file: Path | None = None,
    media_factory: Any = MediaFileUpload,
) -> dict[str, Any]:
    """Upload one file with initial metadata using a resumable media request."""
    if not video_file.is_file():
        raise YouTubeClientError("The selected video file no longer exists.")

    file_size = video_file.stat().st_size
    if file_size <= 0:
        raise YouTubeClientError("The selected video file is empty.")
    if file_size > MAX_UPLOAD_BYTES:
        raise YouTubeClientError("The selected video exceeds YouTube's 256 GB limit.")

    normalized = validate_upload_metadata(metadata)
    if cancel_file is not None and cancel_file.exists():
        raise UploadCancelled("Upload cancelled before any data was sent.")

    mime_type = mimetypes.guess_type(video_file.name)[0]
    if not mime_type or not mime_type.startswith("video/"):
        mime_type = "application/octet-stream"

    body = {
        "snippet": {
            "title": normalized["title"],
            "description": normalized["description"],
            "tags": normalized["tags"],
            "categoryId": normalized["category_id"],
        },
        "status": {
            "privacyStatus": normalized["privacy_status"],
            "selfDeclaredMadeForKids": normalized["made_for_kids"],
        },
    }
    if normalized["default_language"]:
        body["snippet"]["defaultLanguage"] = normalized["default_language"]
    media = media_factory(
        str(video_file),
        mimetype=mime_type,
        chunksize=UPLOAD_CHUNK_BYTES,
        resumable=True,
    )
    request = youtube.videos().insert(
        part="snippet,status",
        body=body,
        media_body=media,
        notifySubscribers=normalized["notify_subscribers"],
    )

    _write_event(
        events_file,
        "started",
        "Resumable upload started.",
        current=0,
        total=file_size,
    )
    response = None
    while response is None:
        if cancel_file is not None and cancel_file.exists():
            _write_event(
                events_file,
                "cancelled",
                "Upload cancellation acknowledged.",
            )
            raise UploadCancelled(
                "Upload cancelled. The current resumable session will expire."
            )

        status, response = request.next_chunk(num_retries=3)
        if status is not None:
            current = getattr(status, "resumable_progress", None)
            if current is None:
                current = int(float(status.progress()) * file_size)
            _write_event(
                events_file,
                "progress",
                "Uploading video...",
                current=min(int(current), file_size),
                total=file_size,
            )

    video_id = response.get("id") if isinstance(response, dict) else None
    if not video_id:
        raise YouTubeClientError(
            "YouTube completed the request without returning a video ID."
        )

    result = {
        "id": video_id,
        "url": f"https://www.youtube.com/watch?v={video_id}",
        "privacy_status": response.get("status", {}).get(
            "privacyStatus", normalized["privacy_status"]
        ),
    }
    _write_event(
        events_file,
        "complete",
        "Video upload completed.",
        current=file_size,
        total=file_size,
        video_id=video_id,
        url=result["url"],
    )
    return result


def has_supported_data_access(scopes: Any) -> bool:
    granted_scopes = frozenset(scopes or ())
    return (
        LEGACY_DATA_SCOPES.issubset(granted_scopes)
        or FORCE_SSL_SCOPE in granted_scopes
    )


def load_credentials(token_file: Path) -> Credentials:
    if not token_file.is_file():
        raise YouTubeClientError(
            f"Saved authorization was not found at {token_file.name}."
        )

    try:
        # Load the scopes recorded in the token so the app works during the
        # transition from the legacy read/upload grant to youtube.force-ssl.
        credentials = Credentials.from_authorized_user_file(token_file)
    except (OSError, ValueError) as error:
        raise YouTubeClientError(
            "The saved authorization file could not be read."
        ) from error

    if not has_supported_data_access(credentials.scopes):
        raise YouTubeClientError(
            "The saved authorization does not include a supported YouTube Data API grant."
        )

    if not credentials.valid:
        if not (credentials.expired and credentials.refresh_token):
            raise YouTubeClientError(
                "The saved authorization is not valid and cannot be refreshed."
            )
        try:
            credentials.refresh(Request())
        except RefreshError as error:
            raise YouTubeClientError(
                "Google rejected the saved refresh token. Reauthorization may be required."
            ) from error

    return credentials


def create_service(token_file: Path) -> Any:
    credentials = load_credentials(token_file)
    return build(
        "youtube",
        "v3",
        credentials=credentials,
        cache_discovery=False,
    )


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Cheato Vox YouTube API worker")
    parser.add_argument("command", choices=("snapshot", "upload"))
    parser.add_argument(
        "--token-file",
        type=Path,
        default=Path(__file__).resolve().with_name("token.json"),
    )
    parser.add_argument("--video-file", type=Path)
    parser.add_argument("--metadata-file", type=Path)
    parser.add_argument("--events-file", type=Path)
    parser.add_argument("--cancel-file", type=Path)
    parser.add_argument("--pretty", action="store_true")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        youtube = create_service(args.token_file.resolve())
        if args.command == "snapshot":
            result = fetch_snapshot(youtube)
        else:
            if args.video_file is None or args.metadata_file is None:
                raise YouTubeClientError(
                    "Upload requires both --video-file and --metadata-file."
                )
            try:
                metadata = json.loads(
                    args.metadata_file.read_text(encoding="utf-8")
                )
            except (OSError, json.JSONDecodeError) as error:
                raise YouTubeClientError(
                    "The temporary upload metadata could not be read."
                ) from error
            result = upload_video(
                youtube,
                args.video_file.resolve(),
                metadata,
                events_file=(
                    args.events_file.resolve() if args.events_file else None
                ),
                cancel_file=(
                    args.cancel_file.resolve() if args.cancel_file else None
                ),
            )
    except UploadCancelled as error:
        print(str(error), file=sys.stderr)
        return 4
    except YouTubeClientError as error:
        print(str(error), file=sys.stderr)
        return 2
    except HttpError as error:
        print(f"YouTube API request failed: {error}", file=sys.stderr)
        return 3
    except Exception as error:  # Keep the UI useful for local environment failures.
        print(f"Unexpected local error: {error}", file=sys.stderr)
        return 1

    print(
        json.dumps(
            result,
            ensure_ascii=False,
            indent=2 if args.pretty else None,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
