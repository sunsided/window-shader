# window-shader

[![Built with game-toolkit](https://img.shields.io/badge/built%20with-game--toolkit-ffb85c)](https://game-toolkit.dev/)

Interior mapping demo on [game-toolkit](https://game-toolkit.dev/) and wgpu: a city block
whose facades are flat quads, yet every window shows a furnished room with depth and
parallax, from any angle. This is the trick behind the city windows of Marvel's Spider-Man and the
Matrix Awakens demo.

**[Live demo](https://sunsided.github.io/window-shader/)** in the browser: WebGPU where
available, else WebGL2. When WebGPU is present but fails (a lost device, a panic), the page
reloads itself with WebGL2 and remembers that; the button in the bottom right corner
switches by hand, as do `?webgl` and `?webgpu` in the URL.

![A modern tower at night: lit rooms with furniture, curtains and bookshelves seen at an angle through flat facades](docs/screenshots/modern-night.png)

```sh
cargo run --release      # native
trunk serve --release    # web, on http://localhost:8080
```

Drag to orbit, right-drag to move the look-at point up and down, scroll to zoom. The panel
sets the time of day, floor plan (open-plan rooms, doors), how many flats are occupied and
whether their lamps follow the clock, glass, furniture, curtains, residents, the window
style (modern, Berlin Altbau, arched, Gründerzeit, brick), tower size, balconies, shops, the
city block around the tower, and camera presets. Under *Behind the trick*, "Show the
triangles" outlines the two triangles of each facade, *Flat decal* draws the same rooms as
flat pictures on the glass, and *Cubemap atlas* switches to the classic shortcut for
comparison.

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
pot and leaf spheres), rugs and framed pictures. Optionally (*People*, off by default)
some lit rooms have a resident: a basic silhouette card turned to the viewer, standing or
walking to and fro. Ground floors may hold
shops, with shelves of goods, a counter, a lit sign and opening hours. With the clock on,
every flat has its own evening: lamps go on when it gets dark enough for that tenant and off
at their bedtime.

The tower stands in a 3x3 block of neighbours, each with its own size, storeys, style and
tenants; every building is an instance of the same five quads, shaded in its own frame.
Balconies are the one piece of real geometry in front of the facades.

Window shapes are one signed distance function per style: modern rectangles, tall Altbau
casements with T or + frames, round-top arches and shopfronts. Brick facades sample a
texture generated at start-up; their windows still come from the same authored layout. The facade cut-out, frames, reveals,
the view out from inside and the sun patches all use it, so they agree.

Daylight follows the sun: from each interior hit a ray goes towards the sun, and if it leaves
through a window, the point is sunlit, so window-shaped patches move across the rooms
during the day. Glass adds a Fresnel sky reflection; sky, ground and the tower's shadow are
ray-cast in a fullscreen pass.

| Altbau by day | Gründerzeit at night |
|---|---|
| ![Altbau facade with T-framed casements, stucco lintels and wrought-iron balconies by day](docs/screenshots/altbau-day.png) | ![Gründerzeit facade at night with balconies, lit rooms and a shop sign](docs/screenshots/gruenderzeit-night.png) |
| **Brick by day** | **Traced rooms (left) against a cubemap atlas (right)** |
| ![Brick tower with soldier-course lintels and balconies by day](docs/screenshots/brick-day.png) | ![The same facade with traced rooms](docs/screenshots/traced-night.png) ![The same facade with cubemap atlas rooms](docs/screenshots/atlas-night.png) |

In atlas mode each window shows one of 16 rooms baked into a cube-face atlas each frame, the
technique as most games ship it: cheaper, but rooms are one cell deep, doors lead nowhere,
and a corner room shows two different rooms.

## Prior art

The technique is Joost van Dongen's [interior mapping](https://www.proun-game.com/Oogst3D/CODING/InteriorMapping/InteriorMapping.pdf)
(CGI 2008): rays traced against a world-space grid of rooms. This demo extends it with a
floor plan of merged rooms and doors, traced contents and sun patches, and keeps room and
storey layout in world space or authored data rather than deriving it from facade images.

## Taking screenshots

`WINDOW_SHADER_SCREENSHOT=shot.png cargo run` saves one frame and quits. Optional
variables: `WINDOW_SHADER_PRESET` (`street`, `oblique`, `corner`, `aerial`),
`WINDOW_SHADER_TIME` (time of day in `[0, 1)`, 0.5 is noon), `WINDOW_SHADER_STYLE` (`modern`,
`altbau`, `arched`, `gruenderzeit`, `brick`), `WINDOW_SHADER_INTERIOR` (`flat`, `traced`,
`atlas`) and `WINDOW_SHADER_DEBUG=1` (triangles shown, interior mapping off).

## License

Licensed under any of

- European Union Public Licence 1.2 ([LICENSE-EUPL-1.2](LICENSE-EUPL-1.2))
- MIT license ([LICENSE-MIT](LICENSE-MIT))
- Apache License 2.0 ([LICENSE-APACHE](LICENSE-APACHE))

at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted for
inclusion in this work by you, as defined in the Apache-2.0 license, shall be licensed as
above, without any additional terms or conditions.
