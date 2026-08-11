import unittest

from reauthorize import (
    REQUIRED_SCOPES,
    ReauthorizationError,
    validate_candidate,
    validate_granted_scopes,
)


class FakeCredentials:
    def __init__(self, scopes):
        self.scopes = scopes
        self.refresh_token = "refresh-present"
        self.valid = True
        self.expired = False


class FakeRequest:
    def __init__(self, response):
        self.response = response

    def execute(self):
        return self.response


class FakeChannels:
    def __init__(self, title):
        self.title = title

    def list(self, **kwargs):
        if kwargs != {"part": "id,snippet", "mine": True, "maxResults": 1}:
            raise AssertionError(f"Unexpected channel query: {kwargs}")
        return FakeRequest(
            {"items": [{"id": "channel-1", "snippet": {"title": self.title}}]}
        )


class FakeYouTube:
    def __init__(self, title):
        self.title = title

    def channels(self):
        return FakeChannels(self.title)


class FakeReports:
    def __init__(self, calls):
        self.calls = calls

    def query(self, **kwargs):
        self.calls.append(kwargs)
        return FakeRequest({"rows": []})


class FakeAnalytics:
    def __init__(self, calls):
        self.calls = calls

    def reports(self):
        return FakeReports(self.calls)


class ReauthorizationTests(unittest.TestCase):
    def test_requires_every_requested_scope_and_refresh_token(self):
        credentials = FakeCredentials(REQUIRED_SCOPES[:-1])
        with self.assertRaisesRegex(ReauthorizationError, "Missing"):
            validate_granted_scopes(credentials)

        credentials = FakeCredentials(REQUIRED_SCOPES)
        credentials.refresh_token = None
        with self.assertRaisesRegex(ReauthorizationError, "refresh token"):
            validate_granted_scopes(credentials)

    def test_validates_expected_channel_and_both_analytics_queries(self):
        analytics_calls = []

        def service_builder(name, version, **kwargs):
            self.assertFalse(kwargs.get("cache_discovery", True))
            if (name, version) == ("youtube", "v3"):
                return FakeYouTube("Cheato Vox")
            if (name, version) == ("youtubeAnalytics", "v2"):
                return FakeAnalytics(analytics_calls)
            raise AssertionError(f"Unexpected service: {name} {version}")

        result = validate_candidate(
            FakeCredentials(REQUIRED_SCOPES),
            "Cheato Vox",
            service_builder=service_builder,
        )

        self.assertEqual(result["channel_title"], "Cheato Vox")
        self.assertTrue(result["analytics_query_succeeded"])
        self.assertTrue(result["monetary_query_succeeded"])
        self.assertEqual(
            [call["metrics"] for call in analytics_calls],
            ["views", "estimatedRevenue"],
        )

    def test_rejects_wrong_channel_before_install(self):
        analytics_calls = []

        def service_builder(name, version, **kwargs):
            if name == "youtube":
                return FakeYouTube("Some Other Channel")
            return FakeAnalytics(analytics_calls)

        with self.assertRaisesRegex(ReauthorizationError, "not the expected"):
            validate_candidate(
                FakeCredentials(REQUIRED_SCOPES),
                "Cheato Vox",
                service_builder=service_builder,
            )
        self.assertEqual(analytics_calls, [])


if __name__ == "__main__":
    unittest.main()
