options gen2 = false
// These two let collect() below reclaim memory the script no longer uses.
options persistent_heap
options gc

require daslib/json
require daslib/json_boost
require daslib/math
require daslib/math_boost
require daslib/safe_addr
require sight
require view3d
require isometric
require webgpu_compute
require webgpu

// Tests of rays against the walls of a map, a cover test and a path tracer for the map's light,
// where every test of a ray against the walls runs on the graphics card through WebGPU, in
// compute shaders (webgpu_compute.das, where the shaders are).
//
// The map has height. A wall stands upright on its line on the map, from its bottom to its top,
// and stops what meets it in between; a wall that names neither is as high and as deep as the
// map goes. Besides walls there are flat surfaces: floors, ceilings and roofs, each lying level
// at one height over an area of the map (see readScene). x and y are places on the map, z is the
// height, all three in map units.
//
// How the work is split:
//  - The tree is flattened into a list of entries, one per object of every cell, in the order
//    the tree is walked: a cell's own objects, then each of its child cells. The list goes to
//    the graphics card as numbers (see entryData).
//  - test has one ray: a shader runs once per entry and writes whether the ray crosses its box
//    and its wall. test_cover has many: a shader runs once per direction and writes what the
//    rays of that direction meet.
//  - A WebGPU program cannot wait for what it worked out. So such a function is in two halves:
//    the first has the result written into a texture the caller names and returns, the caller
//    reads the pixels (off a canvas, which waits), and the second makes the answer of them.
//    Everything that is not a ray-against-walls test stays in this script: reading the tree,
//    choosing the rays, and putting the results together.
//
// Besides these there is what needs no graphics card, each in a file of its own, with the
// functions a caller reaches them by at the end of this file: single lines of sight through
// the map and what is seen in mirrors (sight.das), the scene in perspective (view3d.das) and
// the outlines of the scene looked at from the side (isometric.das).
//
// A wall may say how it acts on what meets it (see wallOf). test_cover counts the walls and the
// surfaces that stop movement only, and trace_lights follows what each wall does to light and
// how each of its faces throws it back. test works on every wall of the tree, whatever it says,
// and on no surface.
//
// The library cannot make a WebGPU device itself, so the caller does it: before the first call,
// JavaScript asks the browser for a device and hands it over (see use_device and
// test_local_gpu_api.js). Without one every function that needs the graphics card fails.

// Rays are laid out in rows of this many.
let BATCH_WIDTH = 1024

// The bottom of a wall that names none is this far down, its top this far up.
let BIG = 1000000000.0

// test_cover sends this many rays up and down in one direction at most: one bit each of what
// comes back.
let MOST_HEIGHTS = 24

// How many float4 tell of a wall, of a light source and of a triangle of a flat surface.
let WALL_PIXELS = 4
let LIGHT_PIXELS = 4
let FLAT_PIXELS = 2

// Foundry's CONST.EDGE_SENSE_TYPES, which CONST.WALL_MOVEMENT_TYPES takes its two values from.
let SENSE_NONE = 0
let SENSE_NORMAL = 20

// What a flat surface can stop, for flatsOf.
let STOPS_LIGHT = 1
let STOPS_MOVE = 2

// The picture of the light that was drawn last: how many pixels it is, and the rectangle of
// the map it covers (x, y, width, height).
var pictureWidth = 0
var pictureHeight = 0
var pictureArea: float4

// Where the light of that picture counts as lit (see read_lit): per pixel, top row first, 0
// not lit, 1 as dim light, 2 as bright light; and what the picture covered when it was read.
var litLevels: array<uint8>
var litWidth = 0
var litHeight = 0
var litArea: float4

// What the functions at the end of this file hand back as a list of numbers (see the results).
var resultDoubles: array<double>

// The scene asked about last (see keep).
var kept: Scene
var keptText: string
var keptReady = false
// how many times a scene was read from its text
var parsed = 0

// What a call that is answered in two halves keeps from the first for the second (see coverBegin
// and test).
var heldEntries: array<Entry>
var heldFlats: array<float4>
var heldCovers: array<Cover>
var heldDirections: array<float4>
var resultFloats: array<float>
var resultInts: array<int>

// Frees what the previous call left behind, strings included: the JSON keys and text it parsed
// and the result it returned. The caller runs it before each call, after it has copied the
// previous result. It is a function of its own because the compiler does not allow a
// collection inside a function that holds a string argument.
[export]
def collect
	unsafe
		heap_collect(true, false)

// Takes the WebGPU device to work with. Everything that needs the graphics card works after this.
[export]
def use_device(var device: WGPUDevice)
	cmpUse(device)

// The objects whose bounding box the ray from ta to tb crosses, then those of them whose wall
// it crosses as well: two JSON arrays, one after the other. The box of a wall stands from the
// wall's bottom to its top, and so does the wall.
//
// test is in two halves. This is the first: it has what the ray crosses written into `into`,
// one pixel per entry, BATCH_WIDTH a row, and returns how many rows that takes; the caller
// reads them and hands them to test_end. `into` has `room` rows: where the answer takes more,
// nothing is written, and the caller comes again with a texture that has them.
[export]
def test(var treeS:string; var ta:float3; var tb:float3; var into:WGPUTexture; room:int) : int
	keep(treeS)
	var scene & = kept
	delete heldEntries
	flatten(scene.tree, heldEntries, false)
	var inscope data <- entryData(heldEntries)
	cmpEntries(data)
	return cmpOne(ta, tb - ta, length(heldEntries), into, room)

// test, second half: the answer, from the pixels test had written, four bytes each, top row first.
[export]
def test_end(pixels: uint8?) : string
	var inscope hits: array<int>
	resize(hits, length(heldEntries))
	for i in range(length(hits))
		unsafe
			hits[i] = int(pixels[i * 4 + 1]) > 127 ? 2 : (int(pixels[i * 4]) > 127 ? 1 : 0)
	return hitsJson(heldEntries, hits)

// How much the picture of the light gives the graphics card to do in one piece: pixels times
// paths times bounces (see stripRows). For trying out; what it starts as is what is meant.
[export]
def strip_work(work: float)
	stripWork = max(work, 1.0)

// How many times a scene was read from its text since the library was loaded.
[export]
def scenes_read : int
	return parsed

// test's answer: the objects of the entries the ray crosses the box of (hit 1 or 2), then those
// whose wall it crosses as well (hit 2).
def hitsJson(entries: array<Entry>; hits: array<int>) : string
	var inscope o: array<Zobjects>
	var inscope w: array<Zobjects>
	for i, hit in entries, hits
		if hit >= 1
			push_clone(o, i.obj)
		if hit == 2
			push_clone(w, i.obj)
	return sprint_json(o, false) + sprint_json(w, false)

// Has a picture of the light of `count` light sources written into `into`, a texture of width
// by height pixels, over the root cell of the tree. The picture shows the light on the floor of the map. The ground lies
// level at the height `floor`; where a flat surface that stops movement lies over a place, at
// the height of the ground or above it and below `ceiling`, the highest such surface is the
// floor there (see LIGHT of webgpu_compute.das). `lights` points at the first of count * LIGHT_PIXELS float4 that lie
// one after the other in memory, four per source, as sourcesOf reads them. Each wall
// acts on the light the way it says, between its bottom and its top (see wallOf and
// LIGHT of webgpu_compute.das); walls that do nothing to light are left out. The flat surfaces that stop light
// stop it. Light that walls and surfaces throw back is followed for up to `bounces` of them
// along `samples` paths per pixel, and the noise that leaves is smoothed out in `smoothing`
// runs (0 to MOST_SMOOTHING; 0 leaves it as it is). A wall without a top throws light back up
// to `wallHeight` map units above the floor (or above its own bottom, where that is higher);
// with 0 it does so as high as it is lit. The light that comes straight from the sources is
// taken at `fine` by `fine` places of each pixel, which smooths its edges (1 to MOST_FINE; see
// SHOW of webgpu_compute.das). Returns how many sources, walls and triangles of surfaces took part. It returns
// before the picture is there: reading the texture waits for it. With no width or height, or no
// texture, nothing is drawn, and the numbers are returned all the same.
[export]
def trace_lights(var treeS:string; lights:float4?; count:int; width:int; height:int; samples:int; bounces:int; smoothing:int; wallHeight:float; fine:int; floor:float; ceiling:float; var into:WGPUTexture) : string
	keep(treeS)
	var scene & = kept
	var inscope entries: array<Entry>
	flatten(scene.tree, entries, false)
	var inscope walls <- wallsOf(entries, true, floor, wallHeight)
	var inscope flats <- flatsOf(scene.flats, STOPS_LIGHT)
	var inscope floors <- floorsOf(scene.flats, floor, ceiling)
	var inscope sources <- sourcesOf(lights, count)
	let sourceCount = length(sources) / LIGHT_PIXELS
	let wallCount = length(walls) / WALL_PIXELS
	let flatCount = length(flats) / FLAT_PIXELS
	if width > 0 && height > 0 && into != null
		let area = scene.tree.bounds
		pictureWidth = width
		pictureHeight = height
		pictureArea = float4(area.min.x, area.min.y, area.max.x - area.min.x, area.max.y - area.min.y)
		cmpPicture(float4(area.min.x, area.min.y, area.max.x, area.max.y), walls, wallCount, sources, sourceCount, flats, floors, width, height, samples, bounces, smoothing, fine, floor, into)
	return sprint_json(Traced(lights = sourceCount, walls = wallCount, surfaces = flatCount), false)

// The light sources as the path tracer takes them (see LIGHT of webgpu_compute.das), from the way a caller
// says them: `lights` points at the first of count * LIGHT_PIXELS float4, four per source.
//  - x, y, how far its light reaches, and how far its bright light does, in map units;
//  - its color (red, green, blue, 0 to 1), and 1 when walls and surfaces act on it;
//  - the width of its cone in degrees (360: all round), where the cone points, in degrees
//    clockwise from straight down, how soft its edges are (0 to 1), and how much of its color
//    its light has (0 to 1; the rest of it is white);
//  - the size of the source itself, how bright its dim light looks next to its bright light
//    (0 to 1), 1 for a source of which only the light that is thrown back is wanted, and its
//    height.
// A source whose light reaches nowhere takes no part.
def sourcesOf(lights: float4?; count: int) : array<float4>
	var sources: array<float4>
	for i in range(max(count, 0))
		var spot: float4
		var tint: float4
		var cone: float4
		var more: float4
		unsafe
			spot = lights[i * LIGHT_PIXELS]
			tint = lights[i * LIGHT_PIXELS + 1]
			cone = lights[i * LIGHT_PIXELS + 2]
			more = lights[i * LIGHT_PIXELS + 3]
		if !(spot.z > 0.0)
			continue
		let strength = clamp(cone.w, 0.0, 1.0)
		let middle = (cone.y + 90.0) * PI / 180.0
		// the same curve Foundry puts the setting through before its shaders get it
		let soft = (cos(PI * pow(clamp(cone.z, 0.0, 1.0), 1.5)) - 1.0) / -2.0
		push(sources, float4(spot.x, spot.y, spot.z, min(abs(spot.w), spot.z)))
		push(sources, float4(1.0 + (tint.x - 1.0) * strength, 1.0 + (tint.y - 1.0) * strength, 1.0 + (tint.z - 1.0) * strength, tint.w))
		push(sources, cone.x >= 360.0 ? float4(0.0, 0.0, -2.0, soft) : float4(cos(middle), sin(middle), cos(cone.x * PI / 360.0), soft))
		// a pixel holds light to the power of 1 / GAMMA, and so does how bright dim light looks
		push(sources, float4(more.x, pow(clamp(more.y, 0.0, 1.0), 2.2), more.z, more.w))
	return <- sources

// How much of each of several round targets the walls hide from a round source. source is the
// centre of the source, at the height it looks from; targets points at the first of `count`
// targets that lie one after the other in memory, five numbers each: the centre of the target
// on the map (x, y), its bottom, its top and its diameter; ds is the diameter of the source,
// all in map units. Returns one result per target, in the order of the targets. With `keep`
// other than 0 the results are also what the view in perspective shows as the cover test from
// then on (see view3d.das).
//
// A target is an upright cylinder, and what is hidden of it is a share of what a point of the
// source sees of it: of the cone of all lines of sight from the point to the target.
//
// Only walls and flat surfaces that stop movement hide anything, a wall between its bottom and
// its top, and a one-way wall hides only what is looked at from the side it acts from (see
// wallOf).
//
// For each target, the source is looked from at n points, spread evenly along its diameter
// that lies across the line from source to target: the first point is one end of that
// diameter, the n-th the other (n = 1 looks from the first end only). From each point the
// target fills a cone of lines of sight. On the map, the cone lies between the two directions
// that just touch the target's circle, and it is swept in directions at most 0.05 degrees
// apart. In each direction the target is seen from a lowest to a highest line of sight (see
// seenBetween): from its bottom to its top, and over the top onto its far edge where the point
// looks down on it. Between those two, m rays are spread evenly by angle (m is 1 to
// MOST_HEIGHTS). A ray runs from the point until it reaches the target, and a ray that a wall
// or a surface stops before that counts as blocked. Each ray stands for a part of the cone, as
// much of what the point sees as lies round it, and the share of the cone the blocked rays
// stand for is how much of the target that point cannot see. A target's own figure is the
// smallest share among its points.
//
// The directions of every point of every target go to the graphics card in one batch.
//
// test_cover is in two halves. This is the first: it has what every direction meets written
// into `into`, one pixel each, BATCH_WIDTH a row, and returns how many rows that takes; the
// caller reads them and hands them to test_cover_end. `into` has `room` rows: where the answer
// takes more, nothing is written, and the caller comes again with a texture that has them.
[export]
def test_cover(var treeS:string; var source:float3; targets:float?; count:int; ds:float; n:int; m:int; var into:WGPUTexture; room:int) : int
	coverBegin(treeS, source, targets, count, ds, n, m)
	var inscope data <- entryData(heldEntries)
	cmpEntries(data)
	let flatCount = cmpFlats(heldFlats)
	return cmpCover(heldDirections, length(heldEntries), flatCount, into, room)

// test_cover, second half: the answer, from the pixels test_cover had written, four bytes each,
// top row first. With `keep` the results are kept for the view in perspective to show.
[export]
def test_cover_end(pixels: uint8?; keep: int) : string
	var inscope masks: array<int>
	resize(masks, length(heldDirections) / 2)
	for i in range(length(masks))
		unsafe
			masks[i] = int(pixels[i * 4]) + int(pixels[i * 4 + 1]) * 256 + int(pixels[i * 4 + 2]) * 65536
	return coverEnd(masks, keep)

// The first half of test_cover, before anything is drawn: the entries that can hide something
// (heldEntries), the flat surfaces that can (heldFlats), and per target what coverOf prepares
// (heldCovers), with the directions to test (heldDirections).
def coverBegin(var treeS: string; source: float3; targets: float?; count: int; ds: float; n, m: int)
	keep(treeS)
	var scene & = kept
	delete heldEntries
	flatten(scene.tree, heldEntries, true)
	delete heldFlats
	heldFlats <- flatsOf(scene.flats, STOPS_MOVE)
	delete heldCovers
	delete heldDirections
	for i in range(count)
		var target: float4
		var da = 0.0
		unsafe
			target = float4(targets[i * 5], targets[i * 5 + 1], targets[i * 5 + 2], targets[i * 5 + 3])
			da = targets[i * 5 + 4]
		var cover <- coverOf(source, target, ds, da, n, m, heldDirections)
		emplace(heldCovers, cover)

// The second half of test_cover: the answer, from what each direction of heldDirections met
// (one bit per height, set where the ray was stopped).
def coverEnd(masks: array<int>; keep: int) : string
	// the directions were queued point after point, and the answers come back in that order
	var next = 0
	for cover in heldCovers
		var least = 1.0
		for point, place in cover.points, count()
			// what the rays of the point stand for together, and what the blocked ones do
			var whole = 0.0lf
			var hidden = 0.0lf
			for k in range(point.rays / cover.heights)
				let mask = masks[next] & ((1 << cover.heights) - 1)
				let stopped = bitsOf(mask, cover.heights)
				let end = float3(heldDirections[next * 2].x + heldDirections[next * 2 + 1].x, heldDirections[next * 2].y + heldDirections[next * 2 + 1].y, cover.target.z)
				// A ray stands for the part of the cone round it: as wide as the directions are apart,
				// which is the same for all, as high as the rays of its direction are apart, and less
				// the steeper it runs, as directions lie closer together towards straight up or down.
				let low = heldDirections[next * 2].w
				let high = heldDirections[next * 2 + 1].z
				let part = max(high - low, 0.000001) / float(cover.heights)
				var all = 0.0
				var gone = 0.0
				for j in range(cover.heights)
					let weight = cos(low + (high - low) * (float(j) + 0.5) / float(cover.heights)) * part
					all += weight
					if ((mask >> j) & 1) != 0
						gone += weight
				next ++
				point.blocked += stopped
				whole += double(all)
				hidden += double(gone)
				let share = all > 0.0 ? gone / all : 0.0
				// neighbouring directions in which the same rays are blocked are kept as one run
				let last = length(point.runs) - 1
				if last >= 0 && point.runs[last].mask == mask
					point.runs[last].to = end
				else
					push(point.runs, CoverRun(blocked = stopped == cover.heights, share = share, mask = mask, from = end, to = end))
			if whole > 0.0lf
				point.obstructed = float(hidden / whole)
			// the point with the best view; of two that see as much, the first
			if place == 0 || point.obstructed < least
				cover.best = place
			least = place == 0 ? point.obstructed : min(least, point.obstructed)
		cover.obstructed = min(least, 1.0)
	if keep != 0
		clearCovers()
		for cover in heldCovers
			if empty(cover.points)
				continue
			addCover(cover.points[cover.best].at, cover.lineA, cover.lineB, float2(cover.target.x, cover.target.y), cover.radius, cover.target.z, cover.top, cover.heights)
			for run in cover.points[cover.best].runs
				addRun(float2(run.from.x, run.from.y), float2(run.to.x, run.to.y), run.mask)
	return sprint_json(heldCovers, false)

// How many of the lowest `count` bits of mask are set.
def bitsOf(mask: int; count: int) : int
	var set = 0
	for bit in range(count)
		if ((mask >> bit) & 1) != 0
			set ++
	return set

// test_cover's preparation for one target: the diameter of the source that lies across the
// line to it, the n points on that diameter, and each point's directions, which are added to
// `rays`.
def coverOf(source: float3; target: float4; ds: float; da: float; n: int; m: int; var rays: array<float4>) : Cover
	var cover: Cover
	cover.target = float3(target.x, target.y, target.z)
	cover.top = target.w
	cover.radius = da * 0.5
	cover.heights = clamp(m, 1, MOST_HEIGHTS)
	let toTarget = float2(target.x - source.x, target.y - source.y)
	let apart = length(toTarget)
	// with source and target in one place no direction is across; any will do
	let across = apart > 0.001 ? float3(-toTarget.y, toTarget.x, 0.0) / apart : float3(0.0, 1.0, 0.0)
	cover.lineA = source - across * (ds * 0.5)
	cover.lineB = source + across * (ds * 0.5)
	let count = max(n, 1)
	for i in range(count)
		let along = count > 1 ? float(i) / float(count - 1) : 0.0
		var point <- coverFrom(cover.lineA + (cover.lineB - cover.lineA) * along, target, da * 0.5, cover.heights, rays)
		emplace(cover.points, point)
	return <- cover

// coverOf's work for one point p of the source; radius is that of the target circle. The
// point's directions go to the end of `rays`, two float4 each, as COVER of webgpu_compute.das reads them, and
// point.rays says how many rays they stand for: `heights` per direction.
def coverFrom(p: float3; target: float4; radius: float; heights: int; var rays: array<float4>) : CoverPoint
	var point: CoverPoint
	point.at = p
	let toward = float2(target.x - p.x, target.y - p.y)
	let apart = length(toward)
	// from inside the target, or on its edge, no direction just touches it: nothing is swept
	if apart <= radius || apart < 0.001
		point.rayA = Ray(dir = float3(toward.x, toward.y, 0.0), origin = p)
		point.rayB = Ray(dir = float3(toward.x, toward.y, 0.0), origin = p)
		return <- point
	let middle = atan2(toward.y, toward.x)
	let half = asin(radius / apart)
	let touch = sqrt(apart * apart - radius * radius)
	point.rayA = Ray(dir = float3(cos(middle - half), sin(middle - half), 0.0) * touch, origin = p)
	point.rayB = Ray(dir = float3(cos(middle + half), sin(middle + half), 0.0) * touch, origin = p)
	// equal steps of at most 0.05 degrees, so that the first and the last direction are the touching ones
	let steps = max(int(ceil(2.0 * half / (0.05 * PI / 180.0))), 1)
	for k in range(steps + 1)
		let offset = 2.0 * half * float(k) / float(steps) - half
		// how far along this direction the target circle begins, and how far it goes on inside it
		let side = apart * sin(offset)
		let inside = sqrt(max(radius * radius - side * side, 0.0))
		let far = apart * cos(offset) - inside
		let seen = seenBetween(p.z, far, far + 2.0 * inside, target.z, target.w)
		push(rays, float4(p.x, p.y, p.z, seen.x))
		push(rays, float4(cos(middle + offset) * far, sin(middle + offset) * far, seen.y, float(heights)))
	point.rays = (steps + 1) * heights
	return <- point

// Between which two lines of sight an upright cylinder is seen in one direction on the map,
// each as the angle it runs up from level (down is below 0): x the lowest, y the highest. The
// look sets off at the height `eye`; in its direction the cylinder begins `near` away on the
// map and ends `away` away, and it stands from `bottom` to `top`. From the side it is seen
// from its bottom to its top, where it begins. From above its top is seen too, and the highest
// line of sight is the one to the far edge of the top; from below, the lowest is the one to
// the far edge of its bottom.
def seenBetween(eye, near, away, bottom, top: float) : float2
	let low = eye < bottom ? atan2(bottom - eye, away) : atan2(bottom - eye, near)
	let high = eye > top ? atan2(top - eye, away) : atan2(top - eye, near)
	return float2(low, high)

// The tree and the flat surfaces in treeS, in the form the rest of the script works on. treeS
// is a JSON object with the nodes of the tree in `nodes`, the place of the root among them in
// `root`, and the flat surfaces in `surfaces`, which may be left out. A surface lies level at
// the height `z`; `light` and `move` are 1 when it stops light and movement; `t` holds the
// triangles that make up its area, six numbers each: the x and y of three corners. A surface
// that stops movement can be a floor the picture of the light shows the light on (see
// LIGHT of webgpu_compute.das), unless it says `noFloor`: 1, as a surface does that is not part of what the
// picture shows.
def readScene(treeS: string) : Scene
	parsed ++
	var jError: string
	var Jtree = read_json(treeS,jError)
	var inscope Qtree <- from_JV(Jtree,type<Stree>)
	unsafe
		delete Jtree
	var scene: Scene
	scene.tree <- SnToZn(Qtree.nodes[Qtree.root], Qtree)
	for s in Qtree.surfaces
		for k in range(length(s.t) / 6)
			let a = float2(s.t[k * 6], s.t[k * 6 + 1])
			let b = float2(s.t[k * 6 + 2], s.t[k * 6 + 3])
			let c = float2(s.t[k * 6 + 4], s.t[k * 6 + 5])
			push(scene.flats, Flat(one = float4(a.x, a.y, b.x, b.y), two = float4(c.x, c.y, s.z, 0.0), light = s.light != 0, move = s.move != 0, floor = s.move != 0 && s.noFloor == 0))
	return <- scene

// Has `kept` be the scene of treeS. A caller asks about the same scene many times for each time
// the scene changes, so the text is read only when it is another than the one before; the text
// is kept to tell.
def keep(treeS: string)
	if keptReady && treeS == keptText
		return
	keptReady = false
	delete kept
	kept <- readScene(treeS)
	keptText = clone_string(treeS)
	keptReady = true

// Adds one entry per object of the cell and of the cells below it: a cell's own objects, then
// each of its child cells. With moveOnly, objects whose wall lets movement through are left out.
def flatten(node: Znode; var entries: array<Entry>; moveOnly: bool)
	for i in node.objects
		if !moveOnly || i.move != SENSE_NONE
			push(entries, Entry(cell = node.bounds, obj = i))
	for i in node.nodes
		flatten(i, entries, moveOnly)

// Every wall of the entries once, however many cells store it, as the path tracer takes them:
// WALL_PIXELS float4 per wall (see LIGHT of webgpu_compute.das). With asTheySay, each wall acts on light the
// way it says and walls that do nothing to light are left out; without, every wall stops light
// and is neither metallic nor smooth. A wall without a top throws light back up to `rise` above
// `floor`, or above its own bottom where that is higher; with a rise of 0, as high as it goes.
def wallsOf(entries: array<Entry>; asTheySay: bool; floor: float; rise: float) : array<float4>
	var walls: array<float4>
	for i in entries
		if asTheySay && i.obj.light == SENSE_NONE
			continue
		let wall = float4(i.obj.t.origin.x, i.obj.t.origin.y, i.obj.t.dir.x, i.obj.t.dir.y)
		var known = false
		for k in range(length(walls) / WALL_PIXELS)
			if walls[k * WALL_PIXELS] == wall && walls[k * WALL_PIXELS + 3].x == i.obj.bottom && walls[k * WALL_PIXELS + 3].y == i.obj.top
				known = true
				break
		if !known
			let bright = i.obj.top < BIG * 0.5 ? i.obj.top : (rise > 0.0 ? max(i.obj.bottom, floor) + rise : BIG)
			push(walls, wall)
			push(walls, asTheySay ? float4(float(i.obj.light), float(i.obj.dir), i.obj.lightThreshold, 0.0) : float4(float(SENSE_NORMAL), 0.0, 0.0, 0.0))
			push(walls, asTheySay ? float4(i.obj.metallicLeft, i.obj.smoothnessLeft, i.obj.metallicRight, i.obj.smoothnessRight) : float4(0.0, 0.0, 0.0, 0.0))
			push(walls, float4(i.obj.bottom, i.obj.top, bright, 0.0))
	return <- walls

// The flat surfaces that stop one thing (STOPS_LIGHT or STOPS_MOVE), as the shaders take them:
// FLAT_PIXELS float4 per triangle (see hitsSurface).
def flatsOf(flats: array<Flat>; stops: int) : array<float4>
	var data: array<float4>
	for i in flats
		if stops == STOPS_LIGHT ? i.light : i.move
			push(data, i.one)
			push(data, i.two)
	return <- data

// The flat surfaces that are floors above the ground, as the shaders take them (FLAT_PIXELS
// float4 per triangle): those that can be a floor (see readScene) and lie above `ground` and
// below `ceiling`.
def floorsOf(flats: array<Flat>; ground: float; ceiling: float) : array<float4>
	var data: array<float4>
	for i in flats
		if i.floor && i.two.z > ground && i.two.z < ceiling
			push(data, i.one)
			push(data, i.two)
	return <- data

// The entries as numbers, four float4 each, as the shaders read them: the cell an entry is of
// (least x and y, greatest x and y), the object's box in the same form, its wall (origin x,
// origin y, direction x, direction y), and the wall's EDGE_DIRECTIONS value with its bottom and
// its top.
def entryData(entries: array<Entry>) : array<float4>
	var data: array<float4>
	for i in entries
		push(data, float4(i.cell.min.x, i.cell.min.y, i.cell.max.x, i.cell.max.y))
		push(data, float4(i.obj.r.min.x, i.obj.r.min.y, i.obj.r.max.x, i.obj.r.max.y))
		push(data, float4(i.obj.t.origin.x, i.obj.t.origin.y, i.obj.t.dir.x, i.obj.t.dir.y))
		push(data, float4(float(i.obj.dir), i.obj.bottom, i.obj.top, 0.0))
	return <- data

// --- the tree ------------------------------------------------------------------------------

def SnToZn(var Sn; var Tr: Stree)
	var obj: array<Zobjects>
	for i in Sn.objects
		push(obj, SoToZo(i))
	var mi: float3
	var ma: float3
	unsafe
		mi = float3(Sn.bounds["x"], Sn.bounds["y"], -BIG)
		ma = float3(Sn.bounds["x"] + Sn.bounds["width"], Sn.bounds["y"] + Sn.bounds["height"], BIG)
	var bou = AABB(min = mi, max = ma)
	var nod: array<Znode>
	for j in Sn.nodes
		// moved in, not cloned: a clone would leave the original behind with nothing to free it
		var child <- SnToZn(Tr.nodes[j], Tr)
		emplace(nod, child)
	var o <- Znode(objects <- obj, bounds <- bou, nodes <- nod)
	return <- o

def SoToZo(var So)
	var a: float3
	var b: float3
	var a1: float
	var a2: float
	var b1: float
	var b2: float
	unsafe
		a1 = float(So.t["a"]["x"])
		a2 = float(So.t["a"]["y"])
		b1 = float(So.t["b"]["x"])
		b2 = float(So.t["b"]["y"])
		a = float3(a1, a2, 0)
		b = float3(b1, b2, 0)
	var ot = Ray(dir = b-a, origin = a)
	var mi: float3
	var ma: float3
	unsafe
		mi = float3(So.r["x"], So.r["y"], 0.0)
		ma = float3(float(So.r["x"]) + max(float(So.r["width"]), 0.001), float(So.r["y"]) + max(float(So.r["height"]), 0.001), 0.0)
	var orr = AABB(min = mi, max = ma)
	var o <- Zobjects(t = ot, r = orr)
	wallOf(o, So.w)
	// the box of a wall stands as high as the wall
	o.r.min.z = o.bottom
	o.r.max.z = o.top
	return <- o

// Takes over how a wall acts from `w` of its object in the tree: what Foundry's Edge of the
// wall has as move, light and direction, and its threshold for light in map units (an open
// door has move and light 0 there), then how metallic and how smooth its left and its right
// face are, 0 to 1 each (see LIGHT of webgpu_compute.das for which face is which and BOUNCE of webgpu_compute.das for what
// they do), then its bottom and its top, as heights in map units. An object without `w`, or
// without one of these, is a wall that stops movement and light from both sides, is neither
// metallic nor smooth, and is as high and as deep as the map goes.
def wallOf(var wall: Zobjects; w: table<string; float>)
	wall.move = int(w?["move"] ?? float(SENSE_NORMAL))
	wall.light = int(w?["light"] ?? float(SENSE_NORMAL))
	wall.dir = int(w?["dir"] ?? 0.0)
	wall.lightThreshold = w?["lightThreshold"] ?? 0.0
	wall.metallicLeft = clamp(w?["metallicLeft"] ?? 0.0, 0.0, 1.0)
	wall.smoothnessLeft = clamp(w?["smoothnessLeft"] ?? 0.0, 0.0, 1.0)
	wall.metallicRight = clamp(w?["metallicRight"] ?? 0.0, 0.0, 1.0)
	wall.smoothnessRight = clamp(w?["smoothnessRight"] ?? 0.0, 0.0, 1.0)
	wall.bottom = clamp(w?["bottom"] ?? -BIG, -BIG, BIG)
	wall.top = clamp(w?["top"] ?? BIG, -BIG, BIG)

struct Sobjects
	n: int
	t: table<string, table<string; int >>
	r: table<string, int >
	w: table<string; float>

struct Snode
	objects: array<Sobjects>
	bounds: table<string; int >
	nodes: array<int >

// One flat surface as the JSON text has it (see readScene).
struct Ssurface
	z: float
	light: int
	move: int
	noFloor: int
	t: array<float>

struct Stree
	root: int
	nodes: array<Snode>
	surfaces: array<Ssurface>

// One triangle of a flat surface, as hitsSurface reads it, what the surface stops, and whether
// it can be a floor of the picture of the light.
struct Flat
	one: float4
	two: float4
	light: bool
	move: bool
	floor: bool

// What readScene makes of the JSON text: the tree of the walls, and every triangle of the flat
// surfaces.
struct Scene
	tree: Znode
	flats: array<Flat>

// One object of one cell: what a ray has to cross to count as hitting it there.
struct Entry
	cell: AABB
	obj: Zobjects

// A stretch of neighbouring directions of test_cover in which the same rays are blocked: `mask`
// has one bit per ray of a direction, the lowest ray first, set where that ray is stopped.
// `share` is how much of what the rays of its first direction stand for the blocked ones do,
// from nothing (0) to all (1; `blocked` is set when every ray is blocked). from and to are
// where its first and its last direction meet the target circle.
struct CoverRun
	blocked: bool
	share: float
	mask: int
	from: float3
	to: float3

// test_cover's result for one point of the source: the point, the two rays that just touch the
// target on the map, how many rays were sent between them, how many of those were stopped,
// that share, and the runs the directions fall into.
struct CoverPoint
	at: float3
	rayA: Ray
	rayB: Ray
	rays: int
	blocked: int
	obstructed: float
	runs: array<CoverRun>

// What test_cover returns for one target: its centre at its bottom, its top, its radius, how
// many rays were sent up and down in each direction, the ends of the source's diameter that
// lies across the line to it, the smallest share of the target any of the points cannot see,
// which of the points that is (counted from 0), and each point's result.
struct Cover
	target: float3
	top: float
	radius: float
	heights: int
	lineA: float3
	lineB: float3
	obstructed: float
	best: int
	points: array<CoverPoint>

// What trace_lights returns: how many light sources, walls and triangles of flat surfaces took
// part.
struct Traced
	lights: int
	walls: int
	surfaces: int

// One wall as one cell stores it: the wall, its bounding box, and how it acts (see wallOf).
struct Zobjects
	t: Ray
	r: AABB
	move: int
	light: int
	dir: int
	lightThreshold: float
	metallicLeft: float
	smoothnessLeft: float
	metallicRight: float
	smoothnessRight: float
	bottom: float
	top: float

struct Znode
	objects: array<Zobjects>
	bounds: AABB
	nodes: array<Znode>

// --- where the light counts as lit ---------------------------------------------------------

// Works out from the picture of the light trace_lights had drawn where its light counts as lit,
// and
// keeps that for lit_at. `dim` is how bright dim light looks next to bright light (0 to 1) and
// `share` the share of that from which a place counts as lit; a place counts as brightly lit
// from half way between how bright dim light looks and how bright bright light does. `image`
// points at four bytes per pixel of the picture, which are filled as a picture of the lit
// places, top row first: red and solid where a place is lit, nothing elsewhere. Returns how
// many pixels the picture has, 0 when there is none. `pixels` holds the picture, four bytes
// per pixel, top row first.
[export]
def read_lit(pixels: uint8?; dim: double; share: double; var image: uint8?) : int
	if pictureWidth <= 0 || pictureHeight <= 0
		return 0
	let data = pixels
	let width = pictureWidth
	let height = pictureHeight
	let least = max(1, int(floor(255.0lf * dim * share + 0.5lf)))
	let bright = int(floor(255.0lf * (dim + 1.0lf) / 2.0lf + 0.5lf))
	resize(litLevels, width * height)
	for y in range(height)
		var from = y * width * 4
		var to = y * width
		for x in range(width)
			var most = 0
			unsafe
				most = max(max(int(data[from]), int(data[from + 1])), int(data[from + 2]))
			let lit = most >= least
			litLevels[to] = uint8(most >= bright ? 2 : (lit ? 1 : 0))
			unsafe
				image[to * 4] = uint8(lit ? 255 : 0)
				image[to * 4 + 1] = uint8(0)
				image[to * 4 + 2] = uint8(0)
				image[to * 4 + 3] = uint8(lit ? 255 : 0)
			from += 4
			to ++
	litWidth = width
	litHeight = height
	litArea = pictureArea
	return width * height

// How bright the light read by read_lit makes a place of the map: 0 not lit, 1 as dim light, 2
// as bright light; 0 outside the picture, and -1 while nothing was read.
[export]
def lit_at(x: double; y: double) : int
	if litWidth <= 0 || litHeight <= 0
		return -1
	let px = int(floor((x - double(litArea.x)) / double(litArea.z) * double(litWidth)))
	let py = int(floor((y - double(litArea.y)) / double(litArea.w) * double(litHeight)))
	if px < 0 || py < 0 || px >= litWidth || py >= litHeight
		return 0
	return int(litLevels[py * litWidth + px])

// --- the results ---------------------------------------------------------------------------

// Where the numbers are that the function called last handed back as a list: valid until the
// next call.
[export]
def result_doubles : double?
	if empty(resultDoubles)
		push(resultDoubles, 0.0lf)
	unsafe
		return addr(resultDoubles[0])

[export]
def result_floats : float?
	if empty(resultFloats)
		push(resultFloats, 0.0)
	unsafe
		return addr(resultFloats[0])

[export]
def result_ints : int?
	if empty(resultInts)
		push(resultInts, 0)
	unsafe
		return addr(resultInts[0])

// --- lines of sight and mirrors (sight.das) ------------------------------------------------

// How many numbers a wall and a triangle of a flat surface are for set_sight.
let SIGHT_WALL = 13
let SIGHT_FLAT = 7

// Takes the walls and the flat surfaces that can be in the way of a line of sight. `wallData`
// holds SIGHT_WALL numbers per wall: its two ends (x and y each), what Foundry's Edge says of it
// for sight (its EDGE_SENSE_TYPES value, its EDGE_DIRECTIONS value and its threshold in map
// units), its bottom and its top (without end where it names none), and how metallic and how
// smooth its left face is, then its right face. `flatData` holds SIGHT_FLAT numbers per
// triangle of a surface that stops sight: its height, and the x and y of three corners. The
// four sides of the rectangle (x, y, width, height) end every line of sight as walls do.
// Returns 1 when nothing has a height: every line of sight is then as on a flat map.
[export]
def set_sight(wallData: double?; wallCount: int; flatData: double?; flatCount: int; x: double; y: double; width: double; height: double) : int
	clearSight()
	for i in range(wallCount)
		let at = i * SIGHT_WALL
		unsafe
			addWall(wallData[at], wallData[at + 1], wallData[at + 2], wallData[at + 3], int(wallData[at + 4]), int(wallData[at + 5]), wallData[at + 6],
				wallData[at + 7], wallData[at + 8], wallData[at + 9], wallData[at + 10], wallData[at + 11], wallData[at + 12])
	if width > 0.0lf && height > 0.0lf
		// without end, down and up
		let none = 1000000000000000000000000000000.0lf * 1000000000000000000000000000000.0lf
		let cornerX = [[double x; x + width; x + width; x]]
		let cornerY = [[double y; y; y + height; y + height]]
		for side in range(4)
			addWall(cornerX[side], cornerY[side], cornerX[(side + 1) % 4], cornerY[(side + 1) % 4], SENSE_NORMAL, 0, 0.0lf, -none, none, 0.0lf, 0.0lf, 0.0lf, 0.0lf)
	for i in range(flatCount)
		let at = i * SIGHT_FLAT
		unsafe
			addFlat(flatData[at], flatData[at + 1], flatData[at + 2], flatData[at + 3], flatData[at + 4], flatData[at + 5], flatData[at + 6])
	return isFlat() ? 1 : 0

// 1 when sight gets from one place to one of some others: straight, with `chain` 0, or by way
// of up to `chain` mirrors in a row. `places` holds x, y and height of each place looked at.
[export]
def sight_clear(fx: double; fy: double; fz: double; places: double?; count: int; chain: int) : int
	for i in range(count)
		var x = 0.0lf
		var y = 0.0lf
		var z = 0.0lf
		unsafe
			x = places[i * 3]
			y = places[i * 3 + 1]
			z = places[i * 3 + 2]
		if chain > 0 ? byMirrors(fx, fy, fz, x, y, z, chain) : !stopped(fx, fy, fz, x, y, z, -1, -1)
			return 1
	return 0

// The mirrors that stand at a height, as the places of their walls in what set_sight was
// given: how many, and the places themselves as the result (see result_ints).
[export]
def sight_mirrors(eye: double) : int
	mirrorsAt(eye, resultInts)
	return length(resultInts)

// The places a mirror is looked at for being seen from a place (see mirrorProbes of sight.das),
// x and y in turn, as the result (see result_doubles). Returns how many places there are.
[export]
def mirror_probes(ox: double; oy: double; mirror: int) : int
	mirrorProbes(ox, oy, mirror, resultDoubles)
	return length(resultDoubles) / 2

// The views a place has in a mirror (see mirrorViews of sight.das), as the result (see
// result_doubles). `seen` holds one byte per place mirror_probes named, 1 where it is seen.
// Returns how many numbers the result has.
[export]
def mirror_views(ox: double; oy: double; mirror: int; seen: uint8?; pieces: int; reach: double; eye: double) : int
	var inscope flags: array<bool>
	for i in range(pieces)
		unsafe
			push(flags, seen[i] != uint8(0))
	mirrorViews(ox, oy, mirror, flags, reach, eye, resultDoubles)
	return length(resultDoubles)

// The places of a token another token looks at (see tokenPlaces of sight.das), x, y and height
// in turn, as the result (see result_doubles). Returns how many places there are.
[export]
def token_places(cx: double; cy: double; w: double; h: double; bottom: double; top: double) : int
	tokenPlaces(cx, cy, w, h, bottom, top, resultDoubles)
	return length(resultDoubles) / 3

// --- the scene in perspective (view3d.das) -------------------------------------------------

[export]
def view_scene(var text: string)
	setScene(text)

[export]
def view_start(x: float; y: float; height: float; scale: float)
	start(x, y, height, scale)

[export]
def view_stop
	stop()

[export]
def view_frame(inputs: float?; tokens: float?; tokenCount: int; lights: float?; lightCount: int; flags: float?) : int
	return frame(inputs, tokens, tokenCount, lights, lightCount, flags)

[export]
def view_head : float?
	return headOf()

[export]
def view_verts : float?
	return vertsOf()

[export]
def view_press(sx: float; sy: float)
	press(sx, sy)

[export]
def view_release
	release()

[export]
def view_drag(fromX: float; fromY: float; toX: float; toY: float)
	drag(fromX, fromY, toX, toY)

[export]
def view_turn(dx: float; dy: float)
	turnBy(dx, dy)

[export]
def view_zoom(delta: float; across: float)
	zoomBy(delta, across)

// Writes x and y of the place on the scene the mouse is at to `out`; 0 for the sky.
[export]
def view_scene_at(sx: float; sy: float; var out: float?) : int
	var at: float2
	if !sceneAt(sx, sy, at)
		return 0
	unsafe
		out[0] = at.x
		out[1] = at.y
	return 1

// Writes where on the screen a place on the ground is seen to `out` (0 to 1 both ways); 0 when
// it is behind the camera.
[export]
def view_screen_at(x: float; y: float; var out: float?) : int
	var at: float2
	if !screenAt(x, y, at)
		return 0
	unsafe
		out[0] = at.x
		out[1] = at.y
	return 1

// Writes x and y of the place on the ground the camera looks at to `out`.
[export]
def view_looked_at(var out: float?)
	let at = lookedAt()
	unsafe
		out[0] = at.x
		out[1] = at.y

// --- the scene looked at from the side (isometric.das) -------------------------------------

// Writes how the map lies on the screen to `out`: a, b, c, d and det of lieOf of isometric.das,
// then its `up` and its `across`, nine numbers.
[export]
def iso_lie(tilt: double; var out: float?)
	let lie = lieOf(tilt)
	unsafe
		out[0] = lie.a
		out[1] = lie.b
		out[2] = lie.c
		out[3] = lie.d
		out[4] = lie.det
		out[5] = lie.up.x
		out[6] = lie.up.y
		out[7] = lie.across.x
		out[8] = lie.across.y

// What stands on the map as shapes to draw (see shapes of isometric.das), as the result (see
// result_floats). Returns how many numbers the result has.
[export]
def iso_shapes(tilt: double; ground: float; tall: float; bodies: float?; bodyCount: int; edges: float?; edgeCount: int; flats: float?; flatCount: int; lights: float?; lightCount: int) : int
	shapes(tilt, ground, tall, bodies, bodyCount, edges, edgeCount, flats, flatCount, lights, lightCount, resultFloats)
	return length(resultFloats)
