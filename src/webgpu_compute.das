options gen2 = false
module webgpu_compute public

require math
require webgpu/webgpu_boost

// The ray tests and the picture of the light on WebGPU: what test_local_gpu.das works out with
// WebGL 2, worked out through a WebGPU device instead, in compute shaders. What each shader
// does is described at its GLSL twin in test_local_gpu.das, whose fragment shader it is, pixel
// for pixel; only what differs is said here.
//
//  - The caller makes the device and hands it over (see cmpUse), and for every result names
//    the texture to write: a WebGPU program cannot wait for what it worked out, so nothing is
//    read back here. The result goes to a texture of a canvas, from which the caller reads it.
//  - A shader runs once per pixel of its result, in groups of 8 by 8 pixels, and writes the
//    pixel itself (see `main` of COMMON): there is no triangle to draw and nothing to draw into.
//  - What a shader reads of the map lies in storage buffers, one vec4f after the other, where
//    WebGL has textures of four floats a pixel: the same numbers in the same order.
//  - A pixel's place counts from the top left here and from the bottom left in WebGL. The
//    shaders of the picture turn it over at once (see spot), so that every pixel shows the same
//    place, follows the same random paths and comes out the same in both.
//  - Every shader reads one block of numbers (U), the same six buffers and the same picture,
//    whichever of them it uses, so that all of them are set up alike.
//  - A ray of the picture does not go through every wall. The walls are sorted into a grid of
//    cells over the map (see gridOf), which the shaders have in a storage buffer, and a ray
//    looks at the walls of the cells it passes, one cell after the other, until it has met
//    what stops it (see `Walk` of LIGHT). What it meets is what going through every wall
//    finds: each wall is listed in every cell it touches, and a meeting counts in the one cell
//    the ray is in at that point of its way.
//  - The steps of one call are recorded one after the other and handed to the device together
//    (see run and send). Each has a block of numbers of its own, since all the blocks are
//    written before the first step runs.

// Rays are laid out in rows of this many, as in test_local_gpu.das.
let private BATCH_WIDTH = 1024

// How many pixels a wall, a light source and a flat surface take in the textures.
let private WALL_PIXELS = 4
let private LIGHT_PIXELS = 4
let private FLAT_PIXELS = 2

// The runs of smoothing, as in test_local_gpu.das.
let private MOST_SMOOTHING = 6
let private DIM_SMOOTHING = 2
let private MOST_FINE = 4

let private COMMON = "
struct U \{
	area: vec4f,
	size: vec2f,
	held: vec2f,
	origin: vec4f,
	dir: vec4f,
	count: i32,
	surfaceCount: i32,
	wallCount: i32,
	lightCount: i32,
	floorCount: i32,
	samples: i32,
	bounces: i32,
	step: i32,
	dim: i32,
	fine: i32,
	width: i32,
	oneWay: i32,
	floor: f32,
	far: f32,
	z: f32,
	row: i32,
\}
@group(0) @binding(0) var<uniform> u: U;
struct Numbers \{
	data: array<vec4f>,
\}
@group(0) @binding(1) var<storage, read> b_entries: Numbers;
@group(0) @binding(2) var<storage, read> b_rays: Numbers;
@group(0) @binding(3) var<storage, read> b_walls: Numbers;
@group(0) @binding(4) var<storage, read> b_lights: Numbers;
@group(0) @binding(5) var<storage, read> b_surfaces: Numbers;
@group(0) @binding(6) var<storage, read> b_floors: Numbers;
@group(0) @binding(7) var t_picture: texture_2d<f32>;
@group(0) @binding(8) var t_result: texture_storage_2d<rgba8unorm, write>;
// The grid of the walls: where it begins (x, y) and how large a cell is (x, y); how many cells
// it has across and down; then per cell, row after row, where its walls begin in the list and
// how many they are; then the list, a wall's number each.
@group(0) @binding(9) var<storage, read> b_grid: Numbers;

const BIG = 1.0e9;
const BATCH = 1024;

// value `part` of entry, wall or source `i` (four values each), and of triangle `i` (two each)
fn entriesAt(part: i32, i: i32) -> vec4f \{ return b_entries.data[i * 4 + part]; \}
fn wallsAt(part: i32, i: i32) -> vec4f \{ return b_walls.data[i * 4 + part]; \}
fn lightsAt(part: i32, i: i32) -> vec4f \{ return b_lights.data[i * 4 + part]; \}
fn surfacesAt(part: i32, i: i32) -> vec4f \{ return b_surfaces.data[i * 2 + part]; \}
fn floorsAt(part: i32, i: i32) -> vec4f \{ return b_floors.data[i * 2 + part]; \}

fn slab(o: f32, d: f32, lo: f32, hi: f32, tmin: ptr<function, f32>, tmax: ptr<function, f32>) -> bool \{
	if (d == 0.0) \{
		return o >= lo && o <= hi;
	\}
	let inv = 1.0 / d;
	let t0 = (lo - o) * inv;
	let t1 = (hi - o) * inv;
	*tmin = max(*tmin, min(t0, t1));
	*tmax = min(*tmax, max(t0, t1));
	return true;
\}

fn hitsBox(o: vec3f, d: vec3f, box: vec4f, heights: vec2f) -> bool \{
	var tmin = 0.0;
	var tmax = 1.0;
	if (!slab(o.x, d.x, box.x, box.z, &tmin, &tmax)) \{ return false; \}
	if (!slab(o.y, d.y, box.y, box.w, &tmin, &tmax)) \{ return false; \}
	if (!slab(o.z, d.z, heights.x, heights.y, &tmin, &tmax)) \{ return false; \}
	return tmin < tmax;
\}

fn hitsWall(o: vec3f, d: vec3f, wall: vec4f, at: ptr<function, f32>) -> bool \{
	let w = wall.xy - o.xy;
	let den = d.x * wall.w - d.y * wall.z;
	*at = 0.0;
	if (den == 0.0) \{ return false; \}
	let t = w.x * wall.w - w.y * wall.z;
	let s = w.x * d.y - w.y * d.x;
	*at = t / den;
	if (den > 0.0) \{ return t >= 0.0 && t <= den && s >= 0.0 && s <= den; \}
	return t <= 0.0 && t >= den && s <= 0.0 && s >= den;
\}

fn letsThrough(d: vec2f, wall: vec4f, dir: f32) -> bool \{
	let den = d.x * wall.w - d.y * wall.z;
	return (dir == 1.0 && den > 0.0) || (dir == 2.0 && den < 0.0);
\}

fn hitsEntry(o: vec3f, d: vec3f, i: i32, at: ptr<function, f32>) -> i32 \{
	*at = 0.0;
	if (!hitsBox(o, d, entriesAt(0, i), vec2f(-BIG, BIG))) \{ return 0; \}
	let more = entriesAt(3, i);
	if (!hitsBox(o, d, entriesAt(1, i), more.yz)) \{ return 0; \}
	if (!hitsWall(o, d, entriesAt(2, i), at)) \{ return 1; \}
	let z = o.z + d.z * *at;
	if (z >= more.y && z <= more.z) \{ return 2; \}
	return 1;
\}

fn inTriangle(p: vec2f, one: vec4f, two: vec4f) -> bool \{
	let ab = one.zw - one.xy;
	let bc = two.xy - one.zw;
	let ca = one.xy - two.xy;
	let s1 = ab.x * (p.y - one.y) - ab.y * (p.x - one.x);
	let s2 = bc.x * (p.y - one.w) - bc.y * (p.x - one.z);
	let s3 = ca.x * (p.y - two.y) - ca.y * (p.x - two.x);
	return (s1 >= 0.0 && s2 >= 0.0 && s3 >= 0.0) || (s1 <= 0.0 && s2 <= 0.0 && s3 <= 0.0);
\}

fn hitsSurface(o: vec3f, d: vec3f, i: i32, at: ptr<function, f32>) -> bool \{
	*at = 0.0;
	let one = surfacesAt(0, i);
	let two = surfacesAt(1, i);
	let z = two.z;
	if (!(z > min(o.z, o.z + d.z) && z <= max(o.z, o.z + d.z))) \{ return false; \}
	*at = (z - o.z) / d.z;
	return inTriangle(o.xy + d.xy * *at, one, two);
\}

// a number in the first three bytes of a pixel
fn numbered(n: i32) -> vec4f \{
	return vec4f(f32(n & 255), f32((n >> 8u) & 255), f32((n >> 16u) & 255), 255.0) / 255.0;
\}
"

let private COVER = "
fn shade(pos: vec4f) -> vec4f \{
	let pixel = vec2i(pos.xy);
	let one = b_rays.data[(pixel.y * BATCH + pixel.x) * 2];
	let two = b_rays.data[(pixel.y * BATCH + pixel.x) * 2 + 1];
	let o = one.xyz;
	let level = vec3f(two.xy, 0.0);
	let heights = i32(two.w);
	let slice = (two.z - one.w) / f32(max(heights, 1));
	let reach = length(two.xy);
	var mask = 0;
	for (var i = 0; i < u.count; i++) \{
		if (!hitsBox(o, level, entriesAt(0, i), vec2f(-BIG, BIG))) \{ continue; \}
		if (!hitsBox(o, level, entriesAt(1, i), vec2f(-BIG, BIG))) \{ continue; \}
		let wall = entriesAt(2, i);
		var at: f32;
		if (!hitsWall(o, level, wall, &at)) \{ continue; \}
		let more = entriesAt(3, i);
		if (letsThrough(level.xy, wall, more.x)) \{ continue; \}
		for (var j = 0; j < heights; j++) \{
			let z = o.z + tan(one.w + slice * (f32(j) + 0.5)) * reach * at;
			if (z >= more.y && z <= more.z) \{ mask = mask | (1 << u32(j)); \}
		\}
	\}
	for (var i = 0; i < u.surfaceCount; i++) \{
		for (var j = 0; j < heights; j++) \{
			var at: f32;
			if (hitsSurface(o, vec3f(two.xy, tan(one.w + slice * (f32(j) + 0.5)) * reach), i, &at)) \{ mask = mask | (1 << u32(j)); \}
		\}
	\}
	return numbered(mask);
\}
"

let private HITS = "
fn shade(pos: vec4f) -> vec4f \{
	let pixel = vec2i(pos.xy);
	let i = pixel.y * u.width + pixel.x;
	var at: f32;
	var hit = 0;
	if (i < u.count) \{ hit = hitsEntry(u.origin.xyz, u.dir.xyz, i, &at); \}
	return vec4f(select(0.0, 1.0, hit >= 1), select(0.0, 1.0, hit == 2), 0.0, 1.0);
\}
"

let private LIGHT = "
const GAMMA = 2.2;
const LIMITED = 10.0;
const PROXIMITY = 30.0;

// the place of a pixel as WebGL counts it, from the bottom left
fn spot(pos: vec4f) -> vec2f \{
	return vec2f(pos.x, u.size.y - pos.y);
\}

// a pixel of the picture that holds the light thrown back, by its place counted from the bottom left
fn heldAt(p: vec2i, rows: i32) -> vec3f \{
	return textureLoad(t_picture, vec2i(p.x, rows - 1 - p.y), 0).rgb;
\}

fn floorAt(p: vec2f) -> f32 \{
	var z = u.floor;
	for (var i = 0; i < u.floorCount; i++) \{
		let two = floorsAt(1, i);
		if (two.z > z && inTriangle(p, floorsAt(0, i), two)) \{ z = two.z; \}
	\}
	return z;
\}

fn placeOf(pixel: vec2f) -> vec3f \{
	let p = vec2f(mix(u.area.x, u.area.z, pixel.x / u.size.x), mix(u.area.w, u.area.y, pixel.y / u.size.y));
	return vec3f(p, floorAt(p));
\}

fn stored(light: vec3f) -> vec3f \{
	return pow(clamp(light, vec3f(0.0), vec3f(1.0)), vec3f(1.0 / GAMMA));
\}

fn unstored(kept: vec3f) -> vec3f \{
	return pow(kept, vec3f(GAMMA));
\}

fn parts(a: vec2f, b: vec2f, wall: vec4f) -> bool \{
	let d = b - a;
	let w = wall.xy - a;
	let den = d.x * wall.w - d.y * wall.z;
	if (den == 0.0) \{ return false; \}
	let t = (w.x * wall.w - w.y * wall.z) / den;
	let s = (w.x * d.y - w.y * d.x) / den;
	let spare = 0.5 / max(length(wall.zw), 0.001);
	return t >= 0.0 && t <= 1.0 && s >= -spare && s <= 1.0 + spare;
\}

fn scramble(seed: u32) -> u32 \{
	let v = seed * 747796405u + 2891336453u;
	let w = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
	return (w >> 22u) ^ w;
\}

fn chance(state: ptr<function, u32>) -> f32 \{
	*state = scramble(*state);
	return f32(*state >> 8u) / 16777216.0;
\}

fn offWall(p: vec2f, wall: vec4f) -> f32 \{
	let v = p - wall.xy;
	let along = clamp(dot(v, wall.zw) / max(dot(wall.zw, wall.zw), 0.000001), 0.0, 1.0);
	return length(v - wall.zw * along);
\}

// A walk through the cells of the grid along the stretch from o to o + d, seen from above:
// the cell it is in, which way it goes on from cell to cell, at which point of the stretch (0
// at o, 1 at o + d) it crosses the next line of cells across and the next one down and how far
// it is from one such line to the next, the point at which it came into the cell, and the
// point at which the stretch leaves the grid or ends.
struct Walk \{
	cell: vec2i,
	toward: vec2i,
	crosses: vec2f,
	apart: vec2f,
	enters: f32,
	ends: f32,
	alive: bool,
\}

fn gridCells() -> vec2i \{
	return vec2i(b_grid.data[1].xy);
\}

// the walk at its first cell; not alive when the stretch misses the grid
fn walkAlong(o: vec2f, d: vec2f) -> Walk \{
	var w: Walk;
	w.alive = false;
	let low = b_grid.data[0].xy;
	let size = b_grid.data[0].zw;
	let cells = gridCells();
	var t0 = 0.0;
	var t1 = 1.0;
	if (!slab(o.x, d.x, low.x, low.x + size.x * f32(cells.x), &t0, &t1)) \{ return w; \}
	if (!slab(o.y, d.y, low.y, low.y + size.y * f32(cells.y), &t0, &t1)) \{ return w; \}
	if (t0 > t1) \{ return w; \}
	w.cell = clamp(vec2i(floor((o + d * t0 - low) / size)), vec2i(0), cells - vec2i(1));
	w.enters = t0;
	w.ends = t1;
	w.toward = vec2i(0);
	w.crosses = vec2f(BIG);
	w.apart = vec2f(BIG);
	if (d.x > 0.0) \{
		w.toward.x = 1;
		w.crosses.x = (low.x + size.x * f32(w.cell.x + 1) - o.x) / d.x;
		w.apart.x = size.x / d.x;
	\} else if (d.x < 0.0) \{
		w.toward.x = -1;
		w.crosses.x = (low.x + size.x * f32(w.cell.x) - o.x) / d.x;
		w.apart.x = -size.x / d.x;
	\}
	if (d.y > 0.0) \{
		w.toward.y = 1;
		w.crosses.y = (low.y + size.y * f32(w.cell.y + 1) - o.y) / d.y;
		w.apart.y = size.y / d.y;
	\} else if (d.y < 0.0) \{
		w.toward.y = -1;
		w.crosses.y = (low.y + size.y * f32(w.cell.y) - o.y) / d.y;
		w.apart.y = -size.y / d.y;
	\}
	w.alive = true;
	return w;
\}

// True when a point of the stretch lies in the cell the walk is in. A point on the line between
// two cells belongs to the cell the walk comes into there, so each point is in one cell only.
fn walkHolds(w: Walk, at: f32) -> bool \{
	let leaves = min(w.crosses.x, w.crosses.y);
	return at >= w.enters && (at < leaves || leaves >= w.ends);
\}

// on to the next cell; not alive when the stretch has ended or left the grid
fn walkOn(w: ptr<function, Walk>) \{
	let leaves = min((*w).crosses.x, (*w).crosses.y);
	if (leaves >= (*w).ends) \{
		(*w).alive = false;
		return;
	\}
	(*w).enters = leaves;
	if ((*w).crosses.x < (*w).crosses.y) \{
		(*w).cell.x += (*w).toward.x;
		(*w).crosses.x += (*w).apart.x;
	\} else \{
		(*w).cell.y += (*w).toward.y;
		(*w).crosses.y += (*w).apart.y;
	\}
	let cells = gridCells();
	if ((*w).cell.x < 0 || (*w).cell.y < 0 || (*w).cell.x >= cells.x || (*w).cell.y >= cells.y) \{ (*w).alive = false; \}
\}

// the walls of the cell a walk is in: where they begin in the list (x) and how many they are (y)
fn walkWalls(w: Walk) -> vec2i \{
	return vec2i(b_grid.data[2 + w.cell.y * gridCells().x + w.cell.x].xy);
\}

// the wall at a place of the list
fn listed(place: i32) -> i32 \{
	let cells = gridCells();
	return i32(b_grid.data[2 + cells.x * cells.y + place].x);
\}

fn meets(o: vec3f, d: vec3f, i: i32, lamp: vec2f, margin: f32, forward: bool, at: ptr<function, f32>, wall: ptr<function, vec4f>) -> i32 \{
	*wall = wallsAt(0, i);
	if (!hitsWall(o, d, *wall, at)) \{ return 0; \}
	let stands = wallsAt(3, i);
	let z = o.z + d.z * *at;
	if (z < stands.x || z > stands.y) \{ return 0; \}
	let acts = wallsAt(1, i);
	if (letsThrough(select(-d.xy, d.xy, forward), *wall, acts.y)) \{ return 0; \}
	if (acts.x >= PROXIMITY && acts.z > 0.0) \{
		let apart = offWall(lamp, *wall);
		if (acts.x == PROXIMITY) \{
			if (max(apart - margin, 0.0) < acts.z) \{ return 0; \}
		\} else if (apart + margin > acts.z) \{
			return 0;
		\}
	\}
	if (acts.x == LIMITED) \{ return 2; \}
	return 1;
\}

fn reaches(a: vec3f, b: vec3f, margin: f32) -> bool \{
	var limited = 0;
	var w = walkAlong(a.xy, b.xy - a.xy);
	while (w.alive) \{
		let here = walkWalls(w);
		for (var j = 0; j < here.y; j++) \{
			var at: f32;
			var wall: vec4f;
			let met = meets(a, b - a, listed(here.x + j), a.xy, margin, true, &at, &wall);
			if (met == 0 || !walkHolds(w, at)) \{ continue; \}
			if (met == 2) \{ limited++; \}
			if (met == 1 || limited > 1) \{ return false; \}
		\}
		walkOn(&w);
	\}
	for (var i = 0; i < u.surfaceCount; i++) \{
		var at: f32;
		if (hitsSurface(a, b - a, i, &at)) \{ return false; \}
	\}
	return true;
\}

fn arriving(k: i32, place: vec3f, normal: vec3f, toward: ptr<function, vec3f>) -> vec3f \{
	let lamp = lightsAt(0, k);
	let cone = lightsAt(2, k);
	let more = lightsAt(3, k);
	let source = vec3f(lamp.xy, more.w);
	let toLight = source - place;
	let apart = length(toLight);
	*toward = vec3f(0.0);
	if (apart > 0.0) \{ *toward = toLight / apart; \}
	if (any(normal != vec3f(0.0)) && dot(normal, *toward) <= 0.0) \{ return vec3f(0.0); \}
	var power: f32;
	if (lamp.z > 0.0) \{
		if (apart >= lamp.z) \{ return vec3f(0.0); \}
		let away = apart / lamp.z;
		let ratio = clamp(lamp.w / lamp.z, 0.0, 1.0);
		let soft = cone.w * 0.7;
		power = mix(1.0, more.y, smoothstep(ratio * (0.99 - soft), clamp(ratio * (1.01 + soft), 0.0001, 1.0), away));
		if (cone.w != 0.0) \{ power *= 1.0 - smoothstep(1.0 - cone.w, 1.0, away); \}
	\} else \{
		let away = apart / lamp.w;
		power = 1.0 / (1.0 + away * away);
	\}
	let level = length(toLight.xy);
	if (cone.z >= -1.0 && level > 0.0 && dot(-toLight.xy / level, cone.xy) < cone.z) \{ return vec3f(0.0); \}
	let tint = lightsAt(1, k);
	if (tint.w != 0.0 && !reaches(source, place, more.x)) \{ return vec3f(0.0); \}
	return tint.rgb * power;
\}
"

let private BOUNCE = "
const TURN = 6.28318530718;
const HALF_TURN = 3.14159265359;
const GOLDEN = 0.61803399;
const NUDGE = 0.05;
const BASE = 0.8;
const PLAIN = 0.04;
const SOFT = 0.5;
const LATER = 1.0;

fn mirrored(off: f32, spread: f32) -> f32 \{
	return max(0.0, 1.0 - off / spread) / (TURN * (1.0 - sin(spread) / spread));
\}

fn tilted(n: vec3f, tilt: f32, about: f32) -> vec3f \{
	var s: vec3f;
	if (abs(n.z) < 0.9) \{ s = normalize(cross(n, vec3f(0.0, 0.0, 1.0))); \} else \{ s = normalize(cross(n, vec3f(1.0, 0.0, 0.0))); \}
	let t = cross(n, s);
	return normalize(n * cos(tilt) + (s * cos(TURN * about) + t * sin(TURN * about)) * sin(tilt));
\}

fn spreadOf(smoothness: f32) -> f32 \{
	return 1.5707963 * (1.0 - smoothness) * (1.0 - smoothness);
\}

fn isOpen(a: vec3f, b: vec3f, own: i32) -> bool \{
	var limited = 0;
	var w = walkAlong(a.xy, b.xy - a.xy);
	while (w.alive) \{
		let here = walkWalls(w);
		for (var j = 0; j < here.y; j++) \{
			let i = listed(here.x + j);
			if (i == own) \{ continue; \}
			var at: f32;
			var wall: vec4f;
			let met = meets(a, b - a, i, a.xy, 0.0, false, &at, &wall);
			if (met == 0 || !walkHolds(w, at)) \{ continue; \}
			if (met == 2) \{ limited++; \}
			if (met == 1 || limited > 1) \{ return false; \}
		\}
		walkOn(&w);
	\}
	for (var i = 0; i < u.surfaceCount; i++) \{
		var at: f32;
		if (hitsSurface(a, b - a, i, &at)) \{ return false; \}
	\}
	return true;
\}

fn imaged(place: vec3f) -> vec3f \{
	var sum = vec3f(0.0);
	for (var i = 0; i < u.wallCount; i++) \{
		let faces = wallsAt(2, i);
		if (min(spreadOf(faces.y), spreadOf(faces.w)) >= SOFT) \{ continue; \}
		let wall = wallsAt(0, i);
		let stands = wallsAt(3, i);
		let long2 = dot(wall.zw, wall.zw);
		if (long2 <= 0.0) \{ continue; \}
		for (var k = 0; k < u.lightCount; k++) \{
			let lamp = lightsAt(0, k);
			let foot = wall.xy + wall.zw * dot(lamp.xy - wall.xy, wall.zw) / long2;
			let d = vec3f(2.0 * foot - lamp.xy, lightsAt(3, k).w) - place;
			var at: f32;
			if (!hitsWall(place, d, wall, &at) || at <= 0.0 || at >= 1.0) \{ continue; \}
			let on = place + d * at;
			if (on.z < stands.x || on.z > min(stands.y, stands.z)) \{ continue; \}
			let along = normalize(d);
			var face = faces.zw;
			if (along.x * wall.w - along.y * wall.z < 0.0) \{ face = faces.xy; \}
			if (spreadOf(face.y) >= SOFT) \{ continue; \}
			var normal = vec3f(normalize(vec2f(-wall.w, wall.z)), 0.0);
			if (dot(normal, along) > 0.0) \{ normal = -normal; \}
			if (!isOpen(place, on, i)) \{ continue; \}
			var toward: vec3f;
			let light = arriving(k, on + normal * NUDGE, normal, &toward);
			let straight = mix(PLAIN, BASE, face.x);
			let shiny = straight + (1.0 - straight) * pow(1.0 - clamp(-dot(normal, along), 0.0, 1.0), 5.0);
			sum += shiny * light * (1.0 - at) * (1.0 - at);
		\}
	\}
	return sum;
\}

fn shade(pos: vec4f) -> vec4f \{
	let pixel = spot(pos);
	let place = placeOf(pixel);
	var state = scramble(u32(pixel.x) + scramble(u32(pixel.y)));
	let turned = chance(&state);
	let lifted = chance(&state);
	var bounced = vec3f(0.0);
	for (var s = 0; s < u.samples; s++) \{
		let angle = TURN * (f32(s) + turned) / f32(u.samples);
		let rise = fract(f32(s) * GOLDEN + lifted);
		let run = sqrt(1.0 - rise * rise);
		var org = place;
		var along = vec3f(cos(angle) * run, sin(angle) * run, rise);
		var carried = 1.0;
		for (var b = 0; b < u.bounces; b++) \{
			let d = along * u.far;
			var best = 2.0;
			var hit = -1;
			var first = 2.0;
			var second = 2.0;
			var firstHit = -1;
			var secondHit = -1;
			var w = walkAlong(org.xy, d.xy);
			while (w.alive) \{
				let here = walkWalls(w);
				for (var j = 0; j < here.y; j++) \{
					let i = listed(here.x + j);
					var at: f32;
					var candidate: vec4f;
					let met = meets(org, d, i, org.xy, 0.0, false, &at, &candidate);
					if (met == 0 || !walkHolds(w, at)) \{ continue; \}
					if (met == 1 && at < best) \{
						best = at;
						hit = i;
					\} else if (met == 2 && at < first) \{
						second = first;
						secondHit = firstHit;
						first = at;
						firstHit = i;
					\} else if (met == 2 && at < second) \{
						second = at;
						secondHit = i;
					\}
				\}
				// what stops the path in this cell is nearer than anything in the cells behind it
				if (best < 2.0 || second < 2.0) \{ break; \}
				walkOn(&w);
			\}
			if (second < best) \{
				best = second;
				hit = secondHit;
			\}
			var level = false;
			for (var i = 0; i < u.surfaceCount; i++) \{
				var at: f32;
				if (hitsSurface(org, d, i, &at) && at < best) \{
					best = at;
					level = true;
				\}
			\}
			if (d.z < 0.0 && (u.floor - org.z) / d.z < best) \{ break; \}
			if ((hit < 0 && !level) || best > 1.0) \{ break; \}
			var normal = vec3f(0.0, 0.0, 1.0);
			if (along.z > 0.0) \{ normal = vec3f(0.0, 0.0, -1.0); \}
			var face = vec2f(0.0);
			if (!level) \{
				let wall = wallsAt(0, hit);
				if (org.z + d.z * best > wallsAt(3, hit).z) \{ break; \}
				normal = vec3f(normalize(vec2f(-wall.w, wall.z)), 0.0);
				if (dot(normal, along) > 0.0) \{ normal = -normal; \}
				let faces = wallsAt(2, hit);
				face = faces.zw;
				if (along.x * wall.w - along.y * wall.z < 0.0) \{ face = faces.xy; \}
			\}
			let steep = clamp(-dot(normal, along), 0.0, 1.0);
			let straight = mix(PLAIN, BASE, face.x);
			let shiny = straight + (1.0 - straight) * pow(1.0 - steep, 5.0);
			let matt = BASE * (1.0 - face.x) * (1.0 - shiny);
			let spread = spreadOf(face.y);
			let sharp = spread < SOFT;
			let mirror = along - 2.0 * dot(along, normal) * normal;
			org = org + d * best + normal * NUDGE;
			for (var k = 0; k < u.lightCount; k++) \{
				var toward: vec3f;
				let light = arriving(k, org, normal, &toward);
				let off = acos(clamp(dot(mirror, toward), -1.0, 1.0));
				var shown = 0.0;
				if (!sharp) \{ shown = mirrored(off, spread); \} else if (b != 0) \{ shown = mirrored(off, LATER); \}
				bounced += carried * (matt * dot(normal, toward) / HALF_TURN + shiny * shown) * light;
			\}
			if (chance(&state) * (shiny + matt) < shiny) \{
				let off = spread * (0.5 - sin(asin(1.0 - 2.0 * chance(&state)) / 3.0));
				along = tilted(mirror, off, chance(&state));
				if (dot(along, normal) < 0.0) \{ along -= 2.0 * dot(along, normal) * normal; \}
			\} else \{
				let tilt = asin(sqrt(chance(&state)));
				along = tilted(normal, tilt, chance(&state));
			\}
			carried *= shiny + matt;
			if (carried <= 0.0) \{ break; \}
		\}
	\}
	return vec4f(stored(TURN * bounced / f32(u.samples) + imaged(place)), 1.0);
\}
"

let private SMOOTH = "
const DIM_LOW = 0.004;
const DIM_HIGH = 0.03;
const MOST_NEARBY = 24;

fn share(apart: i32) -> f32 \{
	if (apart == 0) \{ return 0.375; \}
	if (apart == 1) \{ return 0.25; \}
	return 0.0625;
\}

fn shade(pos: vec4f) -> vec4f \{
	let gl = spot(pos);
	let pixel = vec2i(gl);
	let rows = i32(u.size.y);
	let here = placeOf(gl);
	let place = here.xy;
	var sum = vec3f(0.0);
	var shares = 0.0;
	let around = 2.0 * f32(u.step) * abs(u.area.zw - u.area.xy) / u.size + 1.0;
	var nearby: array<i32, MOST_NEARBY>;
	var count = 0;
	var every = false;
	for (var w = 0; w < u.wallCount; w++) \{
		let stands = wallsAt(3, w);
		if (here.z < stands.x || here.z > stands.y) \{ continue; \}
		let wall = wallsAt(0, w);
		let low = min(wall.xy, wall.xy + wall.zw);
		let high = max(wall.xy, wall.xy + wall.zw);
		if (low.x > place.x + around.x || high.x < place.x - around.x || low.y > place.y + around.y || high.y < place.y - around.y) \{ continue; \}
		if (count == MOST_NEARBY) \{
			every = true;
			break;
		\}
		nearby[count] = w;
		count++;
	\}
	for (var j = -2; j <= 2; j++) \{
		for (var i = -2; i <= 2; i++) \{
			let other = pixel + vec2i(i, j) * u.step;
			if (other.x < 0 || other.y < 0 || other.x >= i32(u.size.x) || other.y >= rows) \{ continue; \}
			let across = placeOf(vec2f(other) + 0.5);
			if (abs(across.z - here.z) > 0.5) \{ continue; \}
			let there = across.xy;
			var parted = false;
			if (every) \{
				for (var w = 0; w < u.wallCount; w++) \{
					let stands = wallsAt(3, w);
					if (here.z < stands.x || here.z > stands.y) \{ continue; \}
					if (parts(place, there, wallsAt(0, w))) \{
						parted = true;
						break;
					\}
				\}
			\} else \{
				for (var n = 0; n < count; n++) \{
					if (parts(place, there, wallsAt(0, nearby[n]))) \{
						parted = true;
						break;
					\}
				\}
			\}
			if (parted) \{ continue; \}
			let part = share(abs(i)) * share(abs(j));
			sum += unstored(heldAt(other, rows)) * part;
			shares += part;
		\}
	\}
	var evened = sum / shares;
	if (u.dim != 0) \{
		let most = max(evened.r, max(evened.g, evened.b));
		evened = mix(evened, unstored(heldAt(pixel, rows)), smoothstep(DIM_LOW, DIM_HIGH, most));
	\}
	return vec4f(stored(evened), 1.0);
\}
"

let private SHOW = "
const MOST_BESIDE = 16;

fn thrownBack(pixel: vec2f) -> vec3f \{
	let here = placeOf(pixel);
	let at = pixel / u.size * u.held - 0.5;
	let base = vec2i(floor(at));
	let part = at - vec2f(base);
	let around = abs(u.area.zw - u.area.xy) / u.held + 1.0;
	var beside: array<i32, MOST_BESIDE>;
	var count = 0;
	var every = false;
	for (var w = 0; w < u.wallCount; w++) \{
		let stands = wallsAt(3, w);
		if (here.z < stands.x || here.z > stands.y) \{ continue; \}
		let wall = wallsAt(0, w);
		let low = min(wall.xy, wall.xy + wall.zw);
		let high = max(wall.xy, wall.xy + wall.zw);
		if (low.x > here.x + around.x || high.x < here.x - around.x || low.y > here.y + around.y || high.y < here.y - around.y) \{ continue; \}
		if (count == MOST_BESIDE) \{
			every = true;
			break;
		\}
		beside[count] = w;
		count++;
	\}
	var sum = vec3f(0.0);
	var shares = 0.0;
	for (var j = 0; j <= 1; j++) \{
		for (var i = 0; i <= 1; i++) \{
			let other = base + vec2i(i, j);
			if (other.x < 0 || other.y < 0 || other.x >= i32(u.held.x) || other.y >= i32(u.held.y)) \{ continue; \}
			let middle = (vec2f(other) + 0.5) / u.held;
			let there = vec2f(mix(u.area.x, u.area.z, middle.x), mix(u.area.w, u.area.y, middle.y));
			if (abs(floorAt(there) - here.z) > 0.5) \{ continue; \}
			var parted = false;
			if (every) \{
				for (var w = 0; w < u.wallCount; w++) \{
					let stands = wallsAt(3, w);
					if (here.z < stands.x || here.z > stands.y) \{ continue; \}
					if (parts(here.xy, there, wallsAt(0, w))) \{
						parted = true;
						break;
					\}
				\}
			\} else \{
				for (var n = 0; n < count; n++) \{
					if (parts(here.xy, there, wallsAt(0, beside[n]))) \{
						parted = true;
						break;
					\}
				\}
			\}
			if (parted) \{ continue; \}
			var weight = part.x;
			if (i == 0) \{ weight = 1.0 - part.x; \}
			if (j == 0) \{ weight *= 1.0 - part.y; \} else \{ weight *= part.y; \}
			sum += unstored(heldAt(other, i32(u.held.y))) * weight;
			shares += weight;
		\}
	\}
	if (shares > 0.0001) \{ return sum / shares; \}
	return vec3f(0.0);
\}

fn shade(pos: vec4f) -> vec4f \{
	let pixel = spot(pos);
	var straight = vec3f(0.0);
	var toward: vec3f;
	for (var j = 0; j < u.fine; j++) \{
		for (var i = 0; i < u.fine; i++) \{
			let place = placeOf(pixel + (vec2f(f32(i), f32(j)) + 0.5) / f32(u.fine) - 0.5);
			for (var k = 0; k < u.lightCount; k++) \{
				if (lightsAt(3, k).z != 0.0) \{ continue; \}
				straight += arriving(k, place, vec3f(0.0), &toward);
			\}
		\}
	\}
	let light = thrownBack(pixel) + straight / f32(u.fine * u.fine);
	var shown = stored(light);
	var state = scramble(u32(pixel.x) + scramble(u32(pixel.y) + 977u));
	shown += (chance(&state) - 0.5) / 255.0;
	return vec4f(shown, 1.0);
\}
"

let private MAIN = "
// one pixel of the result: what `shade` says of it, the middle of the pixel being its place.
// The rows worked on begin at u.row (see runRows).
@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3u) \{
	let x = i32(id.x);
	let y = i32(id.y) + u.row;
	if (f32(x) >= u.size.x || f32(y) >= u.size.y) \{ return; \}
	textureStore(t_result, vec2i(x, y), shade(vec4f(f32(x) + 0.5, f32(y) + 0.5, 0.0, 1.0)));
\}
"

// What every shader is told, laid out as U of the shaders.
struct private Uniforms
	area: float4
	size: float2
	held: float2
	origin: float4
	dir: float4
	count: int
	surfaceCount: int
	wallCount: int
	lightCount: int
	floorCount: int
	samples: int
	bounces: int
	step: int
	dim: int
	fine: int
	width: int
	oneWay: int
	floor: float
	far: float
	z: float
	row: int

// A storage buffer and how many bytes it has room for.
struct private Numbers
	buffer: WGPUBuffer
	room: uint64

// A texture with what it was made for: its size, and the view shaders take it by.
struct private Slot
	texture: WGPUTexture
	view: WGPUTextureView
	width: int
	height: int

var private device: WGPUDevice
var private queue: WGPUQueue
var private layout: WGPUBindGroupLayout
// The blocks of numbers of the steps of one call, how many of them the call has used, and what
// records its steps (null between calls).
var private uniforms: array<WGPUBuffer>
var private used = 0
var private encoder: WGPUCommandEncoder
var private coverPipeline: WGPUComputePipeline
var private hitsPipeline: WGPUComputePipeline
var private bouncePipeline: WGPUComputePipeline
var private smoothPipeline: WGPUComputePipeline
var private showPipeline: WGPUComputePipeline
var private entries: Numbers
var private rays: Numbers
var private walls: Numbers
var private lights: Numbers
var private surfaces: Numbers
var private floors: Numbers
var private grid: Numbers
var private heldA: Slot
var private heldB: Slot
var private none: Slot

// True once a device was handed over.
def cmpReady : bool
	return device != null

// Makes a slot hold a texture of the given size that a shader can read and another can write, a
// new one where the size is another.
def private sized(var slot: Slot; width, height: int)
	if slot.texture != null && slot.width == width && slot.height == height
		return
	if slot.texture != null
		wgpuTextureViewRelease(slot.view)
		wgpuTextureDestroy(slot.texture)
		wgpuTextureRelease(slot.texture)
	var descriptor = WGPUTextureDescriptor()
	descriptor.size.width = uint(width)
	descriptor.size.height = uint(height)
	descriptor.format = WGPUTextureFormat.RGBA8Unorm
	descriptor.usage = WGPUTextureUsage_TextureBinding | WGPUTextureUsage_StorageBinding
	slot.texture = wgpuDeviceCreateTexture(device, descriptor)
	slot.view = wgpuTextureCreateView(slot.texture, null)
	slot.width = width
	slot.height = height

// Fills a buffer with the numbers, a larger one where it has no room for them.
def private filled(var slot: Numbers; var data: array<float4>)
	let bytes = uint64(length(data) * 16)
	if slot.buffer == null || slot.room < bytes
		if slot.buffer != null
			wgpuBufferDestroy(slot.buffer)
			wgpuBufferRelease(slot.buffer)
		slot.room = max(bytes * 2ul, 256ul)
		slot.buffer = wgpu_create_buffer(device, slot.room, WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst)
	unsafe
		wgpuQueueWriteBuffer(queue, slot.buffer, 0ul, addr(data[0]), bytes)

def private pipelineOf(var pipelineLayout: WGPUPipelineLayout; source: string) : WGPUComputePipeline
	var descriptor = WGPUComputePipelineDescriptor()
	descriptor.layout = pipelineLayout
	descriptor.compute._module = wgpu_create_shader_module(device, source + MAIN)
	descriptor.compute.entryPoint = WGPUStringView("main")
	return wgpuDeviceCreateComputePipeline(device, descriptor)

// Takes the device to work with and makes what every call reuses.
def cmpUse(var given: WGPUDevice)
	device = given
	queue = wgpuDeviceGetQueue(device)
	var inscope slots: array<WGPUBindGroupLayoutEntry>
	for binding in range(10)
		var entry = WGPUBindGroupLayoutEntry()
		entry.binding = uint(binding)
		entry.visibility = WGPUShaderStage_Compute
		if binding == 0
			entry.buffer._type = WGPUBufferBindingType.Uniform
		elif binding < 7 || binding == 9
			entry.buffer._type = WGPUBufferBindingType.ReadOnlyStorage
		elif binding == 7
			entry.texture.sampleType = WGPUTextureSampleType.UnfilterableFloat
			entry.texture.viewDimension = WGPUTextureViewDimension._2D
		else
			entry.storageTexture.access = WGPUStorageTextureAccess.WriteOnly
			entry.storageTexture.format = WGPUTextureFormat.RGBA8Unorm
			entry.storageTexture.viewDimension = WGPUTextureViewDimension._2D
		push(slots, entry)
	var layoutDescriptor = WGPUBindGroupLayoutDescriptor()
	layoutDescriptor.entryCount = uint64(length(slots))
	unsafe
		layoutDescriptor.entries = addr(slots[0])
	layout = wgpuDeviceCreateBindGroupLayout(device, layoutDescriptor)
	var pipelineLayoutDescriptor = WGPUPipelineLayoutDescriptor()
	pipelineLayoutDescriptor.bindGroupLayoutCount = 1ul
	unsafe
		pipelineLayoutDescriptor.bindGroupLayouts = addr(layout)
	var pipelineLayout = wgpuDeviceCreatePipelineLayout(device, pipelineLayoutDescriptor)
	coverPipeline = pipelineOf(pipelineLayout, COMMON + COVER)
	hitsPipeline = pipelineOf(pipelineLayout, COMMON + HITS)
	bouncePipeline = pipelineOf(pipelineLayout, COMMON + LIGHT + BOUNCE)
	smoothPipeline = pipelineOf(pipelineLayout, COMMON + LIGHT + SMOOTH)
	showPipeline = pipelineOf(pipelineLayout, COMMON + LIGHT + SHOW)
	// every buffer a shader may read is there from the start
	var inscope blank: array<float4>
	resize(blank, 4)
	filled(entries, blank)
	filled(rays, blank)
	filled(walls, blank)
	filled(lights, blank)
	filled(surfaces, blank)
	filled(floors, blank)
	filled(grid, blank)
	sized(none, 1, 1)

// Records one step: a shader run for the first `width` by `height` pixels of `into`, which it
// writes, with `picture` as the picture it reads. It runs when send hands it to the device.
// How many rows of a picture are worked out in one piece, where every pixel follows `paths`
// paths of up to `bounces` steps. A graphics card that is kept busy by one piece of work for
// longer than the system allows it is taken away from the page, and with it everything drawn
// (in Windows after two seconds). So a picture that asks much is handed over in strips. A
// strip is not done before its slowest pixel is, however few pixels it has, so many thin
// strips take far longer than the picture in one piece: the strips are as large as leaves
// them a third of a second each on a fast card (stripWork, in pixels times paths times
// bounces), which a card several times slower still does in time. Whole groups of 8 rows, as
// the compute shaders work them.
var stripWork = 1000000000.0
def stripRows(width, height, paths, bounces: int) : int
	let each = float(max(width, 1)) * float(max(paths, 1)) * float(max(bounces, 1))
	return clamp(int(min(stripWork / each, 100000.0)) / 8 * 8, 8, max((height + 7) / 8 * 8, 8))

def private run(var pipeline: WGPUComputePipeline; var into: WGPUTextureView; var picture: WGPUTextureView; width, height: int; var told: Uniforms)
	told.row = 0
	runRows(pipeline, into, picture, width, height, told)

// run for `height` rows of the result, from row told.row on.
def private runRows(var pipeline: WGPUComputePipeline; var into: WGPUTextureView; var picture: WGPUTextureView; width, height: int; var told: Uniforms)
	if used == length(uniforms)
		push(uniforms, wgpu_create_buffer(device, uint64(typeinfo(sizeof type<Uniforms>)), WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst))
	unsafe
		wgpuQueueWriteBuffer(queue, uniforms[used], 0ul, addr(told), uint64(typeinfo(sizeof type<Uniforms>)))
	var inscope bound: array<WGPUBindGroupEntry>
	push(bound, wgpu_buffer_entry(0u, uniforms[used]))
	used ++
	for buffer, binding in [[WGPUBuffer entries.buffer; rays.buffer; walls.buffer; lights.buffer; surfaces.buffer; floors.buffer]], range(1, 7)
		push(bound, wgpu_buffer_entry(uint(binding), buffer))
	for view, binding in [[WGPUTextureView picture; into]], range(7, 9)
		var entry = WGPUBindGroupEntry()
		entry.binding = uint(binding)
		entry.textureView = view
		push(bound, entry)
	push(bound, wgpu_buffer_entry(9u, grid.buffer))
	let group = wgpu_create_bind_group(device, layout, bound)
	if encoder == null
		encoder = wgpuDeviceCreateCommandEncoder(device, null)
	let working = wgpuCommandEncoderBeginComputePass(encoder, null)
	wgpuComputePassEncoderSetPipeline(working, pipeline)
	wgpuComputePassEncoderSetBindGroup(working, 0u, group, 0ul, null)
	wgpuComputePassEncoderDispatchWorkgroups(working, uint((width + 7) / 8), uint((height + 7) / 8), 1u)
	wgpuComputePassEncoderEnd(working)
	wgpuComputePassEncoderRelease(working)
	wgpuBindGroupRelease(group)

// Hands the steps recorded since the last time to the device.
def private send
	if encoder == null
		return
	let commands = wgpuCommandEncoderFinish(encoder, null)
	unsafe
		wgpuQueueSubmit(queue, 1ul, addr(commands))
	wgpuCommandBufferRelease(commands)
	wgpuCommandEncoderRelease(encoder)
	encoder = null
	used = 0

// The entries of the tree, four vec4f each, as uploadEntries of test_local_gpu.das lays them out.
def cmpEntries(var data: array<float4>)
	if empty(data)
		resize(data, 4)
	filled(entries, data)

// The triangles of the flat surfaces, two vec4f each. Returns how many there are.
def cmpFlats(var data: array<float4>) : int
	let count = length(data) / FLAT_PIXELS
	if empty(data)
		resize(data, FLAT_PIXELS)
	filled(surfaces, data)
	return count

// Tests every direction of the cover test, two float4 each, and writes one pixel per direction
// into `into`, BATCH_WIDTH a row: one bit per height, set where the ray is stopped. Returns how
// many rows that takes. `into` has `room` rows; where that is too few nothing is written, and
// the caller comes again with a texture that has the rows. `into` is given up either way.
def cmpCover(var directions: array<float4>; entryCount, flatCount: int; var into: WGPUTexture; room: int) : int
	let count = length(directions) / 2
	let height = (count + BATCH_WIDTH - 1) / BATCH_WIDTH
	if count == 0 || height > room
		wgpuTextureRelease(into)
		return height
	// whole rows; the directions added to fill the last one look at no height at all
	resize(directions, height * BATCH_WIDTH * 2)
	filled(rays, directions)
	resize(directions, count * 2)
	var told: Uniforms
	told.count = entryCount
	told.surfaceCount = flatCount
	told.size = float2(float(BATCH_WIDTH), float(height))
	var view = wgpuTextureCreateView(into, null)
	run(coverPipeline, view, none.view, BATCH_WIDTH, height, told)
	send()
	wgpuTextureViewRelease(view)
	wgpuTextureRelease(into)
	return height

// Tests one ray against every entry and writes one pixel per entry into `into`, BATCH_WIDTH a
// row: red where the ray crosses the entry's cell and box, green where it crosses its wall as
// well. Returns how many rows that takes; `room` and `into` are as for cmpCover.
def cmpOne(origin, dir: float3; entryCount: int; var into: WGPUTexture; room: int) : int
	let height = (entryCount + BATCH_WIDTH - 1) / BATCH_WIDTH
	if entryCount == 0 || height > room
		wgpuTextureRelease(into)
		return height
	var told: Uniforms
	told.count = entryCount
	told.width = BATCH_WIDTH
	told.origin = float4(origin.x, origin.y, origin.z, 0.0)
	told.dir = float4(dir.x, dir.y, dir.z, 0.0)
	told.size = float2(float(BATCH_WIDTH), float(height))
	var view = wgpuTextureCreateView(into, null)
	run(hitsPipeline, view, none.view, BATCH_WIDTH, height, told)
	send()
	wgpuTextureViewRelease(view)
	wgpuTextureRelease(into)
	return height

// True when the stretch from a to a + d touches the box from low to high.
def private touches(a, d, low, high: float2) : bool
	var t0 = 0.0
	var t1 = 1.0
	for axis in range(2)
		let o = axis == 0 ? a.x : a.y
		let run = axis == 0 ? d.x : d.y
		let least = axis == 0 ? low.x : low.y
		let most = axis == 0 ? high.x : high.y
		if run == 0.0
			if o < least || o > most
				return false
		else
			let ta = (least - o) / run
			let tb = (most - o) / run
			t0 = max(t0, min(ta, tb))
			t1 = min(t1, max(ta, tb))
	return t0 <= t1

// The walls sorted into a grid of cells, as the shaders read it (see b_grid of COMMON). The
// grid lies over `area` (the least and the greatest x and y) and over every wall, with about
// twice as many cells as there are walls, as near to square as the map lets them be. A wall is
// listed in every cell it touches, and in those it only just misses: a cell counts as a little
// larger than it is, so that a ray which the shader finds in a cell by a hair has the wall there.
def private gridOf(area: float4; wallData: array<float4>; wallCount: int) : array<float4>
	var low = float2(area.x, area.y)
	var high = float2(area.z, area.w)
	for i in range(wallCount)
		let wall = wallData[i * WALL_PIXELS]
		low = min(low, min(wall.xy, wall.xy + wall.zw))
		high = max(high, max(wall.xy, wall.xy + wall.zw))
	low -= float2(4.0, 4.0)
	high += float2(4.0, 4.0)
	let across = high - low
	let wanted = clamp(wallCount * 2, 16, 4096)
	let nx = clamp(int(ceil(sqrt(float(wanted) * across.x / max(across.y, 1.0)))), 1, 96)
	let ny = clamp(int(ceil(float(wanted) / float(nx))), 1, 96)
	let size = float2(across.x / float(nx), across.y / float(ny))
	let spare = max(size.x, size.y) * 0.02 + 1.0
	// which walls each cell has: first as pairs of a cell and a wall, then cell after cell
	var inscope counts: array<int>
	resize(counts, nx * ny)
	var inscope pairs: array<int>
	for i in range(wallCount)
		let wall = wallData[i * WALL_PIXELS]
		let a = wall.xy
		let b = wall.xy + wall.zw
		let x0 = clamp(int(floor((min(a.x, b.x) - spare - low.x) / size.x)), 0, nx - 1)
		let x1 = clamp(int(floor((max(a.x, b.x) + spare - low.x) / size.x)), 0, nx - 1)
		let y0 = clamp(int(floor((min(a.y, b.y) - spare - low.y) / size.y)), 0, ny - 1)
		let y1 = clamp(int(floor((max(a.y, b.y) + spare - low.y) / size.y)), 0, ny - 1)
		for cy in range(y0, y1 + 1)
			for cx in range(x0, x1 + 1)
				let corner = low + float2(float(cx) * size.x, float(cy) * size.y)
				if touches(a, wall.zw, corner - float2(spare, spare), corner + size + float2(spare, spare))
					push(pairs, cy * nx + cx)
					push(pairs, i)
					counts[cy * nx + cx] ++
	var data: array<float4>
	resize(data, 2 + nx * ny + max(length(pairs) / 2, 1))
	data[0] = float4(low.x, low.y, size.x, size.y)
	data[1] = float4(float(nx), float(ny), 0.0, 0.0)
	var begins = 0
	for cell in range(nx * ny)
		data[2 + cell] = float4(float(begins), float(counts[cell]), 0.0, 0.0)
		begins += counts[cell]
		// from here on, how many of the cell's walls are in the list already
		counts[cell] = 0
	for k in range(length(pairs) / 2)
		let cell = pairs[k * 2]
		data[2 + nx * ny + int(data[2 + cell].x) + counts[cell]] = float4(float(pairs[k * 2 + 1]), 0.0, 0.0, 0.0)
		counts[cell] ++
	return <- data

// Works out the picture of the light and writes it into `into`, width by height pixels over
// `area` (the least and the greatest x and y), as tracePicture of test_local_gpu.das draws it,
// step for step. `into` is given up.
def cmpPicture(area: float4; var wallData: array<float4>; wallCount: int; var lightData: array<float4>; lightCount: int; var flatData: array<float4>; var floorData: array<float4>; width, height, samples, bounces, smoothing, fine: int; floor: float; var into: WGPUTexture)
	if empty(wallData)
		resize(wallData, WALL_PIXELS)
	if empty(lightData)
		resize(lightData, LIGHT_PIXELS)
	filled(walls, wallData)
	var inscope cells <- gridOf(area, wallData, wallCount)
	filled(grid, cells)
	filled(lights, lightData)
	let flatCount = cmpFlats(flatData)
	let floorCount = length(floorData) / FLAT_PIXELS
	if empty(floorData)
		resize(floorData, FLAT_PIXELS)
	filled(floors, floorData)
	let heldWidth = (width + 1) / 2
	let heldHeight = (height + 1) / 2
	sized(heldA, heldWidth, heldHeight)
	sized(heldB, heldWidth, heldHeight)
	var told: Uniforms
	told.area = area
	told.size = float2(float(heldWidth), float(heldHeight))
	told.held = told.size
	told.wallCount = wallCount
	told.lightCount = lightCount
	told.surfaceCount = flatCount
	told.floorCount = floorCount
	told.floor = floor
	told.far = length(float2(area.z - area.x, area.w - area.y)) * 2.0
	told.samples = clamp(samples * 2, 1, 1024)
	told.bounces = bounces > 0 ? clamp(bounces, 0, 16) : 0
	told.fine = clamp(fine, 1, MOST_FINE)
	// the texture that holds the light thrown back so far, and the one the next step writes
	var kept = heldA
	var next = heldB
	// without bounces nothing is thrown back: the first step runs with no source to throw any
	// light, which leaves its picture black
	var first = told
	if bounces <= 0
		first.lightCount = 0
	// in strips, each handed to the device by itself where there is more than one (see stripRows)
	let rows = stripRows(heldWidth, heldHeight, first.samples, first.bounces)
	var row = 0
	while row < heldHeight
		first.row = row
		runRows(bouncePipeline, kept.view, none.view, heldWidth, min(rows, heldHeight - row), first)
		if rows < heldHeight
			send()
		row += rows
	if bounces > 0
		let runs = clamp(smoothing, 0, MOST_SMOOTHING) - 1
		let far = runs + DIM_SMOOTHING
		for step in range(runs >= 0 ? far + 1 : 0)
			told.step = step < far ? 1 << step : 1
			told.dim = step >= runs ? 1 : 0
			run(smoothPipeline, next.view, kept.view, heldWidth, heldHeight, told)
			swap(kept, next)
	told.size = float2(float(width), float(height))
	var view = wgpuTextureCreateView(into, null)
	run(showPipeline, view, kept.view, width, height, told)
	send()
	wgpuTextureViewRelease(view)
	wgpuTextureRelease(into)
