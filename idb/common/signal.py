#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.


import asyncio
import signal
from collections.abc import AsyncGenerator, Sequence
from logging import Logger
from sys import stderr
from typing import TypeVar

_SIGNALS: Sequence[signal.Signals] = [signal.SIGTERM, signal.SIGINT]


def signal_handler_event(name: str) -> asyncio.Event:
    loop = asyncio.get_running_loop()
    stop: asyncio.Event = asyncio.Event()

    def signal_handler(sig: signal.Signals) -> None:
        print(f"\nStopping {name}", file=stderr)
        stop.set()

    for sig in _SIGNALS:
        loop.add_signal_handler(sig, lambda sig=sig: signal_handler(sig))

    print(f"Running {name} until ^C", file=stderr)
    return stop


T = TypeVar("T")


async def signal_handler_generator(
    iterable: AsyncGenerator[T, None], name: str, logger: Logger
) -> AsyncGenerator[T, None]:
    async def _close() -> None:
        try:
            await iterable.aclose()
        except Exception:
            pass

    event = signal_handler_event(name=name)
    stop_future = asyncio.ensure_future(event.wait())
    consume: asyncio.Task[T] | None = None

    try:
        while True:
            consume = asyncio.ensure_future(iterable.__anext__())
            done, _ = await asyncio.wait(
                [stop_future, consume], return_when=asyncio.FIRST_COMPLETED
            )
            if stop_future in done:
                # Cancel the pending read first, then join its task so the underlying
                # generator's finally block (e.g. sending the video stream `stop` frame)
                # runs to completion before this generator returns. Calling aclose()
                # while __anext__ is still running raises RuntimeError and leaves that
                # cleanup racing against loop shutdown.
                consume.cancel()
                await asyncio.gather(consume, return_exceptions=True)
                consume = None
                return
            try:
                item = consume.result()
            except StopAsyncIteration:
                consume = None
                return
            except BaseException:
                consume = None
                raise
            consume = None
            yield item
    finally:
        stop_future.cancel()
        await asyncio.gather(stop_future, return_exceptions=True)
        if consume is not None:
            if not consume.done():
                consume.cancel()
            await asyncio.gather(consume, return_exceptions=True)
        await _close()
