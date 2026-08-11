"""One-time, two-step OAuth renewal helper for the Cheato Vox workstation.

The authorize command creates an ignored candidate token. The install command
validates that candidate again before replacing token.json and keeps the prior
token as an ignored rollback file.
"""

from __future__ import annotations

import argparse
import os
import sys
from datetime import date, datetime, timedelta
from pathlib import Path
from typing import Any

from google.auth.exceptions import RefreshError
from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import build
from googleapiclient.errors import HttpError

from youtube_client import EXPANDED_SCOPES


REQUIRED_SCOPES = tuple(sorted(EXPANDED_SCOPES))
DEFAULT_EXPECTED_CHANNEL = "Cheato Vox"


class ReauthorizationError(RuntimeError):
    """A safe, user-facing reauthorization or validation error."""


def validate_granted_scopes(credentials: Credentials) -> None:
    granted = frozenset(credentials.scopes or ())
    missing = frozenset(REQUIRED_SCOPES) - granted
    if missing:
        names = ", ".join(sorted(scope.rsplit("/", 1)[-1] for scope in missing))
        raise ReauthorizationError(
            f"Google did not grant every requested scope. Missing: {names}."
        )
    if not credentials.refresh_token:
        raise ReauthorizationError(
            "Google did not return a refresh token; the candidate was not accepted."
        )


def _refresh_if_needed(credentials: Credentials) -> None:
    if credentials.valid:
        return
    if not (credentials.expired and credentials.refresh_token):
        raise ReauthorizationError(
            "The candidate token is invalid and cannot be refreshed."
        )
    try:
        credentials.refresh(Request())
    except RefreshError as error:
        raise ReauthorizationError(
            "Google rejected the candidate refresh token."
        ) from error


def _http_status(error: HttpError) -> str:
    status = getattr(error.resp, "status", None)
    return str(status) if status is not None else "unknown"


def validate_candidate(
    credentials: Credentials,
    expected_channel: str,
    *,
    service_builder: Any = build,
) -> dict[str, Any]:
    """Verify scopes, channel identity, Data API, and Analytics API access."""
    validate_granted_scopes(credentials)
    _refresh_if_needed(credentials)

    try:
        youtube = service_builder(
            "youtube",
            "v3",
            credentials=credentials,
            cache_discovery=False,
        )
        response = (
            youtube.channels()
            .list(part="id,snippet", mine=True, maxResults=1)
            .execute()
        )
    except HttpError as error:
        raise ReauthorizationError(
            f"YouTube Data API validation failed (HTTP {_http_status(error)})."
        ) from error

    channels = response.get("items", [])
    if not channels:
        raise ReauthorizationError(
            "The candidate account did not return an owned YouTube channel."
        )
    channel = channels[0]
    channel_title = str(channel.get("snippet", {}).get("title") or "")
    if channel_title.casefold().strip() != expected_channel.casefold().strip():
        raise ReauthorizationError(
            f"Google authorized '{channel_title or 'an unnamed channel'}', not "
            f"the expected '{expected_channel}' channel. The working token was not changed."
        )

    report_end = date.today() - timedelta(days=2)
    report_start = report_end - timedelta(days=27)
    try:
        analytics = service_builder(
            "youtubeAnalytics",
            "v2",
            credentials=credentials,
            cache_discovery=False,
        )
        analytics.reports().query(
            ids="channel==MINE",
            startDate=report_start.isoformat(),
            endDate=report_end.isoformat(),
            metrics="views",
        ).execute()
    except HttpError as error:
        raise ReauthorizationError(
            "YouTube Analytics validation failed "
            f"(HTTP {_http_status(error)}). Confirm that the YouTube Analytics API "
            "is enabled for this OAuth client's Google Cloud project."
        ) from error

    monetary_query_succeeded = True
    try:
        analytics.reports().query(
            ids="channel==MINE",
            startDate=report_start.isoformat(),
            endDate=report_end.isoformat(),
            metrics="estimatedRevenue",
        ).execute()
    except HttpError:
        # The grant can be valid even if this channel has no monetary-report access.
        monetary_query_succeeded = False

    return {
        "channel_id": channel.get("id"),
        "channel_title": channel_title,
        "analytics_query_succeeded": True,
        "monetary_query_succeeded": monetary_query_succeeded,
    }


def _write_token(path: Path, credentials: Credentials) -> None:
    temporary_path = path.with_name(path.name + ".tmp")
    temporary_path.write_text(credentials.to_json(), encoding="utf-8")
    os.replace(temporary_path, path)


def _load_candidate(path: Path) -> Credentials:
    if not path.is_file():
        raise ReauthorizationError(
            f"Candidate token not found: {path.name}. Run the authorize command first."
        )
    try:
        return Credentials.from_authorized_user_file(path)
    except (OSError, ValueError) as error:
        raise ReauthorizationError("The candidate token could not be read.") from error


def authorize(args: argparse.Namespace) -> dict[str, Any]:
    if not args.client_secrets.is_file():
        raise ReauthorizationError(
            f"OAuth client configuration not found: {args.client_secrets.name}."
        )
    if args.candidate.exists():
        raise ReauthorizationError(
            f"Candidate already exists: {args.candidate.name}. Delete or install it before authorizing again."
        )

    try:
        flow = InstalledAppFlow.from_client_secrets_file(
            str(args.client_secrets),
            scopes=REQUIRED_SCOPES,
        )
        credentials = flow.run_local_server(
            host="127.0.0.1",
            port=0,
            open_browser=True,
            access_type="offline",
            prompt="consent",
            authorization_prompt_message=(
                "Opening Google's authorization page in your browser..."
            ),
            success_message=(
                "Authorization received. You can close this browser tab and return to the terminal."
            ),
        )
    except Exception as error:
        raise ReauthorizationError(
            f"The browser authorization flow did not complete: {error}"
        ) from error

    validate_granted_scopes(credentials)
    _write_token(args.candidate, credentials)
    try:
        return validate_candidate(credentials, args.expected_channel)
    except Exception:
        # Preserve the candidate so API configuration can be corrected without
        # repeating consent. The current token remains untouched.
        raise


def validate_saved_candidate(args: argparse.Namespace) -> dict[str, Any]:
    credentials = _load_candidate(args.candidate)
    result = validate_candidate(credentials, args.expected_channel)
    _write_token(args.candidate, credentials)
    return result


def install_candidate(args: argparse.Namespace) -> dict[str, Any]:
    result = validate_saved_candidate(args)
    backup_path = None
    if args.token.is_file():
        timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        backup_path = args.token.with_name(f"token_legacy_backup_{timestamp}.json")
        os.replace(args.token, backup_path)
    try:
        os.replace(args.candidate, args.token)
    except Exception:
        if backup_path is not None and backup_path.exists() and not args.token.exists():
            os.replace(backup_path, args.token)
        raise
    result["backup_file"] = backup_path.name if backup_path else None
    return result


def parse_args() -> argparse.Namespace:
    project_root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description="Create and safely install an expanded Cheato Vox OAuth token."
    )
    parser.add_argument("command", choices=("authorize", "validate", "install"))
    parser.add_argument(
        "--client-secrets",
        type=Path,
        default=project_root / "client_secret.json",
    )
    parser.add_argument(
        "--candidate",
        type=Path,
        default=project_root / "token_reauthorized.json",
    )
    parser.add_argument(
        "--token",
        type=Path,
        default=project_root / "token.json",
    )
    parser.add_argument("--expected-channel", default=DEFAULT_EXPECTED_CHANNEL)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    args.client_secrets = args.client_secrets.resolve()
    args.candidate = args.candidate.resolve()
    args.token = args.token.resolve()
    try:
        if args.command == "authorize":
            result = authorize(args)
            action = "Candidate created and validated; token.json is unchanged."
        elif args.command == "validate":
            result = validate_saved_candidate(args)
            action = "Candidate validated; token.json is unchanged."
        else:
            result = install_candidate(args)
            action = "Validated candidate installed as token.json."
    except ReauthorizationError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 2
    except Exception as error:
        print(f"ERROR: Unexpected local failure: {error}", file=sys.stderr)
        return 1

    print(action)
    print(f"Channel: {result['channel_title']}")
    print("YouTube Analytics query: passed")
    if result["monetary_query_succeeded"]:
        print("Monetary Analytics query: passed")
    else:
        print(
            "Monetary Analytics query: unavailable; the scope was granted, but "
            "the channel did not return revenue access."
        )
    if result.get("backup_file"):
        print(f"Prior token rollback file: {result['backup_file']}")
    if args.command in {"authorize", "validate"}:
        print("Run 'reauthorize.py install' only after reviewing this result.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
