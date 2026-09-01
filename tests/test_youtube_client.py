import json
import tempfile
import unittest
from pathlib import Path

from youtube_client import (
    UploadCancelled,
    YouTubeClientError,
    fetch_snapshot,
    format_duration,
    has_supported_data_access,
    upload_video,
    validate_upload_metadata,
)


class FakeRequest:
    def __init__(self, response):
        self.response = response

    def execute(self):
        return self.response


class FakeEndpoint:
    def __init__(self, name, response, calls):
        self.name = name
        self.response = response
        self.calls = calls

    def list(self, **kwargs):
        self.calls.append((self.name, kwargs))
        return FakeRequest(self.response)


class FakeYouTube:
    def __init__(self, channel_response, playlist_response, video_response):
        self.calls = []
        self.channel_endpoint = FakeEndpoint(
            "channels", channel_response, self.calls
        )
        self.playlist_endpoint = FakeEndpoint(
            "playlistItems", playlist_response, self.calls
        )
        self.video_endpoint = FakeEndpoint("videos", video_response, self.calls)

    def channels(self):
        return self.channel_endpoint

    def playlistItems(self):
        return self.playlist_endpoint

    def videos(self):
        return self.video_endpoint


class FakeUploadStatus:
    def __init__(self, resumable_progress):
        self.resumable_progress = resumable_progress


class FakeUploadRequest:
    def __init__(self, response):
        self.calls = 0
        self.response = response

    def next_chunk(self, num_retries):
        if num_retries != 3:
            raise AssertionError("Expected three client-library retries")
        self.calls += 1
        if self.calls == 1:
            return FakeUploadStatus(2), None
        return None, self.response


class FakeUploadEndpoint:
    def __init__(self):
        self.insert_arguments = None
        self.request = FakeUploadRequest(
            {"id": "new-video", "status": {"privacyStatus": "private"}}
        )

    def insert(self, **kwargs):
        self.insert_arguments = kwargs
        return self.request


class FakeUploadYouTube:
    def __init__(self):
        self.endpoint = FakeUploadEndpoint()

    def videos(self):
        return self.endpoint


class DurationTests(unittest.TestCase):
    def test_formats_short_and_long_durations(self):
        self.assertEqual(format_duration("PT4M9S"), "4:09")
        self.assertEqual(format_duration("PT1H2M3S"), "1:02:03")

    def test_accepts_legacy_and_expanded_data_grants_during_transition(self):
        self.assertTrue(
            has_supported_data_access(
                {
                    "https://www.googleapis.com/auth/youtube.readonly",
                    "https://www.googleapis.com/auth/youtube.upload",
                }
            )
        )
        self.assertTrue(
            has_supported_data_access(
                {"https://www.googleapis.com/auth/youtube.force-ssl"}
            )
        )
        self.assertFalse(
            has_supported_data_access(
                {
                    "https://www.googleapis.com/auth/yt-analytics-monetary.readonly"
                }
            )
        )


class SnapshotTests(unittest.TestCase):
    def test_fetches_exactly_one_latest_video(self):
        youtube = FakeYouTube(
            {
                "items": [
                    {
                        "id": "channel-1",
                        "snippet": {"title": "Cheato Vox", "customUrl": "@CheatoVox"},
                        "contentDetails": {
                            "relatedPlaylists": {"uploads": "uploads-1"}
                        },
                        "statistics": {
                            "viewCount": "1200",
                            "subscriberCount": "34",
                            "videoCount": "5",
                        },
                    }
                ]
            },
            {"items": [{"contentDetails": {"videoId": "video-1"}}]},
            {
                "items": [
                    {
                        "id": "video-1",
                        "snippet": {
                            "title": "A test video",
                            "description": "Description",
                            "publishedAt": "2026-08-11T12:00:00Z",
                        },
                        "contentDetails": {"duration": "PT2M5S"},
                        "statistics": {"viewCount": "99"},
                        "status": {"privacyStatus": "private"},
                    }
                ]
            },
        )

        snapshot = fetch_snapshot(youtube)

        self.assertEqual(snapshot["channel"]["title"], "Cheato Vox")
        self.assertEqual(snapshot["video"]["id"], "video-1")
        self.assertEqual(snapshot["video"]["duration"], "2:05")
        self.assertEqual(len(youtube.calls), 3)
        self.assertEqual(youtube.calls[0][1]["maxResults"], 1)
        self.assertEqual(youtube.calls[1][1]["maxResults"], 1)
        self.assertEqual(youtube.calls[2][1]["id"], "video-1")

    def test_empty_uploads_playlist_stops_without_video_query(self):
        youtube = FakeYouTube(
            {
                "items": [
                    {
                        "id": "channel-1",
                        "snippet": {"title": "Cheato Vox"},
                        "contentDetails": {
                            "relatedPlaylists": {"uploads": "uploads-1"}
                        },
                        "statistics": {},
                    }
                ]
            },
            {"items": []},
            {"items": []},
        )

        snapshot = fetch_snapshot(youtube)

        self.assertIsNone(snapshot["video"])
        self.assertEqual([name for name, _ in youtube.calls], ["channels", "playlistItems"])


class UploadTests(unittest.TestCase):
    def test_validates_upload_metadata(self):
        normalized = validate_upload_metadata(
            {
                "title": "  One video  ",
                "description": "Description",
                "tags": ["Cheato Vox", "gaming", "GAMING", ""],
                "category_id": "20",
                "privacy_status": "PRIVATE",
                "made_for_kids": False,
                "notify_subscribers": False,
                "default_language": "en",
            }
        )

        self.assertEqual(normalized["title"], "One video")
        self.assertEqual(normalized["tags"], ["Cheato Vox", "gaming"])
        self.assertEqual(normalized["privacy_status"], "private")
        self.assertEqual(normalized["default_language"], "en")

    def test_rejects_tags_over_combined_limit(self):
        with self.assertRaisesRegex(YouTubeClientError, "500 characters"):
            validate_upload_metadata(
                {
                    "title": "One video",
                    "tags": ["x" * 501],
                    "category_id": "20",
                    "privacy_status": "private",
                    "made_for_kids": False,
                }
            )

    def test_uploads_one_video_with_initial_metadata_and_events(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            video_file = root / "video.mp4"
            video_file.write_bytes(b"video-bytes")
            events_file = root / "events.jsonl"
            media_arguments = {}

            def media_factory(path, **kwargs):
                media_arguments.update({"path": path, **kwargs})
                return "fake-media"

            youtube = FakeUploadYouTube()
            result = upload_video(
                youtube,
                video_file,
                {
                    "title": "One video",
                    "description": "Description",
                    "tags": ["cheato", "vox"],
                    "category_id": "20",
                    "privacy_status": "private",
                    "made_for_kids": False,
                    "notify_subscribers": False,
                    "default_language": "en",
                },
                events_file=events_file,
                media_factory=media_factory,
            )

            insert = youtube.endpoint.insert_arguments
            self.assertEqual(result["id"], "new-video")
            self.assertEqual(insert["part"], "snippet,status")
            self.assertEqual(insert["body"]["snippet"]["categoryId"], "20")
            self.assertEqual(insert["body"]["snippet"]["defaultLanguage"], "en")
            self.assertFalse(insert["body"]["status"]["selfDeclaredMadeForKids"])
            self.assertFalse(insert["notifySubscribers"])
            self.assertTrue(media_arguments["resumable"])
            events = [json.loads(line) for line in events_file.read_text().splitlines()]
            self.assertEqual(
                [event["event"] for event in events],
                ["started", "progress", "complete"],
            )

    def test_cancel_file_prevents_upload_start(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            video_file = root / "video.mp4"
            video_file.write_bytes(b"video-bytes")
            cancel_file = root / "cancel"
            cancel_file.touch()

            with self.assertRaises(UploadCancelled):
                upload_video(
                    FakeUploadYouTube(),
                    video_file,
                    {
                        "title": "One video",
                        "category_id": "20",
                        "privacy_status": "private",
                        "made_for_kids": False,
                    },
                    cancel_file=cancel_file,
                )

    def test_rejects_utf8_description_over_byte_limit(self):
        with self.assertRaisesRegex(YouTubeClientError, "5,000 UTF-8 bytes"):
            validate_upload_metadata(
                {
                    "title": "One video",
                    "description": "é" * 2501,
                    "tags": [],
                    "category_id": "20",
                    "privacy_status": "private",
                    "made_for_kids": False,
                }
            )

    def test_rejects_angle_brackets_in_metadata(self):
        for field, value in (("title", "Bad <title"), ("description", "Bad > description")):
            metadata = {
                "title": "One video",
                "description": "Description",
                "tags": [],
                "category_id": "20",
                "privacy_status": "private",
                "made_for_kids": False,
            }
            metadata[field] = value
            with self.subTest(field=field):
                with self.assertRaisesRegex(YouTubeClientError, "cannot contain"):
                    validate_upload_metadata(metadata)


class DefaultFileTests(unittest.TestCase):
    def test_tracked_upload_defaults_are_safe_and_valid(self):
        defaults_path = Path(__file__).resolve().parents[1] / "upload.defaults.json"
        defaults = json.loads(defaults_path.read_text(encoding="utf-8"))

        normalized = validate_upload_metadata(
            {"title": "Validation title", **defaults}
        )

        self.assertEqual(normalized["category_id"], "20")
        self.assertEqual(normalized["privacy_status"], "private")
        self.assertFalse(normalized["made_for_kids"])
        self.assertFalse(normalized["notify_subscribers"])
        self.assertEqual(normalized["default_language"], "en")
        self.assertEqual(normalized["tags"], ["CheatoVox", "Cheato Vox"])
        self.assertEqual(normalized["description"], "")


if __name__ == "__main__":
    unittest.main()
