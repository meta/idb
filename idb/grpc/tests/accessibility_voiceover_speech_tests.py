#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.

from unittest.mock import AsyncMock, MagicMock

from grpclib.const import Status
from grpclib.exceptions import GRPCError
from idb.common.types import (
    FailureDetails,
    IdbException,
    RetryVerdict,
    VoiceOverSpeech,
    VoiceOverSpokenEntry,
)
from idb.grpc.client import Client
from idb.grpc.idb_pb2 import (
    AccessibilityVoiceOverSpeechRequest,
    AccessibilityVoiceOverSpeechResponse,
)
from idb.utils.testing import TestCase

Entry = AccessibilityVoiceOverSpeechResponse.Entry


def _client(*entries: Entry) -> tuple[Client, AsyncMock]:
    rpc = AsyncMock(
        return_value=AccessibilityVoiceOverSpeechResponse(entries=list(entries))
    )
    client = Client.__new__(Client)
    client.stub = MagicMock(accessibility_voiceover_speech=rpc)
    client.logger = MagicMock()
    return client, rpc


class AccessibilityVoiceOverSpeechTests(TestCase):
    async def test_an_unset_limit_asks_for_the_latest_entry(self) -> None:
        client, rpc = _client(
            Entry(
                text="General, Button",
                parts=["General", "Button"],
                # Microseconds after the millisecond are dropped, as before.
                timestamp=1_796_830_238.794819,
            )
        )
        speech = await client.accessibility_voiceover_speech()
        rpc.assert_awaited_once_with(AccessibilityVoiceOverSpeechRequest(limit=1))
        self.assertEqual(
            speech,
            VoiceOverSpeech(
                entries=[
                    VoiceOverSpokenEntry(
                        text="General, Button",
                        parts=["General", "Button"],
                        time="2026-12-09T15:30:38.794+00:00",
                        truncation_reason=None,
                    )
                ]
            ),
        )

    async def test_a_limit_is_sent_and_entries_keep_their_order(self) -> None:
        cut = "A" * 64
        client, rpc = _client(
            Entry(text="Settings"),
            Entry(text=cut, truncation_reason=Entry.BEFORE_CAPTURE),
            Entry(text=""),
        )
        speech = await client.accessibility_voiceover_speech(limit=3)
        rpc.assert_awaited_once_with(AccessibilityVoiceOverSpeechRequest(limit=3))
        self.assertEqual(
            speech.entries,
            [
                VoiceOverSpokenEntry(
                    text="Settings", parts=[], time=None, truncation_reason=None
                ),
                VoiceOverSpokenEntry(
                    text=cut,
                    parts=[],
                    time=None,
                    truncation_reason="before_capture",
                ),
                VoiceOverSpokenEntry(
                    text="", parts=[], time=None, truncation_reason=None
                ),
            ],
        )

    async def test_log_and_record_entries_and_the_note_are_kept(self) -> None:
        # The response has no note now: each entry says why its text may be truncated.
        client, _ = _client(
            *(
                Entry(text="B" * 64, truncation_reason=value)
                for value in [*range(1, 7), -1]
            )
        )
        speech = await client.accessibility_voiceover_speech(limit=7)
        self.assertEqual(
            [entry.truncation_reason for entry in speech.entries],
            [
                "before_capture",
                "not_provided",
                "still_arriving",
                "unsupported_format",
                "unavailable",
                # A reason this client does not know is its number.
                "6",
                "-1",
            ],
        )
        # A timestamp that cannot be a time gives no time, not a made-up one.
        client, _ = _client(
            *(
                Entry(text="Save, Button", parts=["Save", "Button"], timestamp=value)
                for value in (
                    float("nan"),
                    float("inf"),
                    float("-inf"),
                    1e300,
                    -1e300,
                    # Large enough to scale to inf.
                    1e305,
                    -1e305,
                    253_402_300_800.0,
                    # Rounds up to the first second past year 9999.
                    253_402_300_799.9999999,
                )
            )
        )
        speech = await client.accessibility_voiceover_speech(limit=9)
        self.assertEqual([entry.time for entry in speech.entries], [None] * 9)
        # The last second a four-digit year can show is still a time.
        client, _ = _client(
            Entry(text="Save", parts=["Save"], timestamp=253_402_300_799.0)
        )
        speech = await client.accessibility_voiceover_speech()
        self.assertEqual(speech.entries[0].time, "9999-12-31T23:59:59.000+00:00")

    async def test_a_companion_without_the_rpc_is_named_as_the_cause(self) -> None:
        # As `accessibility_voiceover_focus` reports it: a plain message, no code.
        client, rpc = _client()
        rpc.side_effect = GRPCError(Status.UNIMPLEMENTED, "Method not found")
        with self.assertRaises(IdbException) as raised:
            await client.accessibility_voiceover_speech()
        self.assertEqual(
            raised.exception.args,
            (
                "this idb_companion cannot read VoiceOver announcements; "
                "update idb_companion",
            ),
        )
        self.assertIsNone(raised.exception.error_code)

    async def test_other_errors_keep_their_message(self) -> None:
        verdict = RetryVerdict(verdict="safe", reason="nothing_written")
        for details, error_code in (
            (
                FailureDetails(retry=verdict, error_code="voiceover_off"),
                "voiceover_off",
            ),
            (None, None),
        ):
            with self.subTest(error_code=error_code):
                client, rpc = _client()
                rpc.side_effect = GRPCError(
                    Status.INTERNAL,
                    "VoiceOver is off. Turn it on with: idb set voiceover enable",
                    details,
                )
                with self.assertRaises(IdbException) as raised:
                    await client.accessibility_voiceover_speech()
                self.assertEqual(
                    raised.exception.args,
                    ("VoiceOver is off. Turn it on with: idb set voiceover enable",),
                )
                self.assertEqual(raised.exception.error_code, error_code)
                self.assertEqual(raised.exception.retry, verdict if details else None)
