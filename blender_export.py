"""blender_export.py: the bridge between Blender and eevee-reproject.

	blender -b FILE.blend --python blender_export.py -- SCENE OUT_FOLDER

It writes, in OUT_FOLDER, the files main.odin reads:
- camera.bin: the scene's active camera (see camera_bytes)
- geometry.bin: the triangles the scene renders (see write_geometry)
- probe_0.bin, probe_1.bin, ...: one probe for each camera in the
  "Probes" collection, in name order (see write_probe)
and two images to compare with:
- eevee.png: EEVEE's image before the compositor, that is the light
  eevee-reproject rebuilds
- eevee_final.png: the final image, with the scene's look

Blender only renders and translates here: it adds nothing to the image,
every choice is in the .blend file or in main.odin.

A game can import this file and call the functions itself, after putting
the scene in the state it wants. Blender computes positions, modifiers and
instances only for the active scene, so the scene must be active first:

	bpy.context.window.scene = scene
	bpy.context.view_layer.update()
"""
import os
import struct
import sys

import bpy
import numpy as np


def camera_bytes(scene, camera):
	"""The 84 bytes of a camera, as main.odin reads them:

	  w, h           2 u32   render size in pixels
	  matrix_world  16 f32   by rows: m[r*4+c]
	  f, cx, cy      3 f32   focal length and image center, in pixels

	Blender gives the focal length in millimeters, on a sensor that is
	laid along one side of the image (the longest, unless told otherwise):

	  +-------- w pixels ---------+
	  |<----- sensor_width mm --->|
	  |                           |
	  +---------------------------+

	so one millimeter is side / sensor pixels, and f in pixels follows. """
	r, d = scene.render, camera.data
	w = r.resolution_x * r.resolution_percentage // 100
	h = r.resolution_y * r.resolution_percentage // 100

	if d.sensor_fit == "AUTO":
		side = max(w, h)
	else:
		side = w if d.sensor_fit == "HORIZONTAL" else h
	sensor = d.sensor_height if d.sensor_fit == "VERTICAL" else d.sensor_width
	f = d.lens / sensor * side

	# the shift moves the image center; y is up in Blender, down in pixels
	cx = w / 2 + d.shift_x * side
	cy = h / 2 - d.shift_y * side

	m = np.array(camera.matrix_world, np.float32)
	return struct.pack("<II", w, h) + m.tobytes() + struct.pack("<fff", f, cx, cy)


def write_geometry(path, scene):
	"""geometry.bin: "ERPG", n (u32), then n triangles of 9 f32, the three
	vertices in world space (in meters).

	They must be the scene the probes rendered. Make it active first. """

	# The objects the scene renders. An object can be hidden by itself, or by
	# any collection above it, excluded from the view layer or hidden in render:
	# we walk the collections from the top to find them all.
	hidden = set()

	def walk(lc, hide):
		hide = hide or lc.exclude or lc.collection.hide_render
		if hide:
			hidden.update(o.name for o in lc.collection.all_objects)
		for child in lc.children:
			walk(child, hide)

	walk(scene.view_layers[0].layer_collection, False)
	shown = {o.name for o in scene.objects
		if not o.hide_render and o.visible_camera and o.name not in hidden}

	parts = []
	for inst in bpy.context.evaluated_depsgraph_get().object_instances:
		ob = inst.object
		if ob.type != "MESH":
			continue
		# an instance is shown if the object that makes it is
		owner = inst.parent if inst.is_instance and inst.parent else ob
		if owner.original.name not in shown:
			continue

		me = ob.data
		me.calc_loop_triangles()
		n = len(me.loop_triangles)
		if n == 0:
			continue

		# vertices to world space, in f64: we reduce to f32 only to save
		co = np.empty(len(me.vertices) * 3, np.float64)
		me.vertices.foreach_get("co", co)
		m = np.array(inst.matrix_world, np.float64)
		co = co.reshape(-1, 3) @ m[:3, :3].T + m[:3, 3]

		# three vertex indices per triangle, then their positions
		idx = np.empty(n * 3, np.int32)
		me.loop_triangles.foreach_get("vertices", idx)
		parts.append(co[idx].reshape(n, 9))

	tris = np.concatenate(parts).astype("<f4")
	with open(path, "wb") as out:
		out.write(b"ERPG" + struct.pack("<I", len(tris)) + tris.tobytes())


def write_camera(path, scene, camera):
	"""camera.bin: the 84 bytes of camera_bytes."""
	with open(path, "wb") as out:
		out.write(camera_bytes(scene, camera))


# The render passes a probe needs. EEVEE's "Diffuse Direct" and "Glossy
# Direct" already hold all the light, direct and indirect.
PASSES = ("diffuse_direct", "diffuse_color", "glossy_direct", "glossy_color",
	"emit", "environment", "position")


def render(scene, camera, path, passes=False, look=False):
	"""Renders scene from camera into path: a multilayer EXR with every pass
	the probes need if passes, else a PNG. The compositor (the scene's look)
	runs only if look. The scene is left as it was found. """
	r, vl = scene.render, scene.view_layers[0]
	im = r.image_settings

	# what we change, as (object, attribute, value)
	changes = [(scene, "camera", camera), (r, "filepath", path),
		(r, "use_compositing", look)]
	if passes:
		changes += [(vl, "use_pass_" + p, True) for p in PASSES]
		changes += [(vl.eevee, "use_pass_volume_direct", True),
			(im, "media_type", "MULTI_LAYER_IMAGE"),
			(im, "file_format", "OPEN_EXR_MULTILAYER"),
			(im, "color_depth", "32"), (im, "exr_codec", "ZIP")]
	else:
		changes += [(im, "media_type", "IMAGE"), (im, "file_format", "PNG"),
			(im, "color_depth", "8"), (im, "color_mode", "RGB")]

	# Save the old values, set the new ones, and put the old ones back even
	# if the render fails: the game keeps using the scene. Both go in the
	# same order, because each format allows only its own depths: the file
	# format must be right before the color depth is set.
	old = [(o, a, getattr(o, a)) for o, a, _ in changes]
	try:
		for o, a, v in changes:
			setattr(o, a, v)
		with bpy.context.temp_override(scene=scene):
			bpy.ops.render.render(write_still=True, scene=scene.name)
	finally:
		for o, a, v in old:
			setattr(o, a, v)


def write_probe(path, scene, camera):
	"""probe_K.bin: "ERPP", the camera (84 bytes), then 7 planes of w*h*3
	f32, rows from the top, in the order of main.odin's Plane enum.

	Blender writes the passes into a multilayer EXR: we read it back, keep
	the planes we need, and throw it away. """
	import OpenImageIO as oiio

	exr = path + ".exr"
	render(scene, camera, exr, passes=True)

	# an EXR holds its layers as subimages, with channels like
	# "ViewLayer.Diffuse Direct.R": we collect them all by name
	inp = oiio.ImageInput.open(exr)
	ch, sub = {}, 0
	while inp.seek_subimage(sub, 0):
		spec = inp.spec()
		px = np.asarray(inp.read_image(sub, 0, 0, spec.nchannels, "float"))
		for k, name in enumerate(spec.channelnames):
			ch[name] = px[..., k]
		sub += 1
	inp.close()
	os.remove(exr)

	def plane(name, axes="RGB"):
		return np.stack([ch[f"ViewLayer.{name}.{a}"] for a in axes], axis=-1)

	planes = (
		plane("Position", "XYZ"),
		plane("Diffuse Direct"),
		plane("Diffuse Color"),
		plane("Glossy Direct"),      # EEVEE calls it specular
		plane("Glossy Color"),
		plane("Emission") + plane("Environment"),
		plane("Volume Direct"),
	)
	with open(path, "wb") as out:
		out.write(b"ERPP" + camera_bytes(scene, camera))
		for p in planes:
			out.write(np.ascontiguousarray(p, "<f4").tobytes())


def write_reference(path, scene, camera, look=False):
	"""What EEVEE renders from camera, as a PNG with the scene's view
	transform. Without look it stops before the compositor: it is the light
	eevee-reproject rebuilds. With look it is the final image. """
	render(scene, camera, path, look=look)


if __name__ == "__main__":
	usage = "usage: blender -b FILE.blend --python blender_export.py -- SCENE OUT_FOLDER"
	if "--" not in sys.argv:
		sys.exit(usage)
	args = sys.argv[sys.argv.index("--") + 1:]
	if len(args) != 2:
		sys.exit(usage)

	name, folder = args
	if name not in bpy.data.scenes:
		sys.exit(f"no scene {name}, the scenes are: {', '.join(bpy.data.scenes.keys())}")
	scene = bpy.data.scenes[name]
	if scene.camera is None:
		sys.exit(f"scene {name} has no active camera")
	if "Probes" not in bpy.data.collections:
		sys.exit('no "Probes" collection: put the probe cameras in one')
	probes = sorted((o for o in bpy.data.collections["Probes"].all_objects
		if o.type == "CAMERA"), key=lambda o: o.name)
	if not probes:
		sys.exit('the "Probes" collection has no cameras')

	bpy.context.window.scene = scene
	bpy.context.view_layer.update()

	os.makedirs(folder, exist_ok=True)
	write_camera(os.path.join(folder, "camera.bin"), scene, scene.camera)
	write_geometry(os.path.join(folder, "geometry.bin"), scene)
	for k, probe in enumerate(probes):
		write_probe(os.path.join(folder, f"probe_{k}.bin"), scene, probe)
	write_reference(os.path.join(folder, "eevee.png"), scene, scene.camera)
	write_reference(os.path.join(folder, "eevee_final.png"), scene, scene.camera, look=True)
	print(f"{folder}: camera, geometry, {len(probes)} probes, 2 references")
