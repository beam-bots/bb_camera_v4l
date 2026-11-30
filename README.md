<!--
SPDX-FileCopyrightText: 2026 James Harton

SPDX-License-Identifier: Apache-2.0
-->

<img src="https://github.com/beam-bots/bb/blob/main/logos/beam_bots_logo.png?raw=true" alt="Beam Bots Logo" width="250" />

# bb_camera_v4l

[![CI](https://github.com/beam-bots/bb_camera_v4l/actions/workflows/ci.yml/badge.svg)](https://github.com/beam-bots/bb_camera_v4l/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache--2.0-green.svg)](https://opensource.org/licenses/Apache-2.0)
[![Hex version badge](https://img.shields.io/hexpm/v/bb_camera_v4l.svg)](https://hex.pm/packages/bb_camera_v4l)
[![Hexdocs badge](https://img.shields.io/badge/docs-hexdocs-purple)](https://hexdocs.pm/bb_camera_v4l)
[![REUSE status](https://api.reuse.software/badge/github.com/beam-bots/bb_camera_v4l)](https://api.reuse.software/info/github.com/beam-bots/bb_camera_v4l)
[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/beam-bots/bb_camera_v4l)

A [Beam Bots](https://github.com/beam-bots/bb) camera driver for Linux V4L2
devices — webcams, capture cards, CSI cameras — delivering raw I420 frames
through a supervised ffmpeg process.

It is a `BB.Sensor` and a `BB.Camera`, declared like any other sensor:

```elixir
topology do
  link :head do
    sensor :eye, {BB.Camera.V4L, device: "/dev/video0", width: 1280, height: 720}
  end
end
```

Consumers go through [`bb_camera`](https://github.com/beam-bots/bb_camera),
which shares one capture between all of them. Two browser tabs previewing the
same camera produce one ffmpeg, not two.

**Frames never travel on the robot's pubsub.** That carries capture lifecycle
only — `BeginCapture` and `EndCapture`. Frame bytes go over `bb_camera`'s
bounded media interface.

## Installation

```elixir
def deps do
  [
    {:bb, "~> 0.33"},
    {:bb_camera, "~> 0.1"},
    {:bb_camera_v4l, "~> 0.1"}
  ]
end
```

Working on this driver from a `bb_workspace` checkout instead? `BB_VERSION=local`
resolves `bb`, `bb_camera` and `bb_camera_ffmpeg` from the sibling checkouts
rather than from Hex.

## Requirements

- **Linux.** This driver speaks V4L2. Cameras on other platforms want a
  different driver behind the same `BB.Camera` interface — on macOS,
  [`bb_camera_avf`](https://github.com/beam-bots/bb_camera_avf).
- **ffmpeg** on `$PATH`.
- **A C compiler at build time**, for MuonTrap's wrapper program — see
  [`bb_camera_ffmpeg`](https://github.com/beam-bots/bb_camera_ffmpeg). Nerves
  toolchains have one.
- **Read access to the device node**, which on Debian means membership of the
  `video` group.

## Smoke test on a Debian laptop

This walks from nothing to two consumers sharing one capture. The first half
needs no camera at all, which is deliberate: if the synthetic source works and
the real one does not, the problem is the camera or its permissions, and you
have narrowed it down without guessing.

### 1. Install the tools

```sh
sudo apt update
sudo apt install ffmpeg v4l-utils
```

`v4l-utils` is not needed at runtime. It is how you ask the camera what it can
do — which this driver deliberately does not guess at on your behalf.

### 2. Prove the pipeline works without a camera

From the package directory:

```sh
BB_VERSION=local mix deps.get
BB_VERSION=local iex -S mix
```

`BB_VERSION=local` is needed on **both** commands. It is read each time mix
runs, not stored in the lockfile, so a shell that resolved `bb` from the
sibling checkout to fetch will resolve it from Hex to compile unless you say
so again.

Paste this robot into the session. It captures one of ffmpeg's own synthetic
sources: real ffmpeg, real scaler, real pipe, real framing — and no
hardware.

```elixir
defmodule SynthCam do
  use BB

  settings do
    name :synth_cam
  end

  topology do
    link :head do
      sensor :eye, {BB.Camera.V4L, lavfi: "testsrc2", width: 320, height: 240, frame_rate: 10}
    end
  end
end

{:ok, _pid} = SynthCam.start_link([])

{:ok, session} = BB.Camera.Media.open(SynthCam, :eye, format: {:raw, :I420})
{:ok, frame} = BB.Camera.Media.next(session, 10_000)

{frame.format, frame.width, frame.height, byte_size(frame.data)}
#=> {{:raw, :I420}, 320, 240, 115200}

File.write!("/tmp/frame.yuv", frame.data)
BB.Camera.Media.close(session)
```

Raw pixels don't describe themselves, so to look at one, tell ffmpeg what it
is — full-range I420 at the size the frame reported — in another terminal:

```sh
ffmpeg -f rawvideo -pixel_format yuv420p -color_range pc -video_size 320x240 \
  -i /tmp/frame.yuv /tmp/frame.png
xdg-open /tmp/frame.png
```

If that failed, nothing below will work, and the problem is ffmpeg rather than
your camera.

### 3. Find the camera

```sh
v4l2-ctl --list-devices
```

```
Integrated Camera: Integrated C (usb-0000:00:14.0-8):
        /dev/video0
        /dev/video1
        /dev/media0
```

A single webcam usually claims **two** `/dev/video*` nodes. Only the first is
the capture device; the second is a metadata node and will fail to produce
frames. Confirm which is which:

```sh
v4l2-ctl -d /dev/video0 --list-formats-ext
```

```
ioctl: VIDIOC_ENUM_FMT
        Type: Video Capture

        [0]: 'MJPG' (Motion-JPEG, compressed)
                Size: Discrete 1280x720
                        Interval: Discrete 0.033s (30.000 fps)
                Size: Discrete 640x480
                        Interval: Discrete 0.033s (30.000 fps)
        [1]: 'YUYV' (YUYV 4:2:2)
                Size: Discrete 640x480
                        Interval: Discrete 0.033s (30.000 fps)
```

A node that prints nothing under `Video Capture` is not the one you want.

Note what it supports. If `MJPG` is listed, pick a size and rate from under it;
over USB 2 that is usually the only way to get a high frame rate. If only
`YUYV` is listed, pass `input_format: :yuyv422`. Either way ffmpeg decodes to
I420, which costs CPU per frame.

Pick a size the camera lists. This driver does not enumerate any of this for
you, and if the camera hands back a different size from the one asked for,
ffmpeg **scales it to the requested size** — stretching it if the aspect ratio
differs — rather than reporting what the camera chose.

### 4. Check permissions

Ask the only question that matters — can you read it?

```sh
test -r /dev/video0 && echo readable || echo "no access"
```

If that says `readable`, you are done; skip to the next step.

On a desktop Debian install it usually does, even though the node is owned by
the `video` group and you are not in it:

```sh
ls -l /dev/video0
#=> crw-rw----+ 1 root video 81, 0 Nov 17 20:11 /dev/video0
```

The `+` is the giveaway: systemd-logind puts an ACL on the device granting the
user of the active local seat access to it. `getfacl /dev/video0` shows the
entry. That is why adding yourself to `video` is often cited and often
unnecessary.

It *is* necessary when there is no local seat — over SSH, from a service, in a
container, or on a headless board:

```sh
sudo usermod -aG video "$USER"
```

Then **log out and back in**. A new shell is not enough; the group list is
attached to your login session, and `id -nG` is the check.

A camera you have no permission to open fails the same way as one that is not
there: ffmpeg prints `Permission denied` on the console and capture ends. That
message is the fastest way to tell the two apart.

### 5. Capture from the real camera

Same shape as the synthetic one, pointed at the device you found. Defining it
in the IEx session means nothing to recompile and nothing to edit:

```elixir
defmodule MyCam do
  use BB

  settings do
    name :my_cam
  end

  topology do
    link :head do
      sensor :eye, {BB.Camera.V4L, device: "/dev/video0", width: 1280, height: 720, frame_rate: 30}
    end
  end
end

{:ok, _pid} = MyCam.start_link([])
```

Discovery works before anything is capturing:

```elixir
BB.Camera.discover(MyCam)
#=> [%BB.Camera.Info{name: :eye, path: [:head, :eye], status: :running,
#=>   stream_info: %BB.Camera.StreamInfo{format: {:raw, :I420}, width: 1280, height: 720, ...}}]
```

Watch the lifecycle, then open a consumer:

```elixir
BB.subscribe(MyCam, [:sensor, :head, :eye])

{:ok, first} = BB.Camera.Media.open(MyCam, :eye, format: {:raw, :I420})
flush()
#=> {:bb, [:sensor, :head, :eye],
#=>   %BB.Message{payload: %BB.Message.Camera.BeginCapture{subscriber_count: 1, ...}}}

{:ok, frame} = BB.Camera.Media.next(first, 10_000)
{frame.width, frame.height}
#=> {1280, 720}
File.write!("/tmp/camera.yuv", frame.data)
```

`frame.width` and `frame.height` are always the size you asked for. If the
picture in `/tmp/camera.yuv` looks stretched or soft once converted as in step
2, the camera gave ffmpeg a different size and ffmpeg scaled it; pick one from
`--list-formats-ext` instead.

### 6. Two consumers, one capture

Open a second one, and count the ffmpeg processes:

```elixir
{:ok, second} = BB.Camera.Media.open(MyCam, :eye, format: {:raw, :I420})
{:ok, _frame} = BB.Camera.Media.next(second, 10_000)
```

```sh
pgrep -ax ffmpeg
#=> 2193841 /usr/bin/ffmpeg -nostdin -hide_banner -loglevel error -f v4l2 -input_format mjpeg ...
```

One line. Both consumers are reading the same capture.

Note `pgrep -x`, matching the process name exactly: `pgrep -f ffmpeg` also
matches the shell command containing the word, which makes it look like there
are several when there is one.

### 7. Shut it down

```elixir
BB.Camera.Media.close(first)
BB.Camera.Media.close(second)
flush()
#=> {:bb, [:sensor, :head, :eye],
#=>   %BB.Message{payload: %BB.Message.Camera.EndCapture{reason: :no_subscribers, ...}}}
```

```sh
pgrep -ax ffmpeg
```

Nothing. Capture stops when the last consumer leaves, and the camera's light
goes out.

This is worth checking rather than assuming. Closing an Erlang port does *not*
kill the program behind it, and neither does killing the port's owner — both
were measured, and in both cases the process survived and was reparented to
init. ffmpeg runs under MuonTrap, which kills it when the VM's end of the pipe
closes for any reason, which is why there is nothing left here.

## A preview in a browser

`bb_liveview` mounts a dashboard that previews any camera a robot declares,
this one included. Declare the camera in your robot and point the
dashboard at it; there is nothing driver-specific to wire up.

Triage it the same way as the smoke test above. Swap this driver for
`bb_camera`'s synthetic camera to take hardware and ffmpeg out of the picture,
then `lavfi: "testsrc2"` to put ffmpeg back without the device, then the
device itself. Working on synthetic but not on lavfi is a `bb_camera` or
`bb_liveview` problem; working on lavfi but not on the device is the camera or
its permissions, and this README is where that is worked through.

## Options

| Option | Default | |
|---|---|---|
| `:device` | — | V4L2 device node. Required unless `:lavfi` is given |
| `:lavfi` | — | An ffmpeg synthetic source such as `"testsrc2"`, instead of a device |
| `:width`, `:height` | `640`, `480` | Any positive even size. Not checked against the device; every frame is this size |
| `:frame_rate` | `30` | A hertz unit, a number, or `{numerator, denominator}` for an exact rational such as `{30_000, 1001}` |
| `:input_format` | `:mjpeg` | V4L2 pixel format to ask the camera for. Output is I420 either way |
| `:ffmpeg` | `$PATH` | Path to the ffmpeg executable |
| `:drop_queue_len` | `8` | Shed frames while more reads than this are waiting |
| `:stdio_window` | 256 KiB | Bytes of output ffmpeg may have in flight unacknowledged |
| `:start_timeout_ms` | `10000` | Fail capture when no frame has arrived by then |
| `:stop_timeout_ms` | `2000` | How long ffmpeg gets after `SIGTERM` before `SIGKILL` |

## How it holds together

```
MuonTrap ──> ffmpeg ──pipe──> Capture ──frames──> BB.Camera.Hub ──> consumers
                                                       │
                                                       └─ lifecycle ──> BB.PubSub
```

- **`BB.Camera.V4L.Command`** builds the argument vector and validates it.
  No shell ever parses a device path. It forces ffmpeg's output to full-range
  I420 at the configured size with `-vf scale=W:H:out_range=full,format=yuv420p`,
  and passes frames through at whatever rate they arrive
  (`-fps_mode passthrough`) rather than letting ffmpeg duplicate them to hold
  a constant rate.
- **[`bb_camera_ffmpeg`](https://github.com/beam-bots/bb_camera_ffmpeg)** does
  the rest, shared with `bb_camera_avf`:
  - it runs ffmpeg under MuonTrap, so ffmpeg cannot outlive the capture, its
    owner or the VM;
  - it flow-controls ffmpeg's output, so what can queue in the VM is bounded;
  - it cuts the raw video stream into frames of exactly one frame's size;
  - it holds the first frame until the hub has been told capture started.

## Limitations

- **Linux only**, by design.
- **Timestamps are arrival times, not exposure times, and are not suitable for
  synchronisation.** The raw video stream ffmpeg writes has no container and
  therefore no timestamps of its own; a frame is stamped when the read
  completing it reached the BEAM. The gap between exposure and that moment
  covers the camera's pipeline, the USB transfer, V4L2's buffers, ffmpeg's
  muxer, the pipe and the BEAM's scheduler — and it **varies**, by whole frame
  intervals under load, since buffering and scheduling are not constant. Do
  not use these stamps to align two cameras with each other, or a camera with
  an IMU or an encoder. Something that carries hardware capture timestamps is
  needed for that, and this driver is not it.
- **The frame rate is reported as requested, not negotiated.** This driver
  does not query the device's rate back, so it does not claim it. What the
  frames actually did is measured by `BB.Camera.Hub` and reported separately
  in `BB.Message.Camera.CaptureState`.
- **No capability enumeration.** `v4l2-ctl --list-formats-ext` is the answer;
  the camera owns it.
- **The driver doesn't retry a failed capture; the hub does.** The failure is
  reported, and `bb_camera`'s hub asks for capture again after a backoff while
  anyone is still subscribed.
- **Changing an option that reaches ffmpeg restarts it.** V4L2 negotiates on
  open, so a new size or rate means a new capture: `EndCapture`, then
  `BeginCapture` once the replacement produces a frame. The old ffmpeg is
  confirmed gone before the new one is started, and if its teardown cannot be
  confirmed the replacement is refused rather than left to contend for the
  device.
- **ffmpeg's diagnostics go to the VM's console**, not into the error, because
  merging its stderr into its stdout would corrupt every frame.
- **The requested size, always.** A camera that negotiates a different size
  is scaled to the requested one rather than reported, because ffmpeg's
  console output — the only place the negotiated size appears — is not
  captured.
- **I420 only, and decoded on the host.** MJPEG from the camera is decoded by
  ffmpeg, which costs CPU per frame; `bb_camera` carries raw frames only.
- **Requires ffmpeg 5.1 or later**, for `-fps_mode`.

## Testing

```sh
BB_VERSION=local mix deps.get
BB_VERSION=local mix test                   # no camera, no ffmpeg needed
BB_VERSION=local mix test --include ffmpeg  # also runs ffmpeg for real
BB_VERSION=local mix check --no-retry
```

`BB_VERSION=local` goes on every command, including `deps.get`.

The default suite drives the driver through `bb_camera_ffmpeg`'s stub
backend, so every lifecycle case — a capture that fails, a stop racing a
start, a parameter change mid-stream — is a function call rather than
something to wait for. No test sleeps. Framing, flow control and process
cleanup are tested in `bb_camera_ffmpeg`.

The `:ffmpeg` tagged tests run this driver's own argument vector through real
ffmpeg against a synthetic source. They need ffmpeg, but no camera. The one
also tagged `:linux` needs ffmpeg's V4L2 input and is skipped elsewhere.

## Licence

Apache-2.0. See `LICENSES/`.
