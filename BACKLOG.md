# Hetoimasia manager backlog

## Sample a freshly rendered colour target on the GPU

**Queued for het-manager.** Widdershins 069 draws a pixel-art world to a small colour target with depth, ends that pass, then enlarges the colour image into the window with a nearest-neighbour shader. The shader needs to sample the image produced **in the same frame**. The game-side renderer and its offscreen visual checks are ready. The published player still draws directly to the window.

### Engine work

1. Check current master and the issue tracker for an existing public solution. On the Widdershins pin `fb755f0bb451d9f4c75ad4aa9087d6ffd800fb13`, a colour target supports attachment writes and transfer reads. A texture supports transfer writes and sampling. The public recorder exposes readback, but lacks a GPU-only handoff between the two. Start with the [public recorder](packages/gpu-vulkan/glfw/src/Hetoimasia/GPU/Vulkan/GLFW.hs) and [native image usage](packages/gpu-vulkan/native/src/Hetoimasia/GPU/Vulkan/Native/Internal/Recording/Layer.hs).
2. If the gap remains, take a generic engine change through the usual issue and PR workflow. Either expose a sampleable colour attachment or allow a GPU-local copy from a colour target into a registered sampled texture. Widdershins can use matching single-sample RGBA8 sRGB images. The game should be able to end its first pass, record the handoff, and sample the result in the second pass on the same recorder and graphics queue, without CPU readback, re-upload or a host wait between passes. Support both window and surface-free recording.
3. Keep image usages, barriers, layouts, descriptor validity and resource retention in the engine. Specify what the caller allocates once, how it reuses resources while frames are in flight, and when it can release or replace them. Widdershins owns the canvas size, camera, nearest-neighbour shader and UI.

### Acceptance and handoff

- Run a surface-free Vulkan test with an asymmetric sRGB pattern. Render it, sample it in a second pass, then read back only the **final** output and compare the pixels. Change the pattern on the next frame so a stale image would fail. Exercise reuse across in-flight submissions and run with synchronization validation enabled.
- Check refused or interrupted recording and resource teardown against the engine’s ownership rules. A failed frame must leave later use and release safe.
- Give `ws-manager` the tracking issue, public API and call order, lifetime constraints, validation result and merged commit to pin. If current master already supports this sequence, send the working call sequence, tested commit and evidence instead.

The consumer and reproduction command are in `~/work/widdershins/tracker/069-present-the-logical-game-canvas.md` and `~/work/widdershins/.work/issues/069/manager-handoff.md`. Widdershins will qualify the new pin, connect its live recorder and repeat the full-display forest benchmark.
