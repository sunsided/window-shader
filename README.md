# window-shader

Interior mapping demo on [game-toolkit](https://game-toolkit.dev/) and wgpu: a tower whose
facades are flat quads, yet every window shows a furnished room with depth and parallax,
from any angle. This is the trick behind the city windows of Marvel's Spider-Man and the
Matrix Awakens demo.

**[Live demo](https://sunsided.github.io/window-shader/)** in the browser: WebGPU where
available, else WebGL2. Add `?webgl` to the URL to force WebGL2 when a browser's WebGPU is
present but broken.

![A modern tower at night: lit rooms with furniture, curtains and bookshelves seen at an angle through flat facades](docs/screenshots/modern-night.png)

```sh
cargo run --release      # native
trunk serve --release    # web, on http://localhost:8080
```

Drag to orbit, right-drag to move the look-at point up and down, scroll to zoom. The panel
sets the time of day, floor plan (open-plan rooms, doors), lamps, glass, furniture,
curtains, window style (modern, Berlin Altbau, arched, Gründerzeit), tower size and camera
presets. Under *Behind the trick*, "Show the triangles" outlines the two triangles of each
facade, and turning "Interior mapping" off draws the same rooms as flat decals.

## How it works

All of it is in [`src/scene.wgsl`](src/scene.wgsl). Each storey has a world-space floor
plan: a grid of squares aligned with the window columns, where every 2x2 block becomes one,
two or four rooms by hash. A pixel on the glass casts its view ray into the room behind it
and walks the plan. It hits furniture, floor, ceiling or a wall, passes through open doors
into neighbouring rooms, or leaves through the room's other windows. Because rooms, doors and
furniture live in world space rather than per window, a corner room shows the same interior
from both facades, wide rooms span several windows, and doors connect.
Each room gets a layout (living room, bedroom, office, kitchen or TV lounge), wallpaper,
floor, lamp and curtains by hash, plus a sparse scattering of potted plants (a ray-traced
pot and leaf spheres), rugs and framed pictures.

Window shapes are one signed distance function per style: modern rectangles, tall Altbau
casements with T or + frames, and round-top arches. The facade cut-out, frames, reveals,
the view out from inside and the sun patches all use it, so they agree.

Daylight follows the sun: from each interior hit a ray goes towards the sun, and if it leaves
through a window, the point is sunlit, so window-shaped patches move across the rooms
during the day. Glass adds a Fresnel sky reflection; sky, ground and the tower's shadow are
ray-cast in a fullscreen pass.

| Altbau by day | Gründerzeit at night |
|---|---|
| ![Altbau facade with T-framed casements, stucco lintels and visible rooms by day](docs/screenshots/altbau-day.png) | ![Gründerzeit tower at night with arched ground and top floors](docs/screenshots/gruenderzeit-night.png) |

## Taking screenshots

`WINDOW_SHADER_SCREENSHOT=shot.png cargo run` saves one frame and quits. Optional
variables: `WINDOW_SHADER_PRESET` (`street`, `oblique`, `corner`, `aerial`),
`WINDOW_SHADER_TIME` (time of day in `[0, 1)`, 0.5 is noon), `WINDOW_SHADER_STYLE` (`modern`,
`altbau`, `arched`, `gruenderzeit`) and `WINDOW_SHADER_DEBUG=1` (triangles shown, interior
mapping off).
