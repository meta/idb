# Microphone injection and output capture

`idb audio inject <file>` plays an audio file into the microphone input of the
apps running in a booted simulator, so an app under test hears a recording
wherever it would hear the microphone. One command is the whole interface: it
arms the simulator itself. The same shim can also capture what those apps play;
see [Output capture](#output-capture).

## The pieces

| Piece | Where |
|---|---|
| The shim loaded into guest processes | `Source/Shims/Shimulator/AudioInjection/` → `:libShimulator-iOS`, shipped once in the companion's `Resources/` |
| App launch preparation, injecting, waiting | `SimulatorAudioCommands.appLaunchEnvironment(_:)`, `inject(from:)` |
| The RPC | `inject_audio` in `//xplat/idb:idb.proto`, `InjectAudioMethodHandler` |
| End to end | `Source/EndToEndTests/test_audio.py`, launching the installed `:AudioRecorderFixtureSigned` app through `idb launch` |

The shared Swift `ShimulatorProtocol` target owns the versioned messages, the per-capability socket path and the client that serves it. `AudioInjectionController` contributes the capability name, the typed handler and WAV decoding. `AudioInjectionHAL.swift` owns the IO-proc lifecycle, the synthetic input and the realtime sample copy. The only C is the boundary Swift cannot express: `include/IDBAudioInjectionPrivate.h` declares the private HAL symbols, the `AudioToolbox` component calls the shim watches, and the audio thread's lock-free counters, and `IDBAudioInjectionInterpose.c` holds the dyld interpose records pointing at the Swift replacements in `AudioInjectionBootstrap.swift`.

It is **not** a guest service, and there is no `audio` verb on
`SimulatorFrameworkBridge`. A separate guest process cannot change what another
process captures: each process gets its own audio from the host's audio server.

## Interpose at the HAL boundary, not above it

The shim interposes `AudioDeviceCreateIOProcID`. `AudioToolbox` asks the host's
audio server for captured audio by registering an IO proc through that
`CoreAudio` entry point, and every capture path crosses it.

Interposing anything above it covers almost nothing. Measured on an iOS 26.2
simulator, a 997 Hz tone at 0.488 of full scale, magnitude of the tone in each
recorder's own capture:

| recording API | `AudioUnitRender` interposed | `AudioDeviceCreateIOProcID` interposed |
|---|---|---|
| `AudioQueue` input | 0.000189 | 0.488277 |
| `AVAudioEngine` input tap | 0.000051 | 0.488277 |
| `AVAudioEngine` with voice processing | 0.000045 | 0.488277 |
| `AVAudioRecorder` | 0.000023 | 0.488262 |
| An app driving a `RemoteIO` unit itself | 0.488000 | 0.488277 |

`AudioQueue`, `AVAudioEngine` and `AVAudioRecorder` pull captured audio inside
`AudioToolbox`. They do call `AudioUnitRender` across an image boundary, about 95
times a second, but never on the input bus, so only an app that renders a
`RemoteIO` input bus itself is covered from there.

## No microphone needed on the host

A simulator's audio input is its host's. Only on a host without a microphone does
the shim supply one: it reports the default output device as the default input,
gives any device without input streams one mono Float32 stream at the device's
rate, and hands the IO proc a buffer for it. A host with a microphone is left
alone, and injection replaces what it captures only while a file plays. Only an
IO proc whose client asked the stream's latency -- which a recorder does and a
player does not -- is filled or counted as having heard the injection.

The synthetic input exists only inside the process; the host's audio server
never has it. That is invisible to recorders, but not to a voice-processing unit
(`kAudioUnitSubType_VoiceProcessingIO`, which WebRTC and other calling stacks
use): it has the server aggregate the default input and output devices, the
server builds that aggregate with no input, and the unit's input-scope property
set then never returns, so CoreAudio aborts the app ("SetProperty: RPC timeout.
Apparently deadlocked."). So while a voice-processing unit exists in the process
the shim reports the host's own topology. It counts the units an app creates
through `AudioComponentInstanceNew` or `AudioComponentInstantiate` and disposes
of through `AudioComponentInstanceDispose`; a unit `AudioToolbox` creates inside
itself, where interposing does not reach, is not seen. A
voice-processing app on a host without a microphone therefore records nothing
and hears no injected audio, as without the shim; on a host with a microphone it
hears injected audio as before.

## Rules for the shim

idb's ordinary iOS test processes already load `libShimulator-iOS` for XCTest
support. App launches prepare microphone injection in that app's environment;
idb does not set the audio flag or shim in the guest `launchd` environment.

- **Do nothing unless armed.** The shim reads `IDB_AUDIO_INJECTION` and
  `IDB_AUDIO_CAPTURE` once, at load, and arms each only when its value is exactly
  `1`. Ordinary test launches default injection to `0`, preserving an explicit
  per-process opt-in. Armed for neither, every interposed function calls the
  original with the same arguments and returns its result: no thread, no extra
  HAL call, no synthetic input. Armed only for capture, the shim wraps IO procs
  and touches nothing else. Each entry point in `AudioInjectionHAL.swift` starts
  with that check, and the unit tests hold it.
- **Nothing blocks on the audio thread.** It reads no HAL property or file, only
  try-locks around copying samples, and never allocates or frees under that lock.
  Decoding, the socket and freeing finished audio stay on the client thread.
- **Serialize the shim's HAL reads with IO-proc creation.** A property read made
  while an IO proc is being created disturbs the device and costs the app its
  audio, so IO-proc creation and the client thread's sample-rate read hold the
  same lock.
- **Claim only what was played.** `accepted` means the audio thread took samples:
  a process that recorded once keeps its client for life, and would otherwise
  claim injections it never plays.
- **Playback position belongs to the IO proc.** Two recorders each hear the whole
  file. An injection is finished when nothing is still playing it and something
  played it to the end.
- **Key registrations on the `ioProcID` the HAL returned**, not the client data
  (`NULL` is legal) or the device (two recorders can share one).

## App-scoped preparation

`idb launch` automatically adds the bundled shim and `IDB_AUDIO_INJECTION=1`
to the app's launch environment. No device configuration or empty-WAV pre-arm
command is needed. `idb audio inject` controls playback, not process arming.

The shim reads its flag once at process startup. A normal resume keeps an
already-running app and its state; it does not restart the app to arm it.
A process launched without arming must be explicitly relaunched before it can
hear injected audio.

Caller-supplied `DYLD_INSERT_LIBRARIES` replaces guest inheritance. Preparation
preserves unrelated libraries and REPL support, replaces stale Shimulator paths
with the current bundled shim, and preserves an explicit audio flag, including
`0`. The guest `launchd` environment is only read, never changed.

Ordinary logic, hosted and UI test launches default their audio flag to `0`,
including on a simulator previously armed by an older companion. Explicit
per-process test opt-ins remain possible. These defaults protect new processes;
they cannot disarm a process that already cached the flag at startup.

## Output capture

The same interposition keeps what an app plays. A process launched with
`IDB_AUDIO_CAPTURE=1` has every IO proc wrapped: after the app's own proc has
rendered a cycle, the shim copies the output buffers, with the cycle's host time
and sample time, into a ring that belongs to that IO proc. Nothing is copied
unless a capture is running.

| Piece | Where |
|---|---|
| The ring and the copy on the audio thread | `AudioInjectionHAL.swift` (`keep`, `AudioCaptureHAL`) |
| The client that writes the file | `AudioCaptureController.swift`, over the `audio-capture` capability |
| The file format, shared with the companion | `AudioCaptureFile.swift` |

A capture starts when the companion serves the `audio-capture` socket with a
private directory. Each armed process that connects writes one file there,
named for its process identifier, and keeps writing while the companion stays
connected; the client drains the rings every poll. When the companion
disconnects, the process takes what is left, writes a summary of the frames it
dropped, and renames the file into place, so a reader never sees a file that is
still growing.

The capture is what the app wrote to the device, before the simulator's volume
and the host's output. Each chunk carries the device's host time for its first
frame, the clock the companion and the simulator's video share, so a reader can
place every process's audio on one timeline.

- **The audio thread never waits.** It writes only into free space in its own
  ring and drops a cycle that does not fit, counting the frames and marking the
  next chunk as following a gap.
- **Rings are freed only where no callback can reach them**: a destroyed IO
  proc's ring once the client has taken what is left in it, under the lock IO
  proc creation holds.
- **Only processes the shim was loaded into are captured.** An app idb did not
  launch, system sounds, and media WebKit plays in its own processes are not.

## Two device-level routes that look right and are not

Both were measured. Neither is worth re-attempting.

- **iOS microphone injection is compiled out of the simulator runtime.**
  `AVAudioSession`'s `MicrophoneInjection` API, `AVAudioPlayer.useInjectionDevice`
  and `_AXSSetAllowsMixToUplink` all bottom out in
  `AQIONode::SetMixTapToTelephonyUplink`, which in the runtime's `AudioToolbox` is
  `mov w0, #-0x2a6f; ret` — it always returns `-10863` — while
  `SetMixTapToTelephonyUplinkAllowedByUser` is a bare `ret`.
  `isMicrophoneInjectionAvailable` is correspondingly false and
  `microphoneInjectionPermission` reads `ServiceDisabled`. Granting
  `kTCCServiceMicrophoneInjection` in the simulator's own privacy database changes
  none of it: there is no implementation behind the gate. A recorder hears such
  playback only when the Mac's speakers are audible — that is the room, not the
  audio stack.
- **Selecting a host device for the guest's microphone works, but only for real
  devices.** `sim_input_device_uid` in the simulator's
  `var/run/simulatoraudio/audiosettings.plist` genuinely re-points one simulator's
  input: the guest watches that file and re-resolves the UID, and pointing one
  simulator elsewhere leaves its neighbour untouched. But the guest can only open
  a real HAL device. Every aggregate carrying a CoreAudio process tap is either
  refused outright or puts the hardware microphone on channel 0 — the only channel
  the guest reads — so the tap is never heard. A device that would carry injected
  audio has to come from a CoreAudio server plugin in
  `/Library/Audio/Plug-Ins/HAL`, which is a host install rather than something idb
  can do per simulator.
