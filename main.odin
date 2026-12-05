/* step 2.
 * Adding a pinhole camera. */

package main

import "core:os"
import "core:fmt"

/* Global constants */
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
/* draw_triangle takes the three vertices of a triangle (as floats)
 * and computes the barycentric weights of each pixel.
 * These weights are then used as colors for that pixel. */
draw_triangle :: proc(img: []f32, w, h: int, v0, v1, v2: [2]f32) {

	area := (v1.x - v0.x) * (v2.y - v0.y) - (v2.x - v0.x) * (v1.y - v0.y)
	if area == 0 do return

	/* bounding box */
	min_x := max(int(min(v0.x, v1.x, v2.x)), 0)
	min_y := max(int(min(v0.y, v1.y, v2.y)), 0)
	max_x := min(int(max(v0.x, v1.x, v2.x)), w-1)
	max_y := min(int(max(v0.y, v1.y, v2.y)), h-1)

	for y in min_y..=max_y {
		for x in min_x..=max_x {
			/* sample the pixel at the center */
			px := f32(x) + 0.5
			py := f32(y) + 0.5
			/* b0, b1, b2 are the weights.
			 * We are going to use them for setting the shade */
			b0 := ((v1.x-px)*(v2.y-py) - (v2.x-px)*(v1.y-py)) / area
			b1 := ((v2.x-px)*(v0.y-py) - (v0.x-px)*(v2.y-py)) / area
			b2 := 1 - b1 - b0
			if b0 < 0 || b1 < 0 || b2 < 0 do continue

			i := (y*w + x)*3
			img[i+0] = b0
			img[i+1] = b1
			img[i+2] = b2
		}
	}
}

/* -------- PROJECTION ON CAMERA ---------- */
/* project maps a world point p into the camera image.
 * screen is the position (in pixels) on the camera image.
 * z is the distance of p along the viewing axis.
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
project :: proc(c: ^Camera, p: [3]f32) -> (screen: [2]f32, z: f32) {
	m := &c.m
	/* d is the position of the point with respect to the camera */
	d := p - [3]f32{m[3], m[7], m[11]}

	qx := m[0]*d.x + m[4]*d.y + m[8]*d.z
	qy := m[1]*d.x + m[5]*d.y + m[9]*d.z
	qz := m[2]*d.x + m[6]*d.y + m[10]*d.z

	/* the camera follows the Blender convention and looks along -Z */
	z = -qz
	screen.x = c.cx + c.f*qx/z
	/* screen.y grows downward while the camera y grows upward,
	 * hence the minus sign */
	screen.y = c.cy - c.f*qy/z
	return
}


/* ---------------- MAIN ------------ */

main :: proc() {

	img := make([]f32, WIDTH * HEIGHT * 3)
	defer delete(img)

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

	triangle := [3][3]f32{{-2, 0, 0}, {2, 0, 0.5}, {0, 0, 3}}

	s0, _ := project(&cam, triangle[0])
	s1, _ := project(&cam, triangle[1])
	s2, _ := project(&cam, triangle[2])

	/* color a triangle */
	draw_triangle(img, WIDTH, HEIGHT, s0, s1, s2)

	if !write_ppm("triangle.ppm", img, WIDTH, HEIGHT) do os.exit(1)
}

