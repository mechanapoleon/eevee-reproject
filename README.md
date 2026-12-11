# eevee-reproject

This program takes the light rendered by Blender's EEVEE from different points of view, and reuses it to show the same scene from a new camera.
Rendering a frame with EEVEE is a costly operation, while the reprojection is around 30 times faster.
I need this for an upcoming game I'm working on, where the rooms are pre-rendered and the camera slides from one view to the next.

I built this from scratch: you can look at the commit history to see the step-by-step procedure to get here.

## How it works

The program starts from a few *probes* rendered by Blender. These probes are images from different points of view, with the render passes kept apart (diffuse light and color, specular light and color, emission and volume), together with the world position at every pixel.

Then, for a new camera, the program rasterizes the scene's triangles to know which point of the world each pixel shows. It looks for that point in the probes and it rebuilds the color from the passes the same way as Blender:

```
  new camera pixel --> world point p --> probe pixel that saw p --> color
```

If more than one probe saw p, the closest wins. If no probe saw it, the pixel is magenta.

## Building and running

You need the [Odin](https://odin-lang.org) compiler and a data folder: download `piano_room.zip` from the [releases](../../releases) page and unzip it into `data/`. Then:

```
odin build . -o:speed
./eevee-reproject data/piano_room
```

The argument is a folder with the files described below. The output is currently a `.ppm` image, named after the folder and written in the current directory.

## The data folder

A folder holds one scene seen from one camera:

| File | What it is |
|---|---|
| `camera.bin` | the camera we render from |
| `geometry.bin` | the scene, as a flat list of triangles in world space |
| `view.bin` | the 3D LUT for the color grading |
| `probe_0.bin`, `probe_1.bin`, ... | the probes; the program reads them until the first one missing |

All numbers are little endian. Positions are in meters, with Z up, as in Blender.

**camera.bin** (84 bytes)

```
  offset  size  field
       0     4  w, image width (u32)
       4     4  h, image height (u32)
       8    64  m, Blender's matrix_world, 16 f32 by rows
      72     4  f, focal length in pixels (f32)
      76     4  cx, image center x in pixels, from the left (f32)
      80     4  cy, image center y in pixels, from the top (f32)
```

The camera looks along -z, with x to the right and y up, as in Blender.

**geometry.bin**

```
  "ERPG", n (u32), then n triangles of 9 f32 (three xyz vertices)
```

**view.bin**

```
  "ERPV", size (u32), lo and hi (f32), then size^3 colors of 3 f32

  The table is a cube with size points on each side: its axes are the
  red, green and blue of the light, from 2^lo to 2^hi in logarithmic
  scale. The color of the point (r, g, b) is at (b*size + g)*size + r.
```

**probe_K.bin**

```
  "ERPP", a camera (84 bytes, as above), then 7 planes
  of w*h*3 f32, rows from the top, in this order:

  position, diffuse light, diffuse color, specular light,
  specular color, emission (plus environment), volume
```

There is no version field: if a format changes, its magic changes.


## Current limitations

- **Reflections**: specular light depends on where you look from, and a probe saw the scene from a different point than the camera. This can be improved, but it's the main trade-off we are making.
- **Points that no probe saw are magenta**: this can be fixed by making more probes.
- **Glass, mirrors and other transparent objects**: they currently show up as magenta areas.
- **Windows show no sky**: pixels with no geometry keep the background color.
- **One frame at a time**: no antialiasing yet.

## Data and credits

The code is released under the MIT license, see LICENSE.

The data in the release zips is not. The rooms are my work, made in Blender for my game, and all rights are reserved: you can download them to run and study this program, but please do not redistribute them or use them in other projects.

Some parts of the rooms come from others, and stay free:

- the painting in `piano_room` is *Portrait of a Man* by Francesco Hayez, in the public domain (from [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Francesco_Hayez_Portrait_of_a_man.jpg));
- the fabric, wood and plaster textures are from [Poly Haven](https://polyhaven.com), under CC0, by Colormass, Rico Cilliers, Dario Barresi, Dimitrios Savva, Jenelle van Heerden, Sergej Majboroda and Rob Tuytel.
