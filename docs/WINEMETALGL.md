# WineMetalGL (OpenGL on Metal) as an OpenGL backend

Status 2026-12-01: **experimental and off unless asked for.** The `wmgl` backend of
`build/win32u-unix/opengl_ios.c` compiles against the pinned Wine headers. The same calls, made through
a stand-in for `libOSMesa.dylib`, ran DOOM (2016) to its first level in the iOS simulator. **It has not
run on a device, and the app has not been built with it.**

## What WineMetalGL is

- WineMetalGL (https://github.com/metalsharp/WineMetalGL, LGPL-3.0-or-later) implements OpenGL 4.6,
  core and compatibility profiles, on Metal directly. There is no Vulkan layer and no Mesa in it.
- From 4.4.0 its release has an iOS package; Madeira pins `winemetalgl-4.9.1-ios-core.tar.gz`: `libwinemetalgl.dylib`
  for a device and for the simulator (arm64, **iOS 17.0 minimum** since 4.4.1; 4.4.0 needed iOS 26), and `include/winemetalgl/driver.h`,
  the C interface a host drives it through.
- On a GPU without BC texture compression (iPhones before the A17 Pro) it decodes or transcodes S3TC,
  RGTC and BPTC textures itself.

## Getting it (build/winemetalgl-ios/fetch.sh)

The script downloads the release's iOS package, checks it against the SHA-256 in the script and the
package's own file list, and stages

- `app/Madeira/gl/libwinemetalgl.dylib` (the device build; `WINEMETALGL_SDK=iphonesimulator` stages the
  simulator build instead), and
- `app/Madeira/licenses/WineMetalGL-*`, its licence and its third-party licences.

Nothing is built. It is the runtime component `winemetalgl` of `tools/build/runtime-components.json`.
To move to another release, change `VERSION` and `SHA` in the script and the version in the notices.

## Using it

`gl-backend = wmgl` in madeira.cfg, or in a game's own lines, or `MADEIRA_GL_BACKEND=wmgl`. Without
that line nothing changes: the default is still `zink` when it is bundled, and `gles` otherwise.
`d3d9 = wined3d` accepts either desktop backend.

The driver logs `[winios-gl] wmgl: test context says <renderer> | <version>` and
`desktop OpenGL (wmgl) driver ready`. When the library is missing, does not load (iOS before 26) or
cannot make a test context current, it logs `wmgl unavailable, falling back to OpenGL ES`.

## How the backend works

It reuses the zink backend's presenter. A window drawable draws into a WineMetalGL pbuffer of the
client size. A present calls `glFinish`, reads the frame back with `glReadPixels` (BGRA, bottom row
first) into the locked IOSurface slot of `madeira_zink_target_*`, and hands the slot to Metal. The
application's read framebuffer, read buffer, pack buffer and pack state are saved and put back around
the read. The `ml1340` perf line counts the finish and the read-back together as `flush-ms`.

## Limits

- **One read-back per frame.** WineMetalGL can present to a `CAMetalLayer` itself
  (`wmgl_surface_create_window`), without the copy through memory. The backend does not use that yet,
  because the presenter owns the window's layer and its frame pacing.
- **iOS 26.** On an older system dyld refuses the library and the driver falls back to OpenGL ES.
- **No OpenGL ES contexts** on this backend, as on zink: the read-back uses desktop OpenGL state.
- **Not tried:** 32-bit programs, wined3d on this backend, more than one window, a device.
- **In the simulator only:** Metal's largest texture is 8192, so DOOM (2016) needs Virtual Texturing
  Page Size = Low there. The simulator's Metal layer has no `presentDrawable:afterMinimumDuration:`, so
  `MADEIRA_GL_FPS_CAP=0` is needed there for either desktop backend.
