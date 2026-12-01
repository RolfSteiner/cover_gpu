options gen2 = false
module webgpu_compute public

require math
require webgpu/webgpu_boost

// The ray tests and the picture of the light, worked out through a WebGPU device in compute
// shaders. What each shader does is said above it.
//
//  - The caller makes the device and hands it over (see cmpUse), and for every result names
//    the texture to write: a WebGPU program cannot wait for what it worked out, so nothing is
//    read back here. The result goes to a texture of a canvas, from which the caller reads it.
//  - A shader runs once per pixel of its result, in groups of 8 by 8 pixels, and writes the
//    pixel itself (see MAIN).
//  - What a shader reads of the map lies in storage buffers, one vec4f after the other.
//  - A pixel's place counts from the top left in WebGPU. The shaders of the picture count
//    from the bottom left, as the map of the picture is laid out, and turn the place over at
//    once (see spot).
//  - Every shader reads one block of numbers (U), the same buffers and the same picture,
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

// Rays are laid out in rows of this many.
let private BATCH_WIDTH = 1024

// How many vec4f a wall, a light source and a flat surface take in the buffers.
let private WALL_PIXELS = 4
let private LIGHT_PIXELS = 4
let private FLAT_PIXELS = 2

// Step 2 of the picture is asked for at most this many times; each run looks twice as far. The
// runs are counted in pixels of the picture: the first looks at the pixels next to each one.
// Step 2 works on a picture of half the size, where that is half a pixel, and bringing the
// light to the size of the picture (see SHOW) does what that run would: so one run fewer is
// made than was asked for, each looking as far on the map as it would in the picture.
let private MOST_SMOOTHING = 6

// After those runs, step 2 is run this many times more for the dim light only (see SMOOTH),
// each looking twice as far again, and then once more looking near.
let private DIM_SMOOTHING = 2

// Step 3 takes the light straight from the sources at this many places of a pixel's side at most.
let private MOST_FINE = 4

// What all shaders share: the entries, the flat surfaces, and the tests of a ray
// against them. A ray runs from o to o + d.
//  hitsBox     = the ray crosses a box that stands from heights.x up to heights.y
//  hitsWall    = the ray, seen from above, crosses the line of a wall, and where: `at` is 0 at
//                o and 1 at o + d. How high the ray is there, and whether the wall stands at
//                that height, is left to the caller.
//  hitsSurface = the ray passes through a flat surface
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

// True for a one-way wall that lets through what crosses it along d. `dir` is the wall's
// EDGE_DIRECTIONS value: 1 (left) and 2 (right) name the side of the wall from which it does
// not act, as Edge#orientPoint of Foundry tells the sides apart; 0 acts from both.
fn letsThrough(d: vec2f, wall: vec4f, dir: f32) -> bool \{
	let den = d.x * wall.w - d.y * wall.z;
	return (dir == 1.0 && den > 0.0) || (dir == 2.0 && den < 0.0);
\}

// 1 when the ray crosses the cell and the box of entry i, 2 when it crosses its wall as well,
// between the wall's bottom and its top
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

// True when a place on the map lies in a triangle, which is two vec4f of a buffer: its three
// corners (x and y of the first two, then of the third), then its height.
fn inTriangle(p: vec2f, one: vec4f, two: vec4f) -> bool \{
	let ab = one.zw - one.xy;
	let bc = two.xy - one.zw;
	let ca = one.xy - two.xy;
	let s1 = ab.x * (p.y - one.y) - ab.y * (p.x - one.x);
	let s2 = bc.x * (p.y - one.w) - bc.y * (p.x - one.z);
	let s3 = ca.x * (p.y - two.y) - ca.y * (p.x - two.x);
	return (s1 >= 0.0 && s2 >= 0.0 && s3 >= 0.0) || (s1 <= 0.0 && s2 <= 0.0 && s3 <= 0.0);
\}

// True when the ray passes through flat surface i, and where along it. A surface is a triangle
// lying level, two vec4f of b_surfaces (see inTriangle). A ray that sets off on the surface
// and goes up does not pass through it, and one that comes up to end on it does, as
// Scene#testSurfaceCollision of Foundry has it: the surface is the floor of what is above it.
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

// One pixel per direction of test_cover. A direction is a direction on the map, in which the
// target is seen from a lowest to a highest line of sight; between those two the lines of sight
// to the target fan out up and down. It is two vec4f of b_rays: where the look sets off (x, y,
// z) and how steeply the lowest line of sight runs, as an angle up from level; then how far the
// look runs on the map to reach the target (x, y), how steeply the highest line of sight runs,
// and how many rays are sent. The rays are spread evenly by angle from the lowest to the
// highest (the middle of as many equal parts), all from where the look sets off.
//
// What is written is one bit per ray, the lowest ray first: set when a wall or a flat surface
// stops that ray before it reaches the target. A wall stops it when the ray, seen from above,
// crosses the wall's line, from a side the wall acts from, and is no lower than the wall's
// bottom and no higher than its top where it crosses. Seen from above the rays of one direction
// are one and the same, so the walls are gone through once per direction, not once per ray.
let private COVER = "
fn shade(pos: vec4f) -> vec4f \{
	let pixel = vec2i(pos.xy);
	let one = b_rays.data[(pixel.y * BATCH + pixel.x) * 2];
	let two = b_rays.data[(pixel.y * BATCH + pixel.x) * 2 + 1];
	let o = one.xyz;
	let level = vec3f(two.xy, 0.0);
	let heights = i32(two.w);
	let slice = (two.z - one.w) / f32(max(heights, 1));
	// how far the look runs on the map to the target: a ray's rise over that run is its own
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

// One pixel per entry, for a single ray: red when the ray crosses the entry's cell and box,
// green when it crosses its wall as well.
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

// The picture of the light: one pixel per place of the map, as bright as the light that gets to
// the floor there, in the color of that light. The floor is not at one height all over the map.
// The ground lies level at the height u.floor, and above it there may be floors: triangles
// lying level, each at a height of its own, two vec4f of b_floors each (see inTriangle). The
// floor of a place is the highest of the floors over it, and the ground where there is none
// (see floorAt). So a place under a raised floor shows the light on that floor, not the light
// on the ground below it, and a place beside it shows the light on the ground. Light arrives
// straight from the sources, and after bouncing off walls and flat surfaces. A face of a wall
// scatters light to all sides, mirrors it, or does some of each (see BOUNCE).
//
// It is drawn in three steps, each a shader of its own (see cmpPicture). The first two work
// on a picture of half the width and half the height: the light that is thrown back lies soft
// on the floor, and a quarter of the pixels is a quarter of the work.
//  1. BOUNCE finds the light that is thrown back to the floor, by path tracing. It is
//     noisy: each pixel follows a handful of random paths.
//  2. SMOOTH takes the noise out by averaging each pixel with pixels around it, several
//     times over, each time looking twice as far. It never averages across a wall.
//  3. SHOW brings that light to the size of the picture, adds the light that comes
//     straight from the sources, which needs no smoothing, and writes the picture.
//
// LIGHT is what the three share. A wall is four vec4f of b_walls: its origin and
// direction on the map, then how it acts on light, the way Foundry's ClockwiseSweepPolygon
// reads an Edge:
//  - x, its EDGE_SENSE_TYPES value. A normal wall (20) stops light. A limited wall (10) stops
//    light that has crossed another limited wall on the same straight run. A proximity wall
//    (30) lets light through that sets off nearer to it than its threshold, a distance wall
//    (40) light that sets off farther away. Walls that do nothing to light are not in the list.
//  - y, its EDGE_DIRECTIONS value (see letsThrough);
//  - z, its threshold for light in map units; a proximity or distance wall without one acts
//    as a normal wall;
// then what its two faces are like: x and y say how metallic and how smooth its left face is,
// z and w the same for its right face, each from 0 to 1 (see BOUNCE for what they do).
// Left and right are the sides EDGE_DIRECTIONS names: the left face is the one a wall of
// direction "left" acts on. Last come its bottom and its top, between which it stops light,
// and the height up to which its faces throw light back (see BOUNCE).
// Light on its last run to a place sets off at its source. Along a path, a run is followed
// from the place it arrives at, and for the thresholds it counts as setting off there. The
// thresholds, the sides of a one-way wall and the cone of a source go by places on the map,
// whatever the heights, as they do in Foundry.
//
// A flat surface (see hitsSurface) stops light that passes through it.
//
// A light source is four vec4f of b_lights:
//  - x, y, then its reach and the reach of its bright light. Inside the bright reach it is 1
//    bright, outside as bright as its dim light is (below), and nothing beyond its reach; the
//    two steps are smoothed as Foundry's lighting shaders do it. A reach of 0 or less marks a
//    source without an end instead, which is 1 bright next to it and a half at the fourth
//    value away. How far a place is from a source counts with the difference in height;
//  - its color, and 1 when walls and surfaces act on it (0: it shines through all of them);
//  - the direction of the middle of its cone (x, y) and the cosine of half the cone's angle
//    (below -1: it shines all round), then how much the steps are smoothed, 0 to 1;
//  - its own radius, which Foundry adds to its distance from a proximity or distance wall
//    (Edge#applyThreshold), then how much light its dim light is, bright light being 1, then
//    1 for a source whose light is in the picture only as far as it is thrown back: what
//    comes straight from it is left out, for someone else to draw; and last its height.
//
// All of this is worked out in amounts of light. A pixel holds an amount of light to the power
// of 1 / GAMMA, the way a screen expects a picture: a pixel half as bright as another then
// also looks half as bright. More light than the brightest of a source (1) is written as 1.
let private LIGHT = "
const GAMMA = 2.2;
const LIMITED = 10.0;
const PROXIMITY = 30.0;

// the place of a pixel counted from the bottom left, as the shaders of the picture count it
fn spot(pos: vec4f) -> vec2f \{
	return vec2f(pos.x, u.size.y - pos.y);
\}

// a pixel of the picture that holds the light thrown back, by its place counted from the bottom left
fn heldAt(p: vec2i, rows: i32) -> vec3f \{
	return textureLoad(t_picture, vec2i(p.x, rows - 1 - p.y), 0).rgb;
\}

// how high the floor lies at a place on the map
fn floorAt(p: vec2f) -> f32 \{
	var z = u.floor;
	for (var i = 0; i < u.floorCount; i++) \{
		let two = floorsAt(1, i);
		if (two.z > z && inTriangle(p, floorsAt(0, i), two)) \{ z = two.z; \}
	\}
	return z;
\}

// the place a pixel of the picture shows, on the floor that is there; the picture has its first
// row at the bottom, the map has it at the top
fn placeOf(pixel: vec2f) -> vec3f \{
	let p = vec2f(mix(u.area.x, u.area.z, pixel.x / u.size.x), mix(u.area.w, u.area.y, pixel.y / u.size.y));
	return vec3f(p, floorAt(p));
\}

// an amount of light as a pixel holds it, and back
fn stored(light: vec3f) -> vec3f \{
	return pow(clamp(light, vec3f(0.0), vec3f(1.0)), vec3f(1.0 / GAMMA));
\}

fn unstored(kept: vec3f) -> vec3f \{
	return pow(kept, vec3f(GAMMA));
\}

// True when the wall lies between the two places. It is hitsWall with the wall half a map unit
// longer at both ends: the pixels lie in a grid, so the line between two of them can run
// exactly through the point where two walls meet, and would count as crossing neither.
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

// the next random number from 0 up to 1
fn chance(state: ptr<function, u32>) -> f32 \{
	*state = scramble(*state);
	return f32(*state >> 8u) / 16777216.0;
\}

// how far p is from the nearest point of the wall, on the map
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

// What wall i does to light on the run from o over d: 0 when the run does not cross it, passes
// under or over it, or the wall lets the light through, 1 when it stops the light, 2 when it
// is a limited wall. The light set off at `source` on the map, which was `margin` in radius;
// `forward` is false when the light runs from the end of the run to its start.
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

// true when the light of a source at `from`, `margin` in radius, gets to `to`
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

// The light source k sends straight to a place, and in `toward` the direction from the place
// to the source. A place on a wall or on a surface has the normal of the face it lies on, and
// gets nothing from a source behind that face; a place on the open floor has none (all 0), and
// takes light from wherever it comes. How flat the light falls on a face is left to the caller.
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

// Step 1: the light that is thrown back to each place of the floor. From the pixel's place,
// u.samples paths set off upwards, in directions spread evenly over the half ball above the
// floor (the whole fan is turned and tilted by a different amount for each pixel). A path runs
// to the first wall or flat surface that stops it and collects the light that point gets
// straight from the sources; then it leaves in a random direction, more likely near the normal
// of the face, and does the same at the next thing it meets, up to u.bounces times. A path that
// meets nothing has left for the sky, and one that comes down to the ground ends there.
//
// What a face does with light is told by how metallic and how smooth it is, as in the material
// of a renderer. All faces are of one brightness, BASE.
//  - A face that is not metallic scatters BASE of its light evenly to all sides, and mirrors
//    a little: PLAIN of what falls straight on it, and more the flatter the light falls.
//  - A metallic face scatters nothing and mirrors BASE of its light. Between 0 and 1 a face is
//    part the one, part the other.
//  - Smoothness is how sharp the mirror is. A face of smoothness 1 mirrors exactly; less
//    spreads the mirrored light around the mirrored direction, up to a quarter turn to every
//    side at 0, which no longer looks like a mirror at all.
// At a face the path goes on as mirrored or as scattered light, by chance in the shares the
// two have. The light the point gets straight from the sources counts by both. A flat surface
// is a face that is neither metallic nor smooth.
//
// A source is a point, and a path would have to leave a mirror exactly towards it to find the
// source in the mirror: the sharper the mirror, the fewer paths do, and the more light each of
// them brings. A few very bright paths among many dark ones are dots in the picture, which
// smoothing only spreads into blotches. So what a place sees of a source in a sharp mirror is
// not left to the paths. A face that spreads its light by less than SOFT counts as sharp:
//  - The light that comes from a source by one such face straight to the place is worked out
//    (see imaged): the source is mirrored at the wall, and the place gets its light when the
//    line from the place to the mirrored source passes the wall, on a part of it that throws
//    light back, with nothing in the way before or behind. A path that meets such a face first
//    adds nothing for the mirror there.
//  - Further along a path, where a source is seen in such a face from another wall or from
//    another mirror, the face is taken to spread its light by LATER: that light has been
//    thrown about once already, and how sharp it was is not seen in it.
//
// Because the walls have height, the light they throw back thins out by itself with the
// distance: a lit stretch of wall takes up less of what a place sees the farther away it is. A
// wall without a top would be lit, and throw light back, as high up as the light of a source
// carries. So each wall says up to what height its faces throw light back (the third value of
// its last pixel): above that a path that meets it ends, as if it had left for the sky.
//
// A place on the floor takes the light as something standing there would: from all sides alike.
let private BOUNCE = "
const TURN = 6.28318530718;
const HALF_TURN = 3.14159265359;
const GOLDEN = 0.61803399;
// how far off a face a path starts again, so that it does not meet the face it just left
const NUDGE = 0.05;
const BASE = 0.8;
const PLAIN = 0.04;
const SOFT = 0.5;
const LATER = 1.0;

// The share of mirrored light that leaves `off` away from the mirrored direction, for a mirror
// that spreads its light by `spread` to every side, both as angles: most in the mirrored
// direction itself, evenly less to nothing at `spread`. All directions together add up to 1.
fn mirrored(off: f32, spread: f32) -> f32 \{
	return max(0.0, 1.0 - off / spread) / (TURN * (1.0 - sin(spread) / spread));
\}

// the direction `tilt` away from n (an angle), `about` of the way round it (0 to 1)
fn tilted(n: vec3f, tilt: f32, about: f32) -> vec3f \{
	var s: vec3f;
	if (abs(n.z) < 0.9) \{ s = normalize(cross(n, vec3f(0.0, 0.0, 1.0))); \} else \{ s = normalize(cross(n, vec3f(1.0, 0.0, 0.0))); \}
	let t = cross(n, s);
	return normalize(n * cos(tilt) + (s * cos(TURN * about) + t * sin(TURN * about)) * sin(tilt));
\}

// how far a face of the given smoothness spreads the light it mirrors, as an angle
fn spreadOf(smoothness: f32) -> f32 \{
	return 1.5707963 * (1.0 - smoothness) * (1.0 - smoothness);
\}

// true when no wall but `own` and no flat surface stops a path on its way from one place to another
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

// The light a place gets from the sources by one sharp mirror each. A source seen in a mirror
// is seen where the source mirrored at the wall is, through the wall. The light is what the
// point of the wall on that line gets from the source, times the share the face mirrors at
// that angle; and it has thinned out as the light of a point does that is as far away as the
// whole way is, of which the wall is only part.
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
		// how steeply the path sets off: every height of the half ball is as likely as another
		let rise = fract(f32(s) * GOLDEN + lifted);
		let run = sqrt(1.0 - rise * rise);
		var org = place;
		var along = vec3f(cos(angle) * run, sin(angle) * run, rise);
		// what is left of a face's light by the time it has come back along the path
		var carried = 1.0;
		for (var b = 0; b < u.bounces; b++) \{
			let d = along * u.far;
			// the nearest wall that stops the path outright, and the two nearest limited walls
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
			// the second limited wall stops the path as a normal wall would
			if (second < best) \{
				best = second;
				hit = secondHit;
			\}
			// a flat surface that is nearer than that wall
			var level = false;
			for (var i = 0; i < u.surfaceCount; i++) \{
				var at: f32;
				if (hitsSurface(org, d, i, &at) && at < best) \{
					best = at;
					level = true;
				\}
			\}
			// down on the ground, or off to the sky
			if (d.z < 0.0 && (u.floor - org.z) / d.z < best) \{ break; \}
			if ((hit < 0 && !level) || best > 1.0) \{ break; \}
			// the face the path arrived on, and what that face is like
			var normal = vec3f(0.0, 0.0, 1.0);
			if (along.z > 0.0) \{ normal = vec3f(0.0, 0.0, -1.0); \}
			var face = vec2f(0.0);
			if (!level) \{
				let wall = wallsAt(0, hit);
				// higher up than the wall throws light back
				if (org.z + d.z * best > wallsAt(3, hit).z) \{ break; \}
				normal = vec3f(normalize(vec2f(-wall.w, wall.z)), 0.0);
				if (dot(normal, along) > 0.0) \{ normal = -normal; \}
				let faces = wallsAt(2, hit);
				face = faces.zw;
				if (along.x * wall.w - along.y * wall.z < 0.0) \{ face = faces.xy; \}
			\}
			// the shares of the light it mirrors and scatters, at the angle the path left it by
			let steep = clamp(-dot(normal, along), 0.0, 1.0);
			let straight = mix(PLAIN, BASE, face.x);
			let shiny = straight + (1.0 - straight) * pow(1.0 - steep, 5.0);
			let matt = BASE * (1.0 - face.x) * (1.0 - shiny);
			let spread = spreadOf(face.y);
			// what a sharp mirror shows of the sources: worked out for the first face of a path
			// (see imaged), and softened from there on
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
				// mirrored: off the mirrored direction more often by little than by much, as
				// `mirrored` has it
				let off = spread * (0.5 - sin(asin(1.0 - 2.0 * chance(&state)) / 3.0));
				along = tilted(mirror, off, chance(&state));
				// what would leave into the face leaves as far above it
				if (dot(along, normal) < 0.0) \{ along -= 2.0 * dot(along, normal) * normal; \}
			\} else \{
				let tilt = asin(sqrt(chance(&state)));
				// scattered: more often near the normal, as much as the face shows of itself
				along = tilted(normal, tilt, chance(&state));
			\}
			carried *= shiny + matt;
			if (carried <= 0.0) \{ break; \}
		\}
	\}
	return vec4f(stored(TURN * bounced / f32(u.samples) + imaged(place)), 1.0);
\}
"

// Step 2, run several times: each pixel of t_picture averaged with the pixels u.step and
// 2 * u.step away from it in every direction, the nearer ones counting for more. A pixel on
// the far side of a wall that stands on the floor is left out, so light never seeps through
// such a wall, and so is a pixel whose floor lies at another height: the light on a raised
// floor is not the light on the ground beside it.
//
// Where little light is thrown back, few of a pixel's paths find any of it, so that the little
// there is comes out in spots; and a pixel holds light to the power of 1 / GAMMA, which shows
// faint light, and its spots, far brighter than it is. So after the runs that were asked for,
// further runs go on smoothing where the light is dim (u.dim): a pixel whose averaged light is
// below DIM_LOW takes the average, one above DIM_HIGH keeps what it had, and in between it
// takes part of each. Light that is bright enough to show how it lies stays as sharp as it was.
// A run that looks far leaves its own marks where a wall ends, since of two pixels next to each
// other one may be averaged with what lies past the wall and the other not; the last of these
// runs look near again and take those marks out.
//
// A pixel is averaged with pixels at most 2 * u.step away, so only a wall that reaches into that
// neighbourhood can lie between it and one of them. Those walls are picked out once per pixel
// (up to MOST_NEARBY of them; with more, every wall is gone through as before), and each of the
// pixels around is tested against them alone.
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
	// the walls that stand at this height and reach into the neighbourhood of the pixel; a wall
	// counts as half a map unit longer at both ends (see parts)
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

// Step 3: the light t_picture holds for the pixel's place, and the light that place gets
// straight from the sources, but for those that say theirs is left out.
//
// t_picture is smaller than the picture, u.held pixels in size over the same area. The light
// it holds for a place is that of the four of its pixels round the place, each counting for
// more the nearer it is (see thrownBack). As in step 2, a pixel on the far side of a wall or on
// a floor at another height is left out; a place for which all four are, gets none.
//
// That light ends at sharp edges: where a wall's shadow begins, and where a source's reach
// ends. A pixel that such an edge runs through is neither lit nor dark, so the light is taken
// at u.fine by u.fine places spread evenly over the pixel and averaged; with 1 it is taken at
// the middle of the pixel only, and edges come out in steps.
let private SHOW = "
const MOST_BESIDE = 16;

// the light thrown back to the place a pixel of the picture shows
fn thrownBack(pixel: vec2f) -> vec3f \{
	let here = placeOf(pixel);
	let at = pixel / u.size * u.held - 0.5;
	let base = vec2i(floor(at));
	let part = at - vec2f(base);
	// the walls that stand at this height and reach as far as those four pixels do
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
	// less than one step of a pixel's range of noise hides the steps in a slow fade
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

// The entries of the tree, four vec4f each, as entryData of test_local_gpu.das lays them out.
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
// `area` (the least and the greatest x and y), in the three steps LIGHT describes. walls, lights
// and flats are as the shaders read them; the first wallCount walls and lightCount sources take
// part, and every triangle of flats. The light that is thrown back is worked out into one of two
// textures of half the width and half the height of the picture, smoothed from one into the
// other, and the last of them goes into the picture. The ground lies at the height `floor`, and
// the triangles of `floors` are the floors above it. `into` is given up.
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
