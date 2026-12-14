#!/usr/bin/env python3
# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.


import asyncio
from collections.abc import AsyncIterator
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from grpclib.const import Status
from grpclib.exceptions import GRPCError, ProtocolError, StreamTerminatedError
from idb.common.types import IdbException
from idb.grpc.client import Client
from idb.grpc.idb_pb2 import InjectVideoRequest, InjectVideoResponse
from idb.grpc.tests.stream_test_support import make_client, ScriptedStream
from idb.utils.testing import TestCase


class _CompanionStream(ScriptedStream[InjectVideoResponse]):
    """Holds the response stream open until the client ends its side."""

    def __init__(self, *responses: InjectVideoResponse) -> None:
        super().__init__(*responses, block_after_responses=True)

    async def end(self) -> None:
        await super().end()
        self._block_after_responses = False


class _EndedByCompanionStream(ScriptedStream[InjectVideoResponse]):
    """Exits as grpclib's client stream does after the companion ends the RPC:
    it reads the companion's status only if the client has ended its side."""

    def __init__(
        self, *responses: InjectVideoResponse, error: GRPCError | None = None
    ) -> None:
        super().__init__(*responses)
        self._error = error

    async def __aexit__(self, exc_type: object, *_args: object) -> None:
        await super().__aexit__(exc_type, *_args)
        if exc_type is not None:
            return
        if ("end", None) not in self.transcript:
            raise ProtocolError("Outgoing stream was not ended")
        if self._error is not None:
            raise self._error


async def _drain(client: Client, back_path: str, front_path: str | None) -> None:
    async for _ in client.inject_video(
        back_path=back_path, front_path=front_path, loop=False, stop=asyncio.Event()
    ):
        pass


class InjectVideoTest(TestCase):
    async def test_starts_with_canonical_paths_and_yields_each_process_list(
        self,
    ) -> None:
        stream = _EndedByCompanionStream(
            InjectVideoResponse(),
            InjectVideoResponse(processes=["Camera"]),
            InjectVideoResponse(processes=["Camera", "Recorder"]),
        )
        client, open_rpc = make_client("inject_video", stream, is_local=True)
        stop = asyncio.Event()
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            front = Path(directory) / "front.mp4"
            front.write_bytes(b"front")
            link = Path(directory) / "link.mp4"
            link.symlink_to(back)

            seen = [
                processes
                async for processes in client.inject_video(
                    back_path=str(link), front_path=str(front), loop=False, stop=stop
                )
            ]
            expected_start = InjectVideoRequest.Start(
                back_path=str(back.resolve()),
                front_path=str(front.resolve()),
                loop=False,
            )

        self.assertEqual(seen, [[], ["Camera"], ["Camera", "Recorder"]])
        self.assertEqual(
            stream.sent, [(InjectVideoRequest(start=expected_start), False)]
        )
        self.assertEqual(stream.transcript[-2:], [("recv", None), ("end", None)])
        self.assertTrue(stream.exited)
        open_rpc.assert_called_once_with()

    async def test_a_companion_error_reaches_the_caller(self) -> None:
        message = "/tmp/back.mp4 holds no playable video track: Cannot Open"
        stream = _EndedByCompanionStream(
            error=GRPCError(Status.INVALID_ARGUMENT, message)
        )
        client, _ = make_client("inject_video", stream, is_local=True)
        stop = asyncio.Event()
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            with self.assertRaises(IdbException) as raised:
                async for _ in client.inject_video(
                    back_path=str(back), front_path=None, loop=False, stop=stop
                ):
                    pass
        stop.set()
        await asyncio.sleep(0)

        self.assertEqual(str(raised.exception), message)

    async def test_stopping_sends_stop_and_waits_for_the_companion_to_finish(
        self,
    ) -> None:
        stream = _CompanionStream(InjectVideoResponse())
        client, _ = make_client("inject_video", stream, is_local=True)
        stop = asyncio.Event()
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            iterator = client.inject_video(
                back_path=str(back), front_path=None, loop=True, stop=stop
            )

            self.assertEqual(await anext(iterator), [])
            stop.set()
            with self.assertRaises(StopAsyncIteration):
                await anext(iterator)

        # Let the read that stopping abandoned finish cancelling.
        await asyncio.sleep(0)
        [(start, _), (stop_request, _)] = stream.sent
        self.assertEqual(start.start.front_path, "")
        self.assertTrue(start.start.loop)
        self.assertEqual(
            stop_request, InjectVideoRequest(stop=InjectVideoRequest.Stop())
        )
        self.assertEqual(stream.read_cancellations, 1)
        self.assertEqual(
            stream.transcript[-3:],
            [("send", stop_request), ("end", None), ("recv", None)],
        )

    async def test_remote_client_streams_video_chunks_and_yields_updates(self) -> None:
        stream = _EndedByCompanionStream(
            InjectVideoResponse(),
            InjectVideoResponse(processes=["Camera"]),
        )
        client, open_rpc = make_client("inject_video", stream, is_local=False)
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.MP4"
            back.write_bytes(b"back-bytes")
            front = Path(directory) / "front.mov"
            front.write_bytes(b"front-bytes")

            seen = [
                processes
                async for processes in client.inject_video(
                    back_path=str(back),
                    front_path=str(front),
                    loop=True,
                    stop=asyncio.Event(),
                )
            ]

        self.assertEqual(seen, [[], ["Camera"]])
        self.assertEqual(
            [request for request, _ in stream.sent],
            [
                InjectVideoRequest(
                    start_upload=InjectVideoRequest.StartUpload(
                        back_extension="mp4",
                        front_extension="mov",
                        loop=True,
                        include_front=True,
                    )
                ),
                InjectVideoRequest(
                    chunk=InjectVideoRequest.Chunk(
                        camera=InjectVideoRequest.BACK, data=b"back-bytes"
                    )
                ),
                InjectVideoRequest(
                    chunk=InjectVideoRequest.Chunk(
                        camera=InjectVideoRequest.FRONT, data=b"front-bytes"
                    )
                ),
                InjectVideoRequest(upload_complete=InjectVideoRequest.UploadComplete()),
            ],
        )
        open_rpc.assert_called_once_with()

        # Back-only video with no extension sends include_front=False and empty extensions.
        stream = _EndedByCompanionStream(InjectVideoResponse())
        client, _ = make_client("inject_video", stream, is_local=False)
        with TemporaryDirectory() as directory:
            back = Path(directory) / "clip"
            back.write_bytes(b"raw")
            seen = [
                processes
                async for processes in client.inject_video(
                    back_path=str(back),
                    front_path=None,
                    loop=False,
                    stop=asyncio.Event(),
                )
            ]
        self.assertEqual(seen, [[]])
        self.assertEqual(
            [request for request, _ in stream.sent],
            [
                InjectVideoRequest(
                    start_upload=InjectVideoRequest.StartUpload(
                        back_extension="",
                        front_extension="",
                        loop=False,
                        include_front=False,
                    )
                ),
                InjectVideoRequest(
                    chunk=InjectVideoRequest.Chunk(
                        camera=InjectVideoRequest.BACK, data=b"raw"
                    )
                ),
                InjectVideoRequest(upload_complete=InjectVideoRequest.UploadComplete()),
            ],
        )

        # A read error is reported as such without sending upload_complete.
        async def unreadable(file_path: str) -> AsyncIterator[bytes]:
            raise PermissionError(13, "Permission denied", file_path)
            yield b""

        stream = ScriptedStream()
        client, _ = make_client("inject_video", stream, is_local=False)
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            with patch("idb.grpc.client.generate_file_chunks", unreadable):
                with self.assertRaisesRegex(IdbException, "Could not read"):
                    await _drain(client, str(back), None)
        self.assertEqual(
            [request.WhichOneof("control") for request, _ in stream.sent],
            ["start_upload"],
        )

        # Stopping during upload sends stop and ends cleanly without upload_complete.
        stop = asyncio.Event()
        stop.set()
        stream = _CompanionStream()
        client, _ = make_client("inject_video", stream, is_local=False)
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            seen = [
                processes
                async for processes in client.inject_video(
                    back_path=str(back), front_path=None, loop=True, stop=stop
                )
            ]
        self.assertEqual(seen, [])
        self.assertEqual(
            [request.WhichOneof("control") for request, _ in stream.sent],
            ["start_upload", "stop"],
        )

        # Early companion rejection during upload surfaces the companion's gRPC error.
        class _RejectingUploadStream(ScriptedStream[InjectVideoResponse]):
            async def send_message(
                self, message: InjectVideoRequest, end: bool = False
            ) -> None:
                if message.WhichOneof("control") == "chunk":
                    raise StreamTerminatedError("closed")
                await super().send_message(message, end=end)

            async def recv_message(self) -> InjectVideoResponse | None:
                raise GRPCError(
                    Status.FAILED_PRECONDITION,
                    "Video injection requires start as the first request",
                )

        client, _ = make_client(
            "inject_video", _RejectingUploadStream(), is_local=False
        )
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            with self.assertRaisesRegex(
                IdbException, "Video injection requires start as the first request"
            ):
                await _drain(client, str(back), None)

    async def test_rejects_non_files_before_opening_the_rpc(self) -> None:
        with TemporaryDirectory() as directory:
            back = Path(directory) / "back.mp4"
            back.write_bytes(b"back")
            missing = str(Path(directory) / "missing.mp4")
            for is_local in [True, False]:
                for back_path, front_path in [
                    (missing, None),
                    (directory, None),
                    (str(back), missing),
                    (str(back), directory),
                ]:
                    client, open_rpc = make_client(
                        "inject_video", ScriptedStream(), is_local=is_local
                    )
                    with self.assertRaisesRegex(IdbException, "not a regular file"):
                        await _drain(client, back_path, front_path)
                    open_rpc.assert_not_called()
