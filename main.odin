/* step 12.
 * In this step, we change the tolerance factor that decides if a pixel
 * is seen or not seen by the probe, by making it dependent on the geometry.
 *
 * A probe pixel covers z / f meters at a distance z, and 1 / cos(theta) times
 * more when the probe sees the surface at an angle theta.
 * So we set the tolerance at one probe pixel, measured on the surface:
 *
 *   tolerance = MATCH_BASE + MATCH_PIXELS * z / (f * cos(theta))
 *
 * In order to do this, we keep the normal of every pixel. The point we look for can
 * be at most sqrt(0.5) pixels away from the nearest pixel center, so MATCH_PIXELS = 1
 * leaves some margin.
 *
 * The files we are reading are:
 * - camera.bin: the camera we render from
 * - geometry.bin: the scene as a flat list of triangles
 * - probe_0.bin, probe_1.bin, ...: the probes, what Blender saw from each
 *   camera, split into render passes. We read them until the first one is
 *   missing.
 *
 * The files are in the eevee-reproject FOLDER.
 * data/piano_room has ten probes, seen from a camera along a slide. */

package main

import "core:os"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:math/linalg"
import "core:path/filepath"

/* ---------- GLOBAL CONSTANTS ------------ */
NEAR          :: 0.03  // minimum distance from the camera
MATCH_BASE    :: 0.01  // meters (see find_in_probe)
MATCH_PIXELS  :: 1.0   // probe pixels (see find_in_probe)
MATCH_MIN_COS :: 0.2   // cos of the steepest angle we trust (see find_in_probe)

/* -------------- DATA STRUCTURES --------- */
/* Camera is the data structure where we keep the
 * data from "camera.bin", following the same order
 * and structure.
 * m is more easily seen as a 4x4 matrix, which we write as a
 * 16 elements array, m[r * 4 + c].
 * This is a block matrix: the 3x3 upper left block
 * is the rotation, and the last column
 * (m[3], m[7] and m[11]) is the camera location.
 * f is the focal length in pixels.
 * (cx, cy) is the image center. */
Camera :: struct {
	w, h: int,
	m: [16]f32,
	f, cx, cy: f32,
}

/* A probe is what Blender sees from one point of view.
 * It is not a single finished image, but a collection of them,
 * so that we can reuse its light from other cameras.
 * Probe keeps the camera it was rendered from and the planes:
 * planes[p] are slices into data (see load_probe). */
Probe :: struct {
	cam:    Camera,
	data:   []f32,
	planes: [Plane][]f32,
}

/* View stores the color that Blender
 * shows on the screen for a given light.
 * Blender goes from light to color in several
 * steps (the compositor, the exposure, the view transform):
 * we keep a table of the results computed by Blender itself.
 *
 * This is a 3D lookup table (LUT). It can be visualized as a
 * cube, whose three axes are the red, green and blue of the light,
 * with size points each, from 2^lo to 2^hi in logarithmic scale.
 * The color of the point (r, g, b) is stored at:
 *   colors[(b*size + g)*size + r] */
View :: struct {
	size:   int,
	lo, hi: f32,
	colors: [][3]f32,
}

/* Plane names the planes of a probe.
 * Each one is an EEVEE render pass, i.e. a
 * w * h image with three f32 per pixel.
 * They are listed in the same order they are stored in probe_K.bin.
 * The order is the file format: reordering these names
 * reads the wrong plane without any error. */
Plane :: enum {
	Position,
	Diffuse_Light,
	Diffuse_Color,
	Specular_Light,
	Specular_Color,
	Emission,
	Volume,
}

/* This is the data structure for triangle vertices.
 * It's a point in 3D space, so it's specified by three coordinates.
 * We are also adding another information: the position in the world.
 *
 * This is made of:
 * - screen: the position on the screen,
 * - z: the distance from the camera.
 * - world: is the position in the "world" of the vertex.
 *
 * POSSIBLE OPTIMIZATION: instead of storing the whole world position,
 * we could just store a single depth coordinate and use
 * the inverse projection to get the other coordinates.
 * This will decrease the use of memory at the cost of more operations.*/
Vertex :: struct {
	screen: [2]f32,
	z:      f32,
	world:  [3]f32,
}


/* ------------ UTILITIES --------------- */
/* save_ppm saves a float RGB image as a binary PPM (P6). This means:
 * - a small text header;
 * - one byte per channel, rows from the top.
 *
 * view_color gives the color of each pixel, so the operations
 * are, in order:
 *
 *  linear light --> view_color --> byte */
save_ppm :: proc(path: string, img: []f32, w, h: int, view: ^View) -> bool {
	header := fmt.aprintf("P6\n%d %d\n255\n", w, h)
	defer delete(header)

	out := make([]u8, len(header) + w*h*3)
	defer delete(out)

	copy(out, header)

	pixels := out[len(header):]
	for j in 0..<w*h {
		c := view_color(view, pixel_at(img, j))
		for k in 0..<3 {
			pixels[j*3+k] = u8(c[k] * 255 + 0.5)
		}
	}

	if err := os.write_entire_file(path, out); err != nil {
		fmt.eprintln("can't write", path, ":", err)
		return false
	}
	return true
}

/* view_color returns the color to show on the screen for a given
 * light. The View doesn't have every possible light, so we mix the
 * colors of the 8 points around it (trilinear interpolation). */
view_color :: proc(view: ^View, light: [3]f32) -> [3]f32 {
	last := f32(view.size - 1)
	p: [3]int
	f: [3]f32
	for k in 0..<3 {
		/* log2(0) is -inf, so we keep the light above zero */
		stops := math.log2(max(light[k], 1e-30))
		t := (stops - view.lo) / (view.hi - view.lo) * last
		t = clamp(t, 0, last)
		p[k] = min(int(t), view.size - 2)
		f[k] = t - f32(p[k])
	}

	c := view.colors
	dr, dg, db := 1, view.size, view.size * view.size
	i := p[0]*dr + p[1]*dg + p[2]*db

	/* mix along red, from 8 colors to 4 */
	c00 := math.lerp(c[i],       c[i+dr],       f[0])
	c10 := math.lerp(c[i+dg],    c[i+dg+dr],    f[0])
	c01 := math.lerp(c[i+db],    c[i+db+dr],    f[0])
	c11 := math.lerp(c[i+dg+db], c[i+dg+db+dr], f[0])

	/* mix along green, from 4 colors to 2 */
	c0 := math.lerp(c00, c10, f[1])
	c1 := math.lerp(c01, c11, f[1])

	/* along blue, from 2 to 1 */
	return math.lerp(c0, c1, f[2])
}

/* pixel_at returns the pixel k of an RGB plane as a vector */
pixel_at :: proc(plane: []f32, k: int) -> [3]f32 {
	return {plane[k*3+0], plane[k*3+1], plane[k*3+2]}
}

/* parse_camera turns the 84 bytes of a camera into a Camera.
 * This is the expected layout, all little endian:
 *   offset  size        content
 *   0       4  (u32)    w
 *   4       4  (u32)    h
 *   8       64 (16 f32) m, row by row
 *   72      4  (f32)    f
 *   76      4  (f32)    cx
 *   80      4  (f32)    cy */
parse_camera :: proc(data: []u8) -> (cam: Camera) {
	assert(len(data) == 84)

	ints := slice.reinterpret([]u32, data[0:8]) // width and height
	floats := slice.reinterpret([]f32, data[8:84]) // 16 for m, then f, cx, cy

	cam.w = int(ints[0])
	cam.h = int(ints[1])
	copy(cam.m[:], floats[0:16])
	cam.f = floats[16]
	cam.cx = floats[17]
	cam.cy = floats[18]
	return
}

/* load_camera loads camera.bin, which is the 84 bytes of a camera
 * exported from Blender */
load_camera :: proc(path: string) -> (cam: Camera, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path, ":", err)
		return
	}
	defer delete(data)

	if len(data) != 84 {
		fmt.eprintln(path, "is", len(data), "bytes, expected 84")
		return
	}
	return parse_camera(data), true
}

/* load_geometry loads the scene geometry exported from Blender.
 * It is a flat list of triangles, already in world coordinates:
 * meters, Z up.
 *
 * The file format, all little endian:
 *
 *   offset  size       content
 *   0       4          "ERPG", Eevee ReProject Geometry
 *   4       4 (u32)    n, the number of triangles
 *   8       n * 36     the triangles, each made of three vertices of three f32 */
load_geometry :: proc(path: string) -> (tris: [][3][3]f32, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path, ":", err)
		return
	}
	defer delete(data)

	if len(data) < 8 || string(data[0:4]) != "ERPG" {
		fmt.eprintln(path, "is not a geometry file")
		return
	}

	n := int(slice.reinterpret([]u32, data[4:8])[0])
	if len(data) != 8 + n * 36 {
		fmt.eprintln(path, "is", len(data), "bytes, expected", 8 + n*36)
		return
	}

	src := slice.reinterpret([][3][3]f32, data[8:])
	tris = make([][3][3]f32, len(src))
	copy(tris, src)
	ok = true
	return
}

/* load_probe loads a probe rendered by Blender:
 * the camera it was rendered from, and seven images of the same size, the planes.
 *
 * The file format, all little endian:
 *   offset  size         content
 *   0       4            "ERPP", Eevee ReProject Probe
 *   4       84           the camera (see parse_camera)
 *   88      7 * w*h*3*4  the planes, each w*h*3 f32, rows from the top:
 *                        position, diffuse light, diffuse color,
 *                        specular light, specular color,
 *                        emission + environment, volume
 *
 * On success the planes are copied in probe.data, which the caller owns
 * and must delete(): probe.planes[k] are just views into it. */
load_probe :: proc(path: string) -> (probe: Probe, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path, ":", err)
		return
	}
	defer delete(data)

	if len(data) < 88 || string(data[0:4]) != "ERPP" {
		fmt.eprintln(path, "is not a probe file")
		return
	}

	probe.cam = parse_camera(data[4:88])
	plane_len := probe.cam.w * probe.cam.h * 3
	if len(data) != 88 + len(Plane)*plane_len*4 {
		fmt.eprintln(path, "is", len(data), "bytes, expected", 88 + len(Plane)*plane_len*4)
		return
	}

	probe.data = make([]f32, len(Plane)*plane_len)
	copy(probe.data, slice.reinterpret([]f32, data[88:]))
	for p in Plane {
		k := int(p)
		probe.planes[p] = probe.data[k*plane_len : (k+1)*plane_len]
	}
	ok = true
	return
}

/* load_view loads view.bin, the table of a View.
 *
 * The file format, all little endian:
 *
 *   offset  size         content
 *   0       4            "ERPV", Eevee ReProject View
 *   4       4 (u32)      size
 *   8       8 (2 f32)    lo, hi
 *   16      size^3 * 12  the colors, three f32 each
 *
 * On success the caller owns view.colors and must delete() it. */
load_view :: proc(path: string) -> (view: View, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("can't read", path, ":", err)
		return
	}
	defer delete(data)

	if len(data) < 16 || string(data[0:4]) != "ERPV" {
		fmt.eprintln(path, "is not a view file")
		return
	}

	size := int(slice.reinterpret([]u32, data[4:8])[0])
	n := size * size * size
	if len(data) != 16 + n*12 {
		fmt.eprintln(path, "is", len(data), "bytes, expected", 16 + n*12)
		return
	}

	range := slice.reinterpret([]f32, data[8:16])
	view.size = size
	view.lo = range[0]
	view.hi = range[1]

	view.colors = make([][3]f32, n)
	copy(view.colors, slice.reinterpret([][3]f32, data[16:]))
	ok = true
	return
}

/* ------------- RASTERIZER  ------------- */
/* rasterize_triangle takes the three vertices of a triangle
 * and computes the barycentric weights of each pixel it covers.
 * If the triangle is the nearest thing so far in that pixel,
 * it writes the distance in depth and the position in the world,
 * both interpolated, and the normal of the triangle. */
rasterize_triangle :: proc(world, normals: []f32, w, h: int, v0, v1, v2: Vertex, depth: []f32) {

	s0, s1, s2 := v0.screen, v1.screen, v2.screen
	area := (s1.x - s0.x) * (s2.y - s0.y) - (s2.x - s0.x) * (s1.y - s0.y)
	if area == 0 do return

	/* compute the normal of the triangle */
	n := linalg.normalize(linalg.cross(v1.world - v0.world, v2.world - v0.world))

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
			 * We use them to interpolate the distance and
			 * the position in the world. */
			b0 := ((s1.x-px)*(s2.y-py) - (s2.x-px)*(s1.y-py)) / area
			b1 := ((s2.x-px)*(s0.y-py) - (s0.x-px)*(s2.y-py)) / area
			b2 := 1 - b1 - b0
			if b0 < 0 || b1 < 0 || b2 < 0 do continue

			j := y*w + x
			i := j*3
			z := 1 / (b0/v0.z + b1/v1.z + b2/v2.z)
			if z < depth[j] {
				p := (b0*v0.world/v0.z + b1*v1.world/v1.z + b2*v2.world/v2.z) * z
				world[i+0] = p.x
				world[i+1] = p.y
				world[i+2] = p.z
				normals[i+0] = n.x
				normals[i+1] = n.y
				normals[i+2] = n.z
				depth[j] = z
			}
		}
	}
}

/* ------------ SHADER ------------------- */
/* find_in_probe tells which probe pixel saw the world point p.
 *
 * We project p into the probe's camera, getting a pixel.
 * Since the probe may have seen an object between its camera and p,
 * we compare p with the position the probe recorded there, and use the
 * pixel only if they are within a distance "match".
 *
 * Since Blender averages the position on the edges of objects with what is
 * behind, the right pixel may not match while a neighbor does.
 * Thus we look at the pixel and its 8 neighbors and keep the closest.
 * In addition to the pixel, find_in_probe returns z, which is how
 * far the point is in front of the probe's camera. */
find_in_probe :: proc(probe: ^Probe, p, n: [3]f32) -> (k: int, z: f32, ok: bool) {
	q := to_camera(&probe.cam, p)
	z = -q.z
	if z < NEAR do return

	v := to_screen(&probe.cam, q, p)
	x := int(math.floor(v.screen.x))
	y := int(math.floor(v.screen.y))

	/* the pixel and its 8 neighbors, cut to the image */
	x0, x1 := max(x-1, 0), min(x+1, probe.cam.w-1)
	y0, y1 := max(y-1, 0), min(y+1, probe.cam.h-1)

	/* keep the neighbor whose position is closest to p */
	pos := probe.planes[.Position]
	best := math.INF_F32
	for ny in y0..=y1 {
		for nx in x0..=x1 {
			nk := ny*probe.cam.w + nx
			d := linalg.length2(pixel_at(pos, nk) - p)
			if d < best {
				best = d
				k = nk
			}
		}
	}

	/* a probe pixel covers more surface the farther it is: z / f meters
	 * at distance z, and 1 / cos θ times more when the probe sees the
	 * surface at an angle θ. To account for that, the tolerance grows by
	 * MATCH_PIXELS of them. */
	eye := [3]f32{probe.cam.m[3], probe.cam.m[7], probe.cam.m[11]}
	cos_theta := max(abs(linalg.dot(n, linalg.normalize(eye-p))), MATCH_MIN_COS)

	match := MATCH_BASE + MATCH_PIXELS*z / (probe.cam.f * cos_theta)
	if best > match*match do return

	ok = true
	return
}

/* shade decides the color of each pixel.
 * In order to do that, we take the data computed in Blender from the probes.
 *
 * For every pixel, we take its world point p and look for it in every probe
 * using find_in_probe. Among the probes that see p, the one that is the
 * closest (z is the smallest) wins.
 *
 * To compute the color itself, we compose the data the same way as Blender:
 *
 *   diffuse light * diffuse color + specular light * specular color +
 *   emission + volume
 *
 * Pixels no probe saw are colored magenta, so they're easy to spot,
 * and are marked in missing. */
shade :: proc(img, world, normals, depth: []f32, missing: []bool, probes: []Probe) {
	for j in 0..<len(depth) {
		if depth[j] == math.INF_F32 do continue

		p := pixel_at(world, j)
		n := pixel_at(normals, j)

		/* the closest probe that sees p */
		best: ^Probe
		best_k := 0
		best_z := math.INF_F32
		for &probe in probes {
			k, z, ok := find_in_probe(&probe, p, n)
			if ok && z < best_z {
				best, best_k, best_z = &probe, k, z
			}
		}
		if best == nil {
			missing[j] = true
			/* color missing pixels magenta so they are easy to spot */
			img[j*3+0], img[j*3+1], img[j*3+2] = 1, 0, 1
			continue
		}
		pl := &best.planes

		/* the same sum Blender uses to compose the passes */
		dl := pixel_at(pl[.Diffuse_Light], best_k)
		dc := pixel_at(pl[.Diffuse_Color], best_k)
		sl := pixel_at(pl[.Specular_Light], best_k)
		sc := pixel_at(pl[.Specular_Color], best_k)
		em := pixel_at(pl[.Emission], best_k)
		vo := pixel_at(pl[.Volume], best_k)
		c := dl*dc + sl*sc + em + vo

		img[j*3+0] = c.x
		img[j*3+1] = c.y
		img[j*3+2] = c.z
	}
}

/* -------- PROJECTION ON CAMERA ---------- */
/* to_camera maps a world point p into the camera space. Its axes,
 * seen from behind the camera (the Blender convention):
 *
 *            +y  (towards the top of the image)
 *             ^
 *             |
 *             |
 *   ----------o---------->  +x  (towards the right of the image)
 *            /
 *           /
 *         +z  (backwards, behind the camera)
 *
 * The camera looks along -z, into the image.
 *
 * The code below is much more understandable with math notation.
 * In order to project, we need to move the point to the camera position,
 * and then rotate. So:
 * q = R^T d
 * where:
 * - d = p - t, is the position of the point with respect to the camera
 * - R^T is the transpose of the rotation matrix R, which is the upper left
 *   3x3 block in the 4x4 representation of the camera matrix m. */
to_camera :: proc(c: ^Camera, p: [3]f32) -> [3]f32 {
	m := &c.m
	/* d is the position of the point with respect to the camera */
	d := p - [3]f32{m[3], m[7], m[11]}

	return {
		m[0]*d.x + m[4]*d.y + m[8]*d.z,
		m[1]*d.x + m[5]*d.y + m[9]*d.z,
		m[2]*d.x + m[6]*d.y + m[10]*d.z,
	}
}

/* to_screen maps a point q in camera space to a Vertex.
 * - screen is the position on the image in pixels
 * - z is the distance along the viewing axis
 * - p is the same point in the world, just carried along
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
to_screen :: proc(c: ^Camera, q, p: [3]f32) -> Vertex {
	/* the camera follows the Blender convention and looks along -Z */
	z := -q.z
	sx := c.cx + c.f*q.x/z
	/* we are counting y as growing downward from the top,
	 * hence the minus sign */
	sy := c.cy - c.f*q.y/z
	return {screen = {sx, sy}, z = z, world = p}
}

/* ------------------ CLIP --------------- */
/* clip discards the part of the triangle that is at less
 * than the distance NEAR from the plane of the camera.
 * The reason we need clip is that to_screen() divides by the distance z.
 * If z < 0, we would have a mirrored version. And if z approaches 0, it gets
 * to infinity. So in order to avoid these issues, we cut the triangles, keeping
 * only the part at least NEAR from the plane.
 *
 * The algorithm is the Sutherland-Hodgman polygon clipping, on a single plane.
 * We walk along the three edges of the triangle. When moving from
 * vertex A to vertex B, we do the following:
 * - if A is in front of the plane, we keep it
 * - if we cross the orthogonal plane at distance NEAR, we add a crossing point.
 * We have three cases:
 * - all vertices behind: it can be discarded
 * - two vertices behind: just a smaller triangle made of the two crossing
 *   points and the remaining vertex
 * - one vertex behind: we have two vertices and two crossing points,
 *   that we can split in two triangles.
 *
 * clip takes as an argument the three vertices of the triangle,
 * in camera space (q) and in the world (p)
 * and returns the output out and the number of vertices n,
 * the latter being either 0, 3 or 4. */
clip :: proc(q, p: [3][3]f32) -> (out_q, out_p: [4][3]f32, n: int) {
	for i in 0..<3 {
		a := q[i]
		b := q[(i+1) % 3]
		pa := p[i]
		pb := p[(i+1) % 3]
		da := -a.z - NEAR
		db := -b.z - NEAR

		if da >= 0 {
			out_q[n] = a
			out_p[n] = pa
			n += 1
		}
		if (da >= 0) != (db >= 0) {
			s := da / (da - db)
			out_q[n] = a + s*(b - a)
			out_p[n] = pa + s*(pb - pa)
			n += 1
		}
	}
	return
}

/* ------------------- MAIN -------------- */

main :: proc() {

	if len(os.args) < 2 {
		fmt.eprintln("usage: eevee-reproject FOLDER")
		os.exit(1)
	}
	dir := strings.trim_right(os.args[1], "/")

	cam, ok_camera := load_camera(fmt.tprintf("%s/camera.bin", dir))
	if !ok_camera do os.exit(1)

	tris, ok_geometry := load_geometry(fmt.tprintf("%s/geometry.bin", dir))
	if !ok_geometry do os.exit(1)
	defer delete(tris)

	view, ok_view := load_view(fmt.tprintf("%s/view.bin", dir))
	if !ok_view do os.exit(1)
	defer delete(view.colors)

	/* probe_0, probe_1, ... until the first one missing */
	probes: [dynamic]Probe
	defer {
		for p in probes do delete(p.data)
		delete(probes)
	}
	for k := 0; ; k += 1 {
		path := fmt.tprintf("%s/probe_%d.bin", dir, k)
		if !os.exists(path) do break
		probe, ok := load_probe(path)
		if !ok do os.exit(1)
		append(&probes, probe)
	}

	w, h := cam.w, cam.h

	img := make([]f32, w * h * 3)
	defer delete(img)

	depth := make([]f32, w * h)
	defer delete(depth)

	world := make([]f32, w * h * 3)
	defer delete(world)

	missing := make([]bool, w * h)
	defer delete(missing)

	normals := make([]f32, w * h * 3)
	defer delete(normals)

	for i in 0..<len(depth) do depth[i] = math.INF_F32

	/* background color, let's just use a dark gray */
	for i in 0..<len(img) do img[i] = 0.1

	for t in tris {
		q := [3][3]f32{
			to_camera(&cam, t[0]),
			to_camera(&cam, t[1]),
			to_camera(&cam, t[2]),
		}
		out_q, out_p, n := clip(q, t)
		for k in 1..<n-1 {
			rasterize_triangle(world, normals, w, h,
				to_screen(&cam, out_q[0], out_p[0]),
				to_screen(&cam, out_q[k], out_p[k]),
				to_screen(&cam, out_q[k+1], out_p[k+1]),
				depth)
		}
	}
	shade(img, world, normals, depth, missing, probes[:])

	/* how many pixels have geometry, and how many of them no probe saw */
	n_pixels, n_missing := 0, 0
	for j in 0..<len(depth) {
		if depth[j] == math.INF_F32 do continue
		n_pixels += 1
		if missing[j] do n_missing += 1
	}
	fmt.printf("not found: %d of %d pixels (%.1f%%)\n",
		n_missing, n_pixels, 100 * f32(n_missing) / f32(max(n_pixels, 1)))
	if !save_ppm(fmt.tprintf("%s.ppm", filepath.base(dir)), img, w, h, &view) do os.exit(1)
}

