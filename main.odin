/* step 3.
 * We are rewriting the function in step 2 so that we can specify
 * triangles in 3D space. Then we add a z-buffer to the rasterizer,
 * so that overlapping triangles are drawn appropriately. */

package main

import "core:os"
import "core:fmt"
import "core:math"

/* ---------- GLOBAL CONSTANTS ------------ */
WIDTH  :: 320
HEIGHT :: 240


/* -------------- DATA STRUCTURES --------- */
/* For the pinhole camera, we will be using the same fields
 * that Blender gives us and the same layout as the camera files
 * we will read later.
 * m is more easily seen as a 4x4 matrix, which we write as a
 * 16 dimensional array, m[r * 4 + c].
 * This is a block matrix, with the 3x3 representing the rotation,
 * and the last column (m[3], m[7] and m[11]) is the camera location.
 * f is the focal length in pixels.
 * (cx, cy) is the image center. */
Camera :: struct {
	w, h: int,
	m: [16]f32,
	f, cx, cy: f32,
}

/* This is the data structure for triangle vertices.
 * It's a point in 3D space, so it's specified by the three coordinates.
 * We are going to use:
 * - screen: the position on the screen,
 * - z: the distance from the screen. */
Vertex :: struct {
	screen: [2]f32,
	z:      f32,
}


/* ------------ UTILITIES --------------- */
/* write_ppm saves a float RGB image as a binary PPM (P6). This means:
 * - a small text header;
 * - one byte per channel, rows from the top.
 * Values are clamped between 0 and 1, so that they are within the RGB limit.*/
write_ppm :: proc(path: string, img: []f32, w, h: int) -> bool {
	header := fmt.aprintf("P6\n%d %d\n255\n", w, h)
	defer delete(header)

	out := make([]u8, len(header) + w*h*3)
	defer delete(out)

	copy(out, header)

	pixels := out[len(header):]
	for v, i in img {
		pixels[i] = u8(clamp(v, 0, 1) * 255 + 0.5)
	}

	if err := os.write_entire_file(path, out); err != nil {
		fmt.eprintln("can't write", path, ":", err)
		return false
	}
	return true
}

/* ------- RASTERIZATION AND SHADING  -------- */
/* draw_triangle takes the three vertices of a triangle
 * and computes the barycentric weights of each pixel.
 * The triangle is drawn as specified by color.
 * Each pixel is drawn only if the distance is
 * shorter than the depth of the currently drawn pixel */
draw_triangle :: proc(img: []f32, w, h: int, v0, v1, v2: Vertex, color: [3]f32, depth: []f32) {

	s0, s1, s2 := v0.screen, v1.screen, v2.screen
	area := (s1.x - s0.x) * (s2.y - s0.y) - (s2.x - s0.x) * (s1.y - s0.y)
	if area == 0 do return

	/* bounding box */
	min_x := max(int(min(s0.x, s1.x, s2.x)), 0)
	min_y := max(int(min(s0.y, s1.y, s2.y)), 0)
	max_x := min(int(max(s0.x, s1.x, s2.x)), w-1)
	max_y := min(int(max(s0.y, s1.y, s2.y)), h-1)

	for y in min_y..=max_y {
		for x in min_x..=max_x {
			/* sample the pixel at the center */
			px := f32(x) + 0.5
			py := f32(y) + 0.5
			/* b0, b1, b2 are the weights.
			 * We are going to use them for setting the shade */
			b0 := ((s1.x-px)*(s2.y-py) - (s2.x-px)*(s1.y-py)) / area
			b1 := ((s2.x-px)*(s0.y-py) - (s0.x-px)*(s2.y-py)) / area
			b2 := 1 - b1 - b0
			if b0 < 0 || b1 < 0 || b2 < 0 do continue

			j := y*w + x
			i := j*3
			z := 1 / (b0/v0.z + b1/v1.z + b2/v2.z)
			if z < depth[j] {
				img[i+0] = color[0]
				img[i+1] = color[1]
				img[i+2] = color[2]
				depth[j] = z
			}
		}
	}
}

/* -------- PROJECTION ON CAMERA ---------- */
/* project maps a world point p into the camera image.
 * project returns a Vertex.
 *
 * The code below is much more understandable with math notation.
 * In order to project, we need to move the point to the camera position,
 * and then rotate. So:
 * q = R^T d
 * where:
 * - d = p - t, is the position of the point with respect to the camera
 * - R^T is the transpose of the rotation matrix R, which is the upper left
 *   3x3 block in the 4x4 representation of the camera matrix m.
 *
 * Side view of the camera (the same holds for x, seen from above):
 *
 *                                    __.--P
 *                              __.--'     |
 *              screen    __.--'           |
 *                 |__.--'                 |  q.y
 *            __.--' <- y_s                |
 *      __.--'     |                       |
 *     o-----------+-----------------------+------->  viewing axis
 *    eye
 *     |<--- f --->|
 *     |<--------------- z --------------->|
 *
 * The two triangles are *similar*, so y_s / f = q.y / z.
 *
 * So the y position on the screen with respect to the center of the image
 * is q.y * f / z, and the same holds for the x axis. */
project :: proc(c: ^Camera, p: [3]f32) -> Vertex {
	m := &c.m
	/* d is the position of the point with respect to the camera */
	d := p - [3]f32{m[3], m[7], m[11]}

	qx := m[0]*d.x + m[4]*d.y + m[8]*d.z
	qy := m[1]*d.x + m[5]*d.y + m[9]*d.z
	qz := m[2]*d.x + m[6]*d.y + m[10]*d.z

	/* the camera follows the Blender convention and looks along -Z */
	z := -qz
	sx := c.cx + c.f*qx/z
	/* we are counting y as growing downward from the top,
	 * hence the minus sign */
	sy := c.cy - c.f*qy/z
	return {screen = {sx, sy}, z = z}
}


/* ---------------- MAIN ------------ */

main :: proc() {

	img := make([]f32, WIDTH * HEIGHT * 3)
	defer delete(img)

	depth := make([]f32, WIDTH * HEIGHT)
	defer delete(depth)
	for i in 0..<len(depth) do depth[i] = math.INF_F32

	/* background color, let's just use a dark gray */
	for i in 0..<len(img) do img[i] = 0.1

	/* camera standing 5m south of the origin,
	 * at eye height, looking north. */
	cam := Camera{
		w = WIDTH, h = HEIGHT,
		m = {
			1,  0,  0,   0,
			0,  0, -1,  -5,
			0,  1,  0, 1.5,
			0,  0,  0,   1,
		},
		/* lens 18 mm on a 36 mm sensor, 320 px wide: f = 18/36*320 = 160
		 * so 90 degrees horizontal field of view */
		f = 160,
		cx = WIDTH/2, cy = HEIGHT/2,
	}

	/* triangles */
	tri_a := [3][3]f32{{-2, 0, 0}, {2, 0, 0.5}, {0, 0, 3}}
	tri_b := [3][3]f32{{-2.5, -1.5, 1}, {2.5, 1.5, 1}, {0, -1, 2.8}}

	va0 := project(&cam, tri_a[0])
	va1 := project(&cam, tri_a[1])
	va2 := project(&cam, tri_a[2])

	vb0 := project(&cam, tri_b[0])
	vb1 := project(&cam, tri_b[1])
	vb2 := project(&cam, tri_b[2])

	/* color a triangle */
	red  := [3]f32{0.8, 0.2, 0.2}
	blue := [3]f32{0.2, 0.4, 0.9}
	draw_triangle(img, WIDTH, HEIGHT, va0, va1, va2, red, depth)
	draw_triangle(img, WIDTH, HEIGHT, vb0, vb1, vb2, blue, depth)

	if !write_ppm("triangles.ppm", img, WIDTH, HEIGHT) do os.exit(1)
}

