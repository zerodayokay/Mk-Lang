# Genesis

Watch dust collect into a molten world, fly over the cooling surface and pull back to see oceans under a moving cloud layer. Everything in the scene is procedural. The executable needs no texture files or shader downloads.

## Run it

From the repository root with Mk 0.15.1 and a Vulkan 1.3 driver, in PowerShell on Windows run

```powershell
mk build --release -o genesis.exe ./Dogfoods/genesis
.\genesis.exe live vulkan
```

Press Space to pause, Left or Right to seek one second, and Escape to close. The 36-second orbit loops. The window is also the default when you launch the executable without arguments.

For Direct3D 12, make DXC available at build time, for example through `MK_DXC`. Require DXIL and inspect both shader formats with

```powershell
mk build --release --emit-gpu ./genesis-shaders --require-dxil -o genesis.exe ./Dogfoods/genesis
.\genesis.exe live d3d12
```

## Save a frame or a film

A still takes the output path, width in pixels and position in the sequence from 0 to 1000. An existing output file will be replaced.

```powershell
.\genesis.exe still ocean.png 3840 1000 vulkan
```

Stream takes a dash for standard output, a width and a frame count. It includes both endpoints. Each frame is tightly packed RGBA8, top row first. Height is the nearest even number to width × 9/16. Progress and device information go to standard error.

With FFmpeg installed, a binary pipe in PowerShell 7.4 or later produces a silent 1080p film from 1440p frames.

```powershell
.\genesis.exe stream - 2560 1080 vulkan | ffmpeg -f rawvideo -pix_fmt rgba -s 2560x1440 -r 30 -i pipe:0 -vf "scale=1920:1080:flags=lanczos:out_color_matrix=bt709,format=yuv420p" -colorspace bt709 -color_primaries bt709 -color_trc bt709 -c:v libx264 -crf 14 -movflags +faststart genesis.mp4
```

## Follow a pixel

- [main.mk](src/main/main.mk) runs an 8 × 8 compute shader for exports. The host sends one 16-byte shot description, reuses a storage buffer and reads back the pixels.
- [live.mk](src/main/live.mk) draws a full-screen triangle and shades the same pixel function directly into a swapchain.
- [scene.mk](src/main/scene.mk) intersects the sphere and the tilted ring, then composites the atmosphere and sun.
- [planet.mk](src/main/planet.mk) and [fields.mk](src/main/fields.mk) build the surface, weather and coastlines from noise sampled on a rotating sphere. Change the thresholds in `World` to move the coast.
- [space.mk](src/main/space.mk) draws the star field and moves debris in circular orbits. The scene is an artistic time lapse. It uses analytic geometry and needs no hardware ray queries.
