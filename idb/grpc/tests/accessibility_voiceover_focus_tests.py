#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.

from unittest.mock import AsyncMock, MagicMock

from grpclib.const import Status
from grpclib.exceptions import GRPCError
from idb.common.types import AccessibilityInfo, AccessibilityOutputFormat, IdbException
from idb.grpc.client import Client
from idb.grpc.idb_pb2 import (
    AccessibilityInfoRequest,
    AccessibilityInfoResponse,
    AccessibilityVoiceOverFocusRequest,
)
from idb.utils.testing import TestCase


def _client(json: str) -> tuple[Client, AsyncMock]:
    rpc = AsyncMock(return_value=AccessibilityInfoResponse(json=json))
    client = Client.__new__(Client)
    client.stub = MagicMock(accessibility_voiceover_focus=rpc)
    client.logger = MagicMock()
    return client, rpc


class AccessibilityVoiceOverFocusTests(TestCase):
    async def test_an_unset_format_asks_for_the_legacy_element(self) -> None:
        client, rpc = _client('{"AXLabel": "General"}')
        info = await client.accessibility_voiceover_focus()
        rpc.assert_awaited_once_with(
            AccessibilityVoiceOverFocusRequest(format=AccessibilityInfoRequest.LEGACY)
        )
        self.assertEqual(info, AccessibilityInfo(json='{"AXLabel": "General"}'))

    async def test_keys_and_format_are_sent(self) -> None:
        client, rpc = _client("null")
        info = await client.accessibility_voiceover_focus(
            keys=["AXLabel"], format=AccessibilityOutputFormat.COMPLETE
        )
        rpc.assert_awaited_once_with(
            AccessibilityVoiceOverFocusRequest(
                format=AccessibilityInfoRequest.COMPLETE, keys=["AXLabel"]
            )
        )
        self.assertEqual(info.json, "null")

    async def test_a_companion_without_the_rpc_is_named_as_the_cause(self) -> None:
        client, rpc = _client("null")
        rpc.side_effect = GRPCError(Status.UNIMPLEMENTED, "Method not found")
        with self.assertRaisesRegex(IdbException, "update idb_companion"):
            await client.accessibility_voiceover_focus()

    async def test_other_errors_keep_their_message(self) -> None:
        client, rpc = _client("null")
        rpc.side_effect = GRPCError(Status.FAILED_PRECONDITION, "VoiceOver is off")
        with self.assertRaisesRegex(IdbException, "VoiceOver is off"):
            await client.accessibility_voiceover_focus()
