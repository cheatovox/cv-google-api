import unittest

from metadata_analysis import compact_video_records, fetch_recent_metadata, summarize_video_metadata


class MetadataAnalysisTests(unittest.TestCase):
    def test_summary_returns_aggregates_without_raw_video_records(self):
        videos = [
            {
                "id": f"video-{index}",
                "snippet": {
                    "title": f"Private title {index}",
                    "description": "Reusable footer\nUnique detail " + str(index),
                    "categoryId": "20",
                    "defaultLanguage": "en",
                    "tags": ["CheatoVox", "Cheato Vox", f"topic-{index}"],
                },
                "status": {
                    "privacyStatus": "public",
                    "selfDeclaredMadeForKids": False,
                },
            }
            for index in range(3)
        ]

        summary = summarize_video_metadata(videos)

        self.assertEqual(summary["videos_analyzed"], 3)
        self.assertEqual(summary["category_distribution"][0]["id"], "20")
        self.assertEqual(
            summary["stable_tag_candidates"], ["CheatoVox", "Cheato Vox"]
        )
        self.assertEqual(
            summary["description_summary"]["common_lines"][0]["line"],
            "Reusable footer",
        )
        self.assertNotIn("videos", summary)
        self.assertNotIn("Private title", str(summary))

    def test_compact_records_omit_video_identity(self):
        records = compact_video_records(
            [
                {
                    "id": "private-video-id",
                    "snippet": {
                        "publishedAt": "2026-08-01T00:00:00Z",
                        "title": "A title",
                        "description": "A description",
                        "tags": ["CheatoVox"],
                    },
                }
            ]
        )

        self.assertEqual(records[0]["title"], "A title")
        self.assertNotIn("id", records[0])
        self.assertNotIn("private-video-id", str(records))

    def test_fetch_preserves_upload_playlist_order(self):
        class Request:
            def __init__(self, value):
                self.value = value

            def execute(self):
                return self.value

        class Resource:
            def __init__(self, value):
                self.value = value

            def list(self, **kwargs):
                return Request(self.value)

        class YouTube:
            def channels(self):
                return Resource(
                    {
                        "items": [
                            {"contentDetails": {"relatedPlaylists": {"uploads": "uploads"}}}
                        ]
                    }
                )

            def playlistItems(self):
                return Resource(
                    {
                        "items": [
                            {"contentDetails": {"videoId": "second"}},
                            {"contentDetails": {"videoId": "first"}},
                        ]
                    }
                )

            def videos(self):
                return Resource(
                    {
                        "items": [
                            {"id": "first", "snippet": {"title": "First"}},
                            {"id": "second", "snippet": {"title": "Second"}},
                        ]
                    }
                )

        videos = fetch_recent_metadata(YouTube(), 2)
        self.assertEqual([video["id"] for video in videos], ["second", "first"])


if __name__ == "__main__":
    unittest.main()
