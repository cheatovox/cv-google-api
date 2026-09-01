"""Bounded metadata-frequency analysis for choosing upload-form defaults."""

from __future__ import annotations

import argparse
import json
import math
import statistics
import sys
from collections import Counter
from pathlib import Path
from typing import Any

from googleapiclient.discovery import build
from googleapiclient.errors import HttpError

from youtube_client import YouTubeClientError, load_credentials


CATEGORY_NAMES = {
    "1": "Film & Animation",
    "10": "Music",
    "20": "Gaming",
    "22": "People & Blogs",
    "24": "Entertainment",
    "26": "Howto & Style",
    "27": "Education",
    "28": "Science & Technology",
}


def fetch_recent_metadata(youtube: Any, limit: int = 30) -> list[dict[str, Any]]:
    if not 1 <= limit <= 50:
        raise ValueError("limit must be between 1 and 50")

    channels = (
        youtube.channels()
        .list(part="contentDetails", mine=True, maxResults=1)
        .execute()
        .get("items", [])
    )
    if not channels:
        raise RuntimeError("The authorized account returned no owned channel.")
    uploads_playlist = (
        channels[0]
        .get("contentDetails", {})
        .get("relatedPlaylists", {})
        .get("uploads")
    )
    if not uploads_playlist:
        raise RuntimeError("The authorized channel returned no uploads playlist.")

    playlist_items = (
        youtube.playlistItems()
        .list(
            part="contentDetails",
            playlistId=uploads_playlist,
            maxResults=limit,
        )
        .execute()
        .get("items", [])
    )
    video_ids = [
        item.get("contentDetails", {}).get("videoId") for item in playlist_items
    ]
    video_ids = [video_id for video_id in video_ids if video_id]
    if not video_ids:
        return []

    videos = (
        youtube.videos()
        .list(part="snippet,status", id=",".join(video_ids))
        .execute()
        .get("items", [])
    )
    videos_by_id = {video.get("id"): video for video in videos if video.get("id")}
    return [videos_by_id[video_id] for video_id in video_ids if video_id in videos_by_id]


def summarize_video_metadata(videos: list[dict[str, Any]]) -> dict[str, Any]:
    count = len(videos)
    categories: Counter[str] = Counter()
    privacy: Counter[str] = Counter()
    audience: Counter[str] = Counter()
    languages: Counter[str] = Counter()
    tag_counts: Counter[str] = Counter()
    tag_labels: dict[str, str] = {}
    descriptions: list[str] = []
    line_counts: Counter[str] = Counter()

    for video in videos:
        snippet = video.get("snippet", {})
        status = video.get("status", {})
        category_id = str(snippet.get("categoryId") or "missing")
        categories[category_id] += 1
        privacy[str(status.get("privacyStatus") or "missing")] += 1

        made_for_kids = status.get("selfDeclaredMadeForKids")
        if made_for_kids is True:
            audience["made_for_children"] += 1
        elif made_for_kids is False:
            audience["not_made_for_children"] += 1
        else:
            audience["not_declared"] += 1

        language = str(snippet.get("defaultLanguage") or "not_set")
        languages[language] += 1

        seen_in_video: set[str] = set()
        for raw_tag in snippet.get("tags", []):
            tag = str(raw_tag).strip()
            key = tag.casefold()
            if tag and key not in seen_in_video:
                tag_counts[key] += 1
                tag_labels.setdefault(key, tag)
                seen_in_video.add(key)

        description = str(snippet.get("description") or "")
        descriptions.append(description)
        unique_lines = {
            line.strip()
            for line in description.splitlines()
            if line.strip() and len(line.strip()) <= 300
        }
        line_counts.update(unique_lines)

    description_lengths = [len(description) for description in descriptions]
    duplicate_counts = Counter(descriptions)
    common_line_minimum = max(3, math.ceil(count * 0.30)) if count else 0
    stable_tag_minimum = max(3, math.ceil(count * 0.40)) if count else 0

    top_tags = [
        {
            "tag": tag_labels[key],
            "videos": occurrences,
            "coverage_percent": round((occurrences / count) * 100, 1) if count else 0,
        }
        for key, occurrences in tag_counts.most_common(30)
    ]
    stable_tags = [
        tag_labels[key]
        for key, occurrences in tag_counts.most_common()
        if occurrences >= stable_tag_minimum
    ]
    common_lines = [
        {
            "line": line,
            "videos": occurrences,
            "coverage_percent": round((occurrences / count) * 100, 1) if count else 0,
        }
        for line, occurrences in line_counts.most_common()
        if occurrences >= common_line_minimum
    ]

    return {
        "videos_analyzed": count,
        "category_distribution": [
            {
                "id": category_id,
                "name": CATEGORY_NAMES.get(category_id, "Unknown"),
                "videos": occurrences,
            }
            for category_id, occurrences in categories.most_common()
        ],
        "privacy_distribution": dict(privacy.most_common()),
        "audience_distribution": dict(audience.most_common()),
        "default_language_distribution": dict(languages.most_common()),
        "videos_with_tags": sum(1 for video in videos if video.get("snippet", {}).get("tags")),
        "top_tags": top_tags,
        "stable_tag_candidates": stable_tags,
        "description_summary": {
            "empty": sum(1 for description in descriptions if not description.strip()),
            "nonempty": sum(1 for description in descriptions if description.strip()),
            "median_characters": round(statistics.median(description_lengths)) if description_lengths else 0,
            "maximum_exact_duplicate_count": max(duplicate_counts.values(), default=0),
            "common_lines": common_lines,
        },
    }


def compact_video_records(videos: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Return bounded style inputs without video IDs, URLs, or API envelopes."""
    records: list[dict[str, Any]] = []
    for video in videos:
        snippet = video.get("snippet", {})
        records.append(
            {
                "published_at": str(snippet.get("publishedAt") or ""),
                "title": str(snippet.get("title") or ""),
                "description": str(snippet.get("description") or ""),
                "tags": [str(tag) for tag in snippet.get("tags", []) if str(tag).strip()],
            }
        )
    return records


def parse_args() -> argparse.Namespace:
    project_root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description="Analyze a bounded set of recent video metadata without saving raw responses."
    )
    parser.add_argument("--limit", type=int, default=30, choices=range(1, 51))
    parser.add_argument("--token-file", type=Path, default=project_root / "token.json")
    parser.add_argument(
        "--include-records",
        action="store_true",
        help="Include compact recent title/description/tag records for transient local use.",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        credentials = load_credentials(args.token_file.resolve())
        youtube = build(
            "youtube",
            "v3",
            credentials=credentials,
            cache_discovery=False,
        )
        videos = fetch_recent_metadata(youtube, args.limit)
        result: dict[str, Any] = {"summary": summarize_video_metadata(videos)}
        if args.include_records:
            result["records"] = compact_video_records(videos)
    except YouTubeClientError as error:
        print(str(error), file=sys.stderr)
        return 2
    except HttpError as error:
        print(f"YouTube API request failed: {error}", file=sys.stderr)
        return 3
    except Exception as error:
        print(f"Unexpected local error: {error}", file=sys.stderr)
        return 1

    if not args.include_records:
        result = result["summary"]
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
