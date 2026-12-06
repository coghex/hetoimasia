# Corner shapes drawn by the 2D renderer

Render evidence for the shape retirement's renderer slice: the 15 corner masks drawn
offscreen on the device through the packed atlases, one row per facing (South, West,
North, East), masks 1 to 15 left to right.

![corner masks in four facings](corner-masks-four-facings.png)

- Source: the `matrix-Face*-0.25` read-backs of the `tra17-terrain` scenario, each 30 x 22
  pixels at zoom 0.25, magnified 4x with nearest-neighbour sampling and tiled; no other
  processing. Dark because the cells are minified and sun-lit at the default light.
- Command: `HETOIMASIA_NATIVE_SESSION=desktop bash tools/vulkan/run.sh native hetoimasia-gpu-vulkan-glfw:test:vulkan-native-tests -- --private-roots tra17-terrain`
- Result: every check passed (133 fixtures), at `55e62055`.
- Catalog: 43 maps, 60 facing lookups; normal atlas 768 x 384, colour atlas 288 x 64.
