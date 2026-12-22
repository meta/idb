#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.


import asyncio
import functools
import inspect
import logging
import time
from asyncio import CancelledError
from collections.abc import AsyncIterator, Callable, Coroutine, Sequence
from types import TracebackType
from typing import Any, AsyncContextManager, cast, TypeVar

import idb.common.plugin as plugin
from idb.common.types import LoggingMetadata
from idb.utils.typing import none_throws


logger: logging.Logger = logging.getLogger("idb")

# A cancelled asyncio task raises asyncio.CancelledError, which is not related
# to concurrent.futures.CancelledError and does not subclass Exception.
_CANCELLATIONS = (asyncio.CancelledError, CancelledError)

_AsyncFunctionT = TypeVar(
    "_AsyncFunctionT",
    bound=Callable[..., Coroutine[Any, Any, object]]
    | Callable[..., AsyncIterator[object]],
)


def _monotonic() -> float:
    return time.monotonic()


def _initial_info(
    args: Sequence[object], metadata: LoggingMetadata | None
) -> tuple[LoggingMetadata, float]:
    _metadata: LoggingMetadata = dict(metadata or {})
    if len(args):
        self_meta: LoggingMetadata | None = getattr(args[0], "metadata", None)
        if self_meta:
            _metadata.update(self_meta)
    start = _monotonic()
    return (_metadata, start)


class log_call(AsyncContextManager[None]):
    def __init__(
        self, name: str | None = None, metadata: LoggingMetadata | None = None
    ) -> None:
        self.name = name
        self.metadata: LoggingMetadata = metadata or {}
        self.start: float | None = None

    async def __aenter__(self) -> None:
        name = none_throws(self.name)
        logger.debug(f"{self.name} called")
        self.start = _monotonic()
        await plugin.before_invocation(name=name, metadata=self.metadata)

    async def __aexit__(
        self,
        exc_type: type[BaseException] | None,
        exception: BaseException | None,
        traceback: TracebackType | None,
    ) -> bool:
        name = none_throws(self.name)
        duration = int((_monotonic() - none_throws(self.start)) * 1000)
        if isinstance(exception, _CANCELLATIONS):
            logger.debug(f"{name} cancelled")
            await plugin.after_invocation(
                name=name,
                duration=duration,
                metadata={**self.metadata, "cancelled": True},
            )
        elif exception:
            logger.debug(f"{name} failed")
            await plugin.failed_invocation(
                name=name,
                duration=duration,
                exception=exception,
                metadata=self.metadata,
            )
        else:
            logger.debug(f"{name} succeeded")
            await plugin.after_invocation(
                name=name, duration=duration, metadata=self.metadata
            )
        return False

    def __call__(self, function: _AsyncFunctionT) -> _AsyncFunctionT:  # noqa: C901
        _name = self.name or function.__name__

        @functools.wraps(function)
        async def _async_wrapper(*args: Any, **kwargs: Any) -> Any:
            logger.debug(f"{_name} called")
            (_metadata, start) = _initial_info(args, self.metadata)
            await plugin.before_invocation(name=_name, metadata=_metadata)
            try:
                value = await cast(
                    Coroutine[Any, Any, object], function(*args, **kwargs)
                )
                logger.debug(f"{_name} succeeded")
                result_metadata = plugin.on_invocation_result(
                    name=_name, result=value, metadata=_metadata
                )
                if result_metadata:
                    _metadata = {**_metadata, **result_metadata}
                await plugin.after_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    metadata=_metadata,
                )
                return value
            except _CANCELLATIONS as ex:
                logger.debug(f"{_name} cancelled")
                _metadata["cancelled"] = True
                await plugin.after_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    metadata=_metadata,
                )
                raise ex
            except Exception as ex:
                logger.debug(f"{_name} failed")
                await plugin.failed_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    exception=ex,
                    metadata=_metadata,
                )
                raise ex

        @functools.wraps(function)
        async def _async_gen_wrapper(*args: Any, **kwargs: Any) -> Any:
            logger.debug(f"{_name} started")
            (_metadata, start) = _initial_info(args, self.metadata)
            await plugin.before_invocation(name=_name, metadata=_metadata)
            try:
                iterator = cast(AsyncIterator[object], function(*args, **kwargs))
                async for value in iterator:
                    yield value
                logger.debug(f"{_name} finished")
                await plugin.after_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    metadata=_metadata,
                )
            except _CANCELLATIONS as ex:
                logger.debug(f"{_name} cancelled")
                _metadata["cancelled"] = True
                await plugin.after_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    metadata=_metadata,
                )
                raise ex
            except Exception as ex:
                logger.debug(f"{_name} failed")
                await plugin.failed_invocation(
                    name=_name,
                    duration=int((_monotonic() - start) * 1000),
                    exception=ex,
                    metadata=_metadata,
                )
                raise ex

        if inspect.isasyncgenfunction(function):
            return cast(_AsyncFunctionT, _async_gen_wrapper)
        if inspect.iscoroutinefunction(function):
            return cast(_AsyncFunctionT, _async_wrapper)
        raise TypeError(
            "log_call requires an async function (coroutine or async generator)"
        )
