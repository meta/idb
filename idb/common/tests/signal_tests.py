#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.


import asyncio
import logging
import os
import signal
import unittest
from unittest import mock

from idb.common.signal import signal_handler_event, signal_handler_generator

logger = logging.getLogger("signal-tests")


class SignalHandlerGeneratorTests(unittest.IsolatedAsyncioTestCase):
    async def test_signal_cancels_pending_read_and_joins_cleanup(self) -> None:
        # Mirrors client.stream_video: awaiting frames and sending `stop` in `finally`.
        events: list[str] = []
        stop = asyncio.Event()

        async def frames():
            try:
                yield b"first"
                while True:
                    await asyncio.sleep(60)
                    yield b"never"
            finally:
                events.append("finally_start")
                await asyncio.sleep(0.05)
                events.append("stop_sent")

        with mock.patch("idb.common.signal.signal_handler_event", return_value=stop):
            received: list[bytes] = []

            async def consume_all() -> None:
                async for data in signal_handler_generator(frames(), "test", logger):
                    received.append(data)
                    asyncio.get_running_loop().call_later(0.05, stop.set)

            await asyncio.wait_for(consume_all(), timeout=5)

        self.assertEqual(received, [b"first"])
        self.assertEqual(events, ["finally_start", "stop_sent"])

    async def test_real_sigterm_stops_generator_without_hanging(self) -> None:
        cleaned = asyncio.Event()

        async def frames():
            try:
                yield b"ready"
                while True:
                    await asyncio.sleep(60)
                    yield b"never"
            finally:
                await asyncio.sleep(0.01)
                cleaned.set()

        received: list[bytes] = []

        async def consume_all() -> None:
            async for data in signal_handler_generator(frames(), "test", logger):
                received.append(data)
                loop = asyncio.get_running_loop()
                loop.call_later(0.05, os.kill, os.getpid(), signal.SIGTERM)

        await asyncio.wait_for(consume_all(), timeout=5)
        self.assertEqual(received, [b"ready"])
        self.assertTrue(cleaned.is_set())

    async def test_early_break_from_consumer_closes_underlying_generator(self) -> None:
        events: list[str] = []

        async def frames():
            try:
                for i in range(100):
                    yield bytes([i])
            finally:
                await asyncio.sleep(0.01)
                events.append("closed")

        generator = signal_handler_generator(frames(), "test", logger)
        async for data in generator:
            self.assertEqual(data, b"\x00")
            break
        # loop.shutdown_asyncgens() (or explicit aclose) closes the suspended generator.
        await generator.aclose()

        self.assertEqual(events, ["closed"])

    async def test_normal_exhaustion_and_empty_source(self) -> None:
        async def one_item():
            try:
                yield b"only"
            finally:
                await asyncio.sleep(0.01)

        out = [d async for d in signal_handler_generator(one_item(), "t", logger)]
        self.assertEqual(out, [b"only"])

        async def empty():
            if False:
                yield b"none"

        out_empty = [d async for d in signal_handler_generator(empty(), "t", logger)]
        self.assertEqual(out_empty, [])

    async def test_signal_handler_event_delivers_sigterm(self) -> None:
        event = signal_handler_event("unit-test")
        loop = asyncio.get_running_loop()
        loop.call_later(0.02, os.kill, os.getpid(), signal.SIGTERM)
        try:
            await asyncio.wait_for(event.wait(), timeout=2)
        finally:
            loop.remove_signal_handler(signal.SIGTERM)
        self.assertTrue(event.is_set())
