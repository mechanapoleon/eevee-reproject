/* step 0. 
 * we will create and fill an image buffer with a test pattern and save it as 
 * PPM. 
*/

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
 * Values are clamped between 0 and 1, so that they are within the RBG limit.*/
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

/* ---------------- MAIN ------------ */

main :: proc() {

	/* we save an image in the PPM standard, allocating a linear array with
	 * the number of pixel and the value of their three RGB channels. */ 
	img := make([]f32, WIDTH * HEIGHT * 3)
	defer delete(img)

	/* Test pattern: red grows to the right, greens grows downward */
	for y in 0..<HEIGHT {
		for x in 0..<WIDTH {
			i := (y * WIDTH + x) * 3
			img[i] = f32(x) / WIDTH
			img[i+1] = f32(y) / HEIGHT
			img[i+2] = 0
		}
	}
	
	if !write_ppm("gradient.ppm", img, WIDTH, HEIGHT) do os.exit(1)
}

