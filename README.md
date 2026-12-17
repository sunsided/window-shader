# window-shader

Interior mapping demo on [game-toolkit](https://game-toolkit.dev/) and wgpu: a tower whose
facades are flat quads, yet every window shows a furnished room with depth and parallax,
from any angle. This is the trick behind the city windows of Marvel's Spider-Man and the
Matrix Awakens demo.

```sh
cargo run --release
```

Drag to orbit, right-drag to move the look-at point up and down, scroll to zoom. The panel
sets the time of day, room depth, lamps, glass, furniture, curtains, tower size and camera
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

Daylight follows the sun: from each interior hit a ray goes towards the sun, and if it leaves
through a window, the point is sunlit, so window-shaped patches move across the rooms
during the day. Glass adds a Fresnel sky reflection; sky, ground and the tower's shadow are
ray-cast in a fullscreen pass.

## Screenshots

`WINDOW_SHADER_SCREENSHOT=shot.png cargo run` saves one frame and quits. Optional
variables: `WINDOW_SHADER_PRESET` (`street`, `oblique`, `corner`, `aerial`),
`WINDOW_SHADER_TIME` (time of day in `[0, 1)`, 0.5 is noon), and `WINDOW_SHADER_DEBUG=1`
(triangles shown, interior mapping off).
