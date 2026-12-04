# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# This source code is licensed under the MIT license found in the
# LICENSE file in the root directory of this source tree.

"""``idb audio inject``, observed by an ordinary ``AVAudioRecorder`` that idb never talks to.

A peak at the tone's frequency and nothing at a control frequency is the played
file, not noise or clipping.
"""

from __future__ import annotations

import asyncio
import json
import math
import os
import struct
import tempfile
import wave
from pathlib import Path

from .harness import (
    HarnessError,
    idb_argv,
    IdbEndToEndTestCase,
    INSTALL_TIMEOUT_SECONDS,
    NotReady,
    run_attested_client,
    wait_until,
)

AUDIO_RECORDER_FIXTURE_ENV = "IDB_AUDIO_RECORDER_FIXTURE_PATH"
RECORDER_IDENTIFIER = "com.facebook.idb.AudioRecorderFixture"
INSERT_LIBRARIES_VARIABLE = "DYLD_INSERT_LIBRARIES"
ARMED_VARIABLE = "IDB_AUDIO_INJECTION"
SAMPLE_RATE = 48_000
TONE_FREQUENCY = 997.0
CONTROL_FREQUENCY = 733.0
TONE_DURATION_SECONDS = 3.0
UNARMED_RECORDING_DURATION_SECONDS = 2.0
# Generous: the tone starts after the recorder, and a recorder that stops mid-playback fails the
# injection. The measurement finds the tone anywhere in the capture.
RECORDING_DURATION_SECONDS = 20.0
READY_TIMEOUT_SECONDS = 30.0
MINIMUM_TONE_AMPLITUDE = 0.0005
MINIMUM_TONE_TO_CONTROL_RATIO = 20


class AudioInjectionTests(IdbEndToEndTestCase):
    def audio_recorder_fixture(self) -> Path:
        location = os.environ.get(AUDIO_RECORDER_FIXTURE_ENV)
        if not location:
            self.skipTest(
                f"{AUDIO_RECORDER_FIXTURE_ENV} is unset, so there is no recorder"
            )
        fixture = Path(location)
        if not fixture.is_file() or not os.access(fixture, os.X_OK):
            raise HarnessError(f"the audio recorder fixture is missing at {fixture}")
        return fixture

    async def install_recorder(self, fixture: Path) -> Path:
        self.addAsyncCleanup(self.uninstall_quietly, RECORDER_IDENTIFIER)
        await self.idb("install", str(fixture.parent), timeout=INSTALL_TIMEOUT_SECONDS)
        return await self.simctl.app_container(RECORDER_IDENTIFIER)

    def recording_directory(self, container: Path) -> Path:
        temporary = tempfile.TemporaryDirectory(
            prefix="idb-audio-", dir=container / "tmp"
        )
        self.addCleanup(temporary.cleanup)
        self.addAsyncCleanup(self.terminate_quietly, RECORDER_IDENTIFIER)
        return Path(temporary.name)

    async def test_injected_tone_is_captured_by_a_separate_recorder(self) -> None:
        container = await self.install_recorder(self.audio_recorder_fixture())
        self.addAsyncCleanup(self.set_microphone_permission, "reset")
        await self.set_microphone_permission("grant")

        directory = self.recording_directory(container)
        tone = directory / "tone997.wav"
        capture = directory / "capture.wav"
        ready = directory / "recorder-ready"
        initial_pid = directory / "initial-pid"
        resumed_pid = directory / "resumed-pid"
        self.write_tone(tone)
        repl_host = await self.install_fixture_app()
        self.addAsyncCleanup(self.terminate_quietly, repl_host)
        await self.terminate_quietly(repl_host)
        await self.launch_app(
            repl_host, launch_options=("--pid-file", str(initial_pid))
        )
        original_pid = int(json.loads(initial_pid.read_text())["pid"])
        self.assertGreater(original_pid, 0)
        await self.launch_app(
            repl_host,
            environment={INSERT_LIBRARIES_VARIABLE: "", ARMED_VARIABLE: "0"},
            launch_options=("-f", "--pid-file", str(resumed_pid)),
        )
        self.assertEqual(int(json.loads(resumed_pid.read_text())["pid"]), original_pid)
        await self.terminate_quietly(repl_host)
        await self.launch_app(
            RECORDER_IDENTIFIER,
            (str(capture), str(ready), str(RECORDING_DURATION_SECONDS)),
        )
        await self.wait_for_recorder(ready)
        await self.idb("audio", "inject", str(tone), timeout=60)
        self.assertEqual(
            await self.wait_for_recorder_result(ready, RECORDING_DURATION_SECONDS),
            (0, "1"),
        )

        amplitude = self.maximum_frequency_amplitude(capture, TONE_FREQUENCY)
        control_amplitude = self.maximum_frequency_amplitude(capture, CONTROL_FREQUENCY)
        self.assertGreater(amplitude, MINIMUM_TONE_AMPLITUDE)
        self.assertGreater(amplitude, control_amplitude * MINIMUM_TONE_TO_CONTROL_RATIO)

    async def test_an_unarmed_shim_changes_nothing_for_a_recorder(self) -> None:
        """An unarmed shim and an explicit app-launch opt-out preserve native recording."""
        fixture = self.audio_recorder_fixture()
        container = await self.install_recorder(fixture)
        self.addAsyncCleanup(self.set_microphone_permission, "reset")
        await self.set_microphone_permission("grant")
        shim = (
            self.environment.companion_path.parent
            / "Resources"
            / "libShimulator-iOS.dylib"
        )
        if not shim.is_file():
            raise HarnessError(f"the companion has no Shimulator at {shim}")

        # Both override whatever an armed guest `launchd` would pass down.
        without_shim = await self.record_briefly(
            fixture, {INSERT_LIBRARIES_VARIABLE: "", ARMED_VARIABLE: "0"}
        )
        with_unarmed_shim = await self.record_briefly(
            fixture,
            {INSERT_LIBRARIES_VARIABLE: str(shim), ARMED_VARIABLE: "0"},
        )
        self.assertEqual(with_unarmed_shim, without_shim)

        directory = self.recording_directory(container)
        ready = directory / "recorder-ready"
        await self.launch_app(
            RECORDER_IDENTIFIER,
            (
                str(directory / "capture.wav"),
                str(ready),
                str(UNARMED_RECORDING_DURATION_SECONDS),
            ),
            environment={INSERT_LIBRARIES_VARIABLE: "", ARMED_VARIABLE: "0"},
        )
        exit_code, armed = await self.wait_for_recorder_result(
            ready, UNARMED_RECORDING_DURATION_SECONDS
        )
        self.assertEqual(armed, "0")
        self.assertEqual((exit_code, ready.is_file()), without_shim)

    async def launch_app(
        self,
        bundle_id: str,
        app_arguments: tuple[str, ...] = (),
        environment: dict[str, str] | None = None,
        launch_options: tuple[str, ...] = (),
    ) -> None:
        arguments = (
            "launch",
            *launch_options,
            bundle_id,
            *app_arguments,
        )
        if environment is None:
            await self.idb(*arguments)
            return
        argv = idb_argv(self.environment, self.companion, *arguments)
        completed = await self._run_traced(
            argv,
            ["idb", *arguments],
            lambda: run_attested_client(
                argv,
                timeout=READY_TIMEOUT_SECONDS,
                env={
                    **os.environ,
                    **{f"IDB_{key}": value for key, value in environment.items()},
                },
                required=getattr(self, "requires_route_attestation", False),
            ),
            stdin=None,
            published=lambda _: None,
        )
        if completed.returncode != 0:
            self.fail_or_skip_for("launch app with app-scoped environment", completed)

    async def record_briefly(
        self, fixture: Path, environment: dict[str, str]
    ) -> tuple[int, bool]:
        """How a short recording ends: the recorder's exit status, and whether it started."""
        directory = self.make_temporary_directory()
        ready = directory / "recorder-ready"
        recorder = await asyncio.create_subprocess_exec(
            *self.simctl.argv(
                "spawn",
                self.udid,
                str(fixture),
                str(directory / "capture.wav"),
                str(ready),
                str(UNARMED_RECORDING_DURATION_SECONDS),
            ),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env={
                **os.environ,
                **{f"SIMCTL_CHILD_{key}": value for key, value in environment.items()},
            },
        )
        try:
            await asyncio.wait_for(recorder.communicate(), READY_TIMEOUT_SECONDS)
        finally:
            if recorder.returncode is None:
                recorder.kill()
                await recorder.wait()
        exit_code, armed = self.recorder_result(ready)
        self.assertEqual(armed, "0")
        self.assertEqual(exit_code, recorder.returncode)
        return exit_code, ready.is_file()

    def recorder_result(self, ready: Path) -> tuple[int, str]:
        outcome = json.loads(ready.with_suffix(".result").read_text())
        return int(outcome["exitCode"]), str(outcome["audioInjection"])

    async def wait_for_recorder_result(
        self, ready: Path, duration: float
    ) -> tuple[int, str]:
        async def check() -> tuple[int, str]:
            if ready.with_suffix(".result").is_file():
                return self.recorder_result(ready)
            raise NotReady("the recorder has not finished")

        return await wait_until(
            "The audio recorder did not finish", duration + 20, check
        )

    async def wait_for_recorder(self, ready: Path) -> None:
        async def check() -> None:
            if ready.is_file():
                return
            if ready.with_suffix(".result").is_file():
                self.fail(
                    f"the recorder exited before recording: {self.recorder_result(ready)}"
                )
            raise NotReady("the recorder has not started")

        await wait_until(
            "The audio recorder did not start", READY_TIMEOUT_SECONDS, check
        )

    async def set_microphone_permission(self, action: str) -> None:
        completed = await self.simctl.run(
            "privacy", self.udid, action, "microphone", RECORDER_IDENTIFIER
        )
        if completed.returncode != 0:
            raise HarnessError(
                f"simctl privacy {action} microphone failed: {completed.error_text}"
            )

    def write_tone(
        self, path: Path, duration_seconds: float = TONE_DURATION_SECONDS
    ) -> None:
        frames = bytearray()
        frame_count = int(SAMPLE_RATE * duration_seconds)
        for index in range(frame_count):
            sample = int(
                16_000 * math.sin(2 * math.pi * TONE_FREQUENCY * index / SAMPLE_RATE)
            )
            frames.extend(struct.pack("<h", sample))
        with wave.open(str(path), "wb") as output:
            output.setnchannels(1)
            output.setsampwidth(2)
            output.setframerate(SAMPLE_RATE)
            output.writeframes(frames)

    def maximum_frequency_amplitude(self, path: Path, frequency: float) -> float:
        """The loudest one-second reading of `frequency` anywhere in the capture."""
        with wave.open(str(path), "rb") as source:
            self.assertEqual(source.getnchannels(), 1)
            self.assertEqual(source.getsampwidth(), 2)
            sample_rate = source.getframerate()
            samples = struct.unpack(
                f"<{source.getnframes()}h", source.readframes(source.getnframes())
            )
        window = sample_rate
        self.assertGreaterEqual(
            len(samples),
            window,
            f"capture {path} has {len(samples)} frames; at least {window} are required for frequency analysis",
        )
        maximum = 0.0
        for start in range(0, len(samples) - window + 1, window // 2):
            sine = 0.0
            cosine = 0.0
            for offset, sample in enumerate(samples[start : start + window]):
                angle = 2 * math.pi * frequency * offset / sample_rate
                normalized = sample / 32768.0
                sine += normalized * math.sin(angle)
                cosine += normalized * math.cos(angle)
            maximum = max(maximum, 2 * math.hypot(sine, cosine) / window)
        return maximum
