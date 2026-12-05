/* step 1.
 * Rasterization and Shading.
 * We will draw a flat triangle, with each pixel color determined by
 * its three barycentric weights. */

package main

import "core:os"
import "core:fmt"

/* Global constants */
WIDTH  :: 320
HEIGHT :: 240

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

/* ---------------- MAIN ------------ */

main :: proc() {

	img := make([]f32, WIDTH * HEIGHT * 3)
	defer delete(img)

	/* background color, let's just use a dark gray */
	for i in 0..<len(img) do img[i] = 0.1

	/* color a triangle */
	draw_triangle(img, WIDTH, HEIGHT, {60, 200}, {260, 180}, {150, 30})

	if !write_ppm("triangle.ppm", img, WIDTH, HEIGHT) do os.exit(1)
}

