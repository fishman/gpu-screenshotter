---
title: gpu-screenshotter
---

# gpu-screenshotter

Wayland screenshot tool in Zig. Captures via the xdg-desktop-portal ScreenCast
interface over PipeWire, imports the DMA-BUF into EGL, converts colors on the
GPU, and writes a PNG. Falls back to a CPU path when the portal only delivers
shared-memory buffers.

Modeled on [gpu-screen-recorder](https://git.dec05eba.com/gpu-screen-recorder)'s
screenshot pipeline.

## Requirements

- Wayland session with xdg-desktop-portal + a ScreenCast implementation
  (xdg-desktop-portal-wlr, KDE, GNOME)
- zig 0.16.0
- System libs: dbus-1, pipewire-0.3, libspa, EGL, GLESv2, wayland-client

## Build

```
zig build
zig build test
```

## Usage

```
gpu-screenshotter [options]
  -o, --output <file>   output PNG file (default: screenshot-<timestamp>.png in
                        $XDG_SCREENSHOT_DIR or the current directory)
      --cursor          embed the cursor in the capture
      --window          capture a window (the portal shows a picker)
  -h, --help            show this help
```

## How it works

1. dbus: CreateSession -> SelectSources -> Start -> OpenPipeWireRemote
2. PipeWire stream negotiates the format and buffer type (DMA-BUF or MemPtr)
3. DMA-BUF frames: EGL import -> GLES2 quad shader swizzles/alpha -> glReadPixels
4. MemPtr frames: direct CPU conversion
5. PNG written via std.compress.flate

Screenshots keep the output's full physical resolution and declare its pixel
density (pHYs chunk, pixels per meter from the output's mode and physical
size). HiDPI-aware viewers display them at 1:1 screen pixels instead of
scaling them up on a scaled display.
