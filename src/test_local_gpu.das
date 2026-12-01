options gen2 = false
// These two let collect() below reclaim memory the script no longer uses.
options persistent_heap
options gc

require daslib/json
require daslib/json_boost
require daslib/math
require daslib/math_boost
require daslib/safe_addr
require opengl/opengl_boost
require sight
require view3d
require isometric
require webgpu_compute
require cpu_cast
require webgpu

// Tests of rays against the walls of a map, a cover test and a path tracer for the map's light,
// where every test of a ray against the walls runs on the graphics card through WebGL 2.
//
// The map has height. A wall stands upright on its line on the map, from its bottom to its top,
// and stops what meets it in between; a wall that names neither is as high and as deep as the
// map goes. Besides walls there are flat surfaces: floors, ceilings and roofs, each lying level
// at one height over an area of the map (see readScene). x and y are places on the map, z is the
// height, all three in map units.
//
// How the work is split:
//  - The tree is flattened into a list of entries, one per object of every cell, in the order
//    the tree is walked: a cell's own objects, then each of its child cells. The list is
//    uploaded as a texture (see uploadEntries).
//  - The rays of one step are uploaded as a second texture, and one draw call tests every ray
//    against every entry: a fragment shader runs once per ray and writes what that ray meets
//    (see castRays and castCover). test() has one ray only, so there the shader runs once per
//    entry and writes whether the ray crosses its box and its wall (see castOne).
//  - What comes back is read with glReadPixels. Everything that is not a ray-against-walls
//    test stays in this script: reading the tree, choosing the rays, trimming walls to their
//    visible part (visibleEnd), and putting the results together.
//
// Besides these there is what needs no graphics card, each in a file of its own, with the
// functions a caller reaches them by at the end of this file: single lines of sight through
// the map and what is seen in mirrors (sight.das), the scene in perspective (view3d.das) and
// the outlines of the scene looked at from the side (isometric.das).
//
// A ray, the cover test and the picture of the light can be drawn with WebGPU instead of
// WebGL, in compute shaders (webgpu_compute.das). The functions whose names begin with wgpu_,
// at the end of this file, are the way to them. The answers are the same. What differs is that a
// WebGPU program cannot wait for what it drew: such a function draws into a texture the caller
// names and returns, the caller reads the pixels, and a second function makes the answer of them.
//
// test_light_adaptive can also draw a picture of the light, found by path tracing, onto the
// canvas of the WebGL context, and trace_lights draws such a picture for any number of light
// sources (see tracePicture). That picture never leaves the graphics card.
//
// A wall may say how it acts on what meets it (see wallOf). test_cover counts the walls and the
// surfaces that stop movement only, and trace_lights follows what each wall does to light and
// how each of its faces throws it back. Every other function works on every wall of the tree,
// whatever it says, and on no surface.
//
// WebGL has no way to create a context from inside the library, so the caller does it: before
// the first call, JavaScript creates a WebGL 2 context on a canvas and makes it current for
// this module (see test_local_gpu_api.js). Without a current context every function here fails.

// Rays are laid out in rows of this many.
let BATCH_WIDTH = 1024

// The bottom of a wall that names none is this far down, its top this far up.
let BIG = 1000000000.0

// test_cover sends this many rays up and down in one direction at most: one bit each of what
// comes back.
let MOST_HEIGHTS = 24

// Vertex stage of every program: one triangle that covers the whole target, so that the
// fragment stage runs once per pixel.
let VERTEX_SOURCE = "#version 300 es
void main() \{
	vec2 corner = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));
	gl_Position = vec4(corner * 2.0 - 1.0, 0.0, 1.0);
\}
"

// What all fragment stages share: the entries, the flat surfaces, and the tests of a ray
// against them. A ray runs from o to o + d.
//  hitsBox     = the ray crosses a box that stands from heights.x up to heights.y
//  hitsWall    = the ray, seen from above, crosses the line of a wall, and where: `at` is 0 at
//                o and 1 at o + d. How high the ray is there, and whether the wall stands at
//                that height, is left to the caller.
//  hitsSurface = the ray passes through a flat surface
let COMMON_SOURCE = "#version 300 es
precision highp float;
precision highp int;
precision highp sampler2D;
uniform sampler2D u_entries;
uniform int u_count;
uniform sampler2D u_surfaces;
uniform int u_surfaceCount;
out vec4 o_color;
const float BIG = 1.0e9;

bool slab(float o, float d, float lo, float hi, inout float tmin, inout float tmax) \{
	if (d == 0.0) \{
		return o >= lo && o <= hi;
	\}
	float inv = 1.0 / d;
	float t0 = (lo - o) * inv;
	float t1 = (hi - o) * inv;
	tmin = max(tmin, min(t0, t1));
	tmax = min(tmax, max(t0, t1));
	return true;
\}

bool hitsBox(vec3 o, vec3 d, vec4 box, vec2 heights) \{
	float tmin = 0.0;
	float tmax = 1.0;
	if (!slab(o.x, d.x, box.x, box.z, tmin, tmax)) return false;
	if (!slab(o.y, d.y, box.y, box.w, tmin, tmax)) return false;
	if (!slab(o.z, d.z, heights.x, heights.y, tmin, tmax)) return false;
	return tmin < tmax;
\}

bool hitsWall(vec3 o, vec3 d, vec4 wall, out float at) \{
	vec2 w = wall.xy - o.xy;
	float den = d.x * wall.w - d.y * wall.z;
	at = 0.0;
	if (den == 0.0) return false;
	float t = w.x * wall.w - w.y * wall.z;
	float u = w.x * d.y - w.y * d.x;
	at = t / den;
	if (den > 0.0) return t >= 0.0 && t <= den && u >= 0.0 && u <= den;
	return t <= 0.0 && t >= den && u <= 0.0 && u >= den;
\}

// True for a one-way wall that lets through what crosses it along d. `dir` is the wall's
// EDGE_DIRECTIONS value: 1 (left) and 2 (right) name the side of the wall from which it does
// not act, as Edge#orientPoint of Foundry tells the sides apart; 0 acts from both.
bool letsThrough(vec2 d, vec4 wall, float dir) \{
	float den = d.x * wall.w - d.y * wall.z;
	return (dir == 1.0 && den > 0.0) || (dir == 2.0 && den < 0.0);
\}

// 1 when the ray crosses the cell and the box of entry i, 2 when it crosses its wall as well,
// between the wall's bottom and its top
int hitsEntry(vec3 o, vec3 d, int i, out float at) \{
	at = 0.0;
	if (!hitsBox(o, d, texelFetch(u_entries, ivec2(0, i), 0), vec2(-BIG, BIG))) return 0;
	vec4 more = texelFetch(u_entries, ivec2(3, i), 0);
	if (!hitsBox(o, d, texelFetch(u_entries, ivec2(1, i), 0), more.yz)) return 0;
	if (!hitsWall(o, d, texelFetch(u_entries, ivec2(2, i), 0), at)) return 1;
	float z = o.z + d.z * at;
	return z >= more.y && z <= more.z ? 2 : 1;
\}

// True when a place on the map lies in a triangle, which is two pixels of a texture: its three
// corners (x and y of the first two, then of the third), then its height.
bool inTriangle(vec2 p, vec4 one, vec4 two) \{
	vec2 ab = one.zw - one.xy;
	vec2 bc = two.xy - one.zw;
	vec2 ca = one.xy - two.xy;
	float s1 = ab.x * (p.y - one.y) - ab.y * (p.x - one.x);
	float s2 = bc.x * (p.y - one.w) - bc.y * (p.x - one.z);
	float s3 = ca.x * (p.y - two.y) - ca.y * (p.x - two.x);
	return (s1 >= 0.0 && s2 >= 0.0 && s3 >= 0.0) || (s1 <= 0.0 && s2 <= 0.0 && s3 <= 0.0);
\}

// True when the ray passes through flat surface i, and where along it. A surface is a triangle
// lying level, two pixels of u_surfaces (see inTriangle). A ray that sets off on the surface
// and goes up does not pass through it, and one that comes up to end on it does, as
// Scene#testSurfaceCollision of Foundry has it: the surface is the floor of what is above it.
bool hitsSurface(vec3 o, vec3 d, int i, out float at) \{
	at = 0.0;
	vec4 one = texelFetch(u_surfaces, ivec2(0, i), 0);
	vec4 two = texelFetch(u_surfaces, ivec2(1, i), 0);
	float z = two.z;
	if (!(z > min(o.z, o.z + d.z) && z <= max(o.z, o.z + d.z))) return false;
	at = (z - o.z) / d.z;
	return inTriangle(o.xy + d.xy * at, one, two);
\}
"

// One pixel per ray: the number of the entry whose wall the ray meets first, counted from 1,
// in the first three bytes; 0 when it meets none. Of two walls met equally early the earlier
// entry wins. The rays lie level, all at the height u_z, and meet the walls that stand at that
// height. With u_oneWay set, a one-way wall crossed from the side it does not act from is not
// met.
let NEAREST_SOURCE = "
uniform sampler2D u_rays;
uniform float u_z;
uniform int u_oneWay;
void main() \{
	vec4 ray = texelFetch(u_rays, ivec2(gl_FragCoord.xy), 0);
	vec3 o = vec3(ray.xy, u_z);
	vec3 d = vec3(ray.zw, 0.0);
	int best = 0;
	float bestAt = 2.0;
	for (int i = 0; i < u_count; i++) \{
		float at;
		if (hitsEntry(o, d, i, at) == 2 && at < bestAt) \{
			if (u_oneWay != 0 && letsThrough(d.xy, texelFetch(u_entries, ivec2(2, i), 0), texelFetch(u_entries, ivec2(3, i), 0).x)) continue;
			bestAt = at;
			best = i + 1;
		\}
	\}
	o_color = vec4(float(best & 255), float((best >> 8) & 255), float((best >> 16) & 255), 255.0) / 255.0;
\}
"

// One pixel per direction of test_cover. A direction is a direction on the map, in which the
// target is seen from a lowest to a highest line of sight; between those two the lines of sight
// to the target fan out up and down. It is two pixels of u_rays: where the look sets off (x, y,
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
let COVER_SOURCE = "
uniform sampler2D u_rays;
void main() \{
	ivec2 pixel = ivec2(gl_FragCoord.xy);
	vec4 one = texelFetch(u_rays, ivec2(pixel.x * 2, pixel.y), 0);
	vec4 two = texelFetch(u_rays, ivec2(pixel.x * 2 + 1, pixel.y), 0);
	vec3 o = one.xyz;
	vec3 level = vec3(two.xy, 0.0);
	int heights = int(two.w);
	float slice = (two.z - one.w) / float(max(heights, 1));
	// how far the look runs on the map to the target: a ray's rise over that run is its own
	float far = length(two.xy);
	int mask = 0;
	for (int i = 0; i < u_count; i++) \{
		if (!hitsBox(o, level, texelFetch(u_entries, ivec2(0, i), 0), vec2(-BIG, BIG))) continue;
		if (!hitsBox(o, level, texelFetch(u_entries, ivec2(1, i), 0), vec2(-BIG, BIG))) continue;
		vec4 wall = texelFetch(u_entries, ivec2(2, i), 0);
		float at;
		if (!hitsWall(o, level, wall, at)) continue;
		vec4 more = texelFetch(u_entries, ivec2(3, i), 0);
		if (letsThrough(level.xy, wall, more.x)) continue;
		for (int j = 0; j < heights; j++) \{
			float z = o.z + tan(one.w + slice * (float(j) + 0.5)) * far * at;
			if (z >= more.y && z <= more.z) mask |= 1 << j;
		\}
	\}
	for (int i = 0; i < u_surfaceCount; i++) \{
		for (int j = 0; j < heights; j++) \{
			float at;
			if (hitsSurface(o, vec3(two.xy, tan(one.w + slice * (float(j) + 0.5)) * far), i, at)) mask |= 1 << j;
		\}
	\}
	o_color = vec4(float(mask & 255), float((mask >> 8) & 255), float((mask >> 16) & 255), 255.0) / 255.0;
\}
"

// One pixel per entry, for a single ray: red when the ray crosses the entry's cell and box,
// green when it crosses its wall as well.
let HITS_SOURCE = "
uniform vec3 u_origin;
uniform vec3 u_dir;
uniform int u_width;
void main() \{
	ivec2 pixel = ivec2(gl_FragCoord.xy);
	int i = pixel.y * u_width + pixel.x;
	float at;
	int hit = i < u_count ? hitsEntry(u_origin, u_dir, i, at) : 0;
	o_color = vec4(hit >= 1 ? 1.0 : 0.0, hit == 2 ? 1.0 : 0.0, 0.0, 1.0);
\}
"

// The picture of the light: one pixel per place of the map, as bright as the light that gets to
// the floor there, in the color of that light. The floor is not at one height all over the map.
// The ground lies level at the height u_floor, and above it there may be floors: triangles
// lying level, each at a height of its own, two pixels of u_floors each (see inTriangle). The
// floor of a place is the highest of the floors over it, and the ground where there is none
// (see floorAt). So a place under a raised floor shows the light on that floor, not the light
// on the ground below it, and a place beside it shows the light on the ground. Light arrives
// straight from the sources, and after bouncing off walls and flat surfaces. A face of a wall
// scatters light to all sides, mirrors it, or does some of each (see BOUNCE_SOURCE).
//
// It is drawn in three steps, each a program of its own (see tracePicture). The first two work
// on a picture of half the width and half the height: the light that is thrown back lies soft
// on the floor, and a quarter of the pixels is a quarter of the work.
//  1. BOUNCE_SOURCE finds the light that is thrown back to the floor, by path tracing. It is
//     noisy: each pixel follows a handful of random paths.
//  2. SMOOTH_SOURCE takes the noise out by averaging each pixel with pixels around it, several
//     times over, each time looking twice as far. It never averages across a wall.
//  3. SHOW_SOURCE brings that light to the size of the picture, adds the light that comes
//     straight from the sources, which needs no smoothing, and writes the picture.
//
// LIGHT_SOURCE is what the three share. A wall is four pixels of u_walls: its origin and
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
// z and w the same for its right face, each from 0 to 1 (see BOUNCE_SOURCE for what they do).
// Left and right are the sides EDGE_DIRECTIONS names: the left face is the one a wall of
// direction "left" acts on. Last come its bottom and its top, between which it stops light,
// and the height up to which its faces throw light back (see BOUNCE_SOURCE).
// Light on its last run to a place sets off at its source. Along a path, a run is followed
// from the place it arrives at, and for the thresholds it counts as setting off there. The
// thresholds, the sides of a one-way wall and the cone of a source go by places on the map,
// whatever the heights, as they do in Foundry.
//
// A flat surface (see hitsSurface) stops light that passes through it.
//
// A light source is four pixels of u_lights:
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
let LIGHT_SOURCE = "
uniform sampler2D u_walls;
uniform int u_wallCount;
uniform sampler2D u_lights;
uniform int u_lightCount;
uniform vec4 u_area;
uniform vec2 u_size;
uniform float u_floor;
uniform sampler2D u_floors;
uniform int u_floorCount;
const float GAMMA = 2.2;
const float LIMITED = 10.0;
const float PROXIMITY = 30.0;

// how high the floor lies at a place on the map
float floorAt(vec2 p) \{
	float z = u_floor;
	for (int i = 0; i < u_floorCount; i++) \{
		vec4 two = texelFetch(u_floors, ivec2(1, i), 0);
		if (two.z > z && inTriangle(p, texelFetch(u_floors, ivec2(0, i), 0), two)) z = two.z;
	\}
	return z;
\}

// the place a pixel of the picture shows, on the floor that is there; the picture has its first
// row at the bottom, the map has it at the top
vec3 placeOf(vec2 pixel) \{
	vec2 p = vec2(mix(u_area.x, u_area.z, pixel.x / u_size.x), mix(u_area.w, u_area.y, pixel.y / u_size.y));
	return vec3(p, floorAt(p));
\}

// an amount of light as a pixel holds it, and back
vec3 stored(vec3 light) \{
	return pow(clamp(light, 0.0, 1.0), vec3(1.0 / GAMMA));
\}

vec3 unstored(vec3 held) \{
	return pow(held, vec3(GAMMA));
\}

// True when the wall lies between the two places. It is hitsWall with the wall half a map unit
// longer at both ends: the pixels lie in a grid, so the line between two of them can run
// exactly through the point where two walls meet, and would count as crossing neither.
bool parts(vec2 from, vec2 to, vec4 wall) \{
	vec2 d = to - from;
	vec2 w = wall.xy - from;
	float den = d.x * wall.w - d.y * wall.z;
	if (den == 0.0) return false;
	float t = (w.x * wall.w - w.y * wall.z) / den;
	float u = (w.x * d.y - w.y * d.x) / den;
	float spare = 0.5 / max(length(wall.zw), 0.001);
	return t >= 0.0 && t <= 1.0 && u >= -spare && u <= 1.0 + spare;
\}

uint scramble(uint v) \{
	v = v * 747796405u + 2891336453u;
	uint w = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
	return (w >> 22u) ^ w;
\}

// the next random number from 0 up to 1
float chance(inout uint state) \{
	state = scramble(state);
	return float(state >> 8u) / 16777216.0;
\}

// how far p is from the nearest point of the wall, on the map
float offWall(vec2 p, vec4 wall) \{
	vec2 v = p - wall.xy;
	float along = clamp(dot(v, wall.zw) / max(dot(wall.zw, wall.zw), 0.000001), 0.0, 1.0);
	return length(v - wall.zw * along);
\}

// What wall i does to light on the run from o over d: 0 when the run does not cross it, passes
// under or over it, or the wall lets the light through, 1 when it stops the light, 2 when it
// is a limited wall. The light set off at `source` on the map, which was `margin` in radius;
// `forward` is false when the light runs from the end of the run to its start.
int meets(vec3 o, vec3 d, int i, vec2 source, float margin, bool forward, out float at, out vec4 wall) \{
	wall = texelFetch(u_walls, ivec2(0, i), 0);
	if (!hitsWall(o, d, wall, at)) return 0;
	vec4 stands = texelFetch(u_walls, ivec2(3, i), 0);
	float z = o.z + d.z * at;
	if (z < stands.x || z > stands.y) return 0;
	vec4 acts = texelFetch(u_walls, ivec2(1, i), 0);
	if (letsThrough(forward ? d.xy : -d.xy, wall, acts.y)) return 0;
	if (acts.x >= PROXIMITY && acts.z > 0.0) \{
		float apart = offWall(source, wall);
		if (acts.x == PROXIMITY ? max(apart - margin, 0.0) < acts.z : apart + margin > acts.z) return 0;
	\}
	return acts.x == LIMITED ? 2 : 1;
\}

// true when the light of a source at `from`, `margin` in radius, gets to `to`
bool reaches(vec3 from, vec3 to, float margin) \{
	bool clear = true;
	int limited = 0;
	for (int i = 0; i < u_wallCount; i++) \{
		float at;
		vec4 wall;
		int met = meets(from, to - from, i, from.xy, margin, true, at, wall);
		if (met == 2) limited++;
		if (met == 1 || limited > 1) \{
			clear = false;
			break;
		\}
	\}
	if (!clear) return false;
	for (int i = 0; i < u_surfaceCount; i++) \{
		float at;
		if (hitsSurface(from, to - from, i, at)) \{
			clear = false;
			break;
		\}
	\}
	return clear;
\}

// The light source k sends straight to a place, and in `toward` the direction from the place
// to the source. A place on a wall or on a surface has the normal of the face it lies on, and
// gets nothing from a source behind that face; a place on the open floor has none (all 0), and
// takes light from wherever it comes. How flat the light falls on a face is left to the caller.
vec3 arriving(int k, vec3 place, vec3 normal, out vec3 toward) \{
	vec4 where = texelFetch(u_lights, ivec2(0, k), 0);
	vec4 cone = texelFetch(u_lights, ivec2(2, k), 0);
	vec4 more = texelFetch(u_lights, ivec2(3, k), 0);
	vec3 source = vec3(where.xy, more.w);
	vec3 toLight = source - place;
	float apart = length(toLight);
	toward = apart > 0.0 ? toLight / apart : vec3(0.0);
	if (normal != vec3(0.0) && dot(normal, toward) <= 0.0) return vec3(0.0);
	float power;
	if (where.z > 0.0) \{
		if (apart >= where.z) return vec3(0.0);
		float away = apart / where.z;
		float ratio = clamp(where.w / where.z, 0.0, 1.0);
		float soft = cone.w * 0.7;
		power = mix(1.0, more.y, smoothstep(ratio * (0.99 - soft), clamp(ratio * (1.01 + soft), 0.0001, 1.0), away));
		if (cone.w != 0.0) power *= 1.0 - smoothstep(1.0 - cone.w, 1.0, away);
	\} else \{
		float away = apart / where.w;
		power = 1.0 / (1.0 + away * away);
	\}
	float level = length(toLight.xy);
	if (cone.z >= -1.0 && level > 0.0 && dot(-toLight.xy / level, cone.xy) < cone.z) return vec3(0.0);
	vec4 tint = texelFetch(u_lights, ivec2(1, k), 0);
	if (tint.w != 0.0 && !reaches(source, place, more.x)) return vec3(0.0);
	return tint.rgb * power;
\}
"

// Step 1: the light that is thrown back to each place of the floor. From the pixel's place,
// u_samples paths set off upwards, in directions spread evenly over the half ball above the
// floor (the whole fan is turned and tilted by a different amount for each pixel). A path runs
// to the first wall or flat surface that stops it and collects the light that point gets
// straight from the sources; then it leaves in a random direction, more likely near the normal
// of the face, and does the same at the next thing it meets, up to u_bounces times. A path that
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
let BOUNCE_SOURCE = "
uniform float u_far;
uniform int u_samples;
uniform int u_bounces;
const float TURN = 6.28318530718;
const float HALF_TURN = 3.14159265359;
const float GOLDEN = 0.61803399;
// how far off a face a path starts again, so that it does not meet the face it just left
const float NUDGE = 0.05;
const float BASE = 0.8;
const float PLAIN = 0.04;
const float SOFT = 0.5;
const float LATER = 1.0;

// The share of mirrored light that leaves `off` away from the mirrored direction, for a mirror
// that spreads its light by `spread` to every side, both as angles: most in the mirrored
// direction itself, evenly less to nothing at `spread`. All directions together add up to 1.
float mirrored(float off, float spread) \{
	return max(0.0, 1.0 - off / spread) / (TURN * (1.0 - sin(spread) / spread));
\}

// two directions at right angles to n and to each other
void beside(vec3 n, out vec3 s, out vec3 t) \{
	s = normalize(abs(n.z) < 0.9 ? cross(n, vec3(0.0, 0.0, 1.0)) : cross(n, vec3(1.0, 0.0, 0.0)));
	t = cross(n, s);
\}

// the direction `tilt` away from n (an angle), `about` of the way round it (0 to 1)
vec3 tilted(vec3 n, float tilt, float about) \{
	vec3 s;
	vec3 t;
	beside(n, s, t);
	return normalize(n * cos(tilt) + (s * cos(TURN * about) + t * sin(TURN * about)) * sin(tilt));
\}

// how far a face of the given smoothness spreads the light it mirrors, as an angle
float spreadOf(float smoothness) \{
	return 1.5707963 * (1.0 - smoothness) * (1.0 - smoothness);
\}

// true when no wall but `own` and no flat surface stops a path on its way from one place to another
bool open(vec3 from, vec3 to, int own) \{
	bool clear = true;
	int limited = 0;
	for (int i = 0; i < u_wallCount; i++) \{
		if (i == own) continue;
		float at;
		vec4 wall;
		int met = meets(from, to - from, i, from.xy, 0.0, false, at, wall);
		if (met == 2) limited++;
		if (met == 1 || limited > 1) \{
			clear = false;
			break;
		\}
	\}
	if (!clear) return false;
	for (int i = 0; i < u_surfaceCount; i++) \{
		float at;
		if (hitsSurface(from, to - from, i, at)) \{
			clear = false;
			break;
		\}
	\}
	return clear;
\}

// The light a place gets from the sources by one sharp mirror each. A source seen in a mirror
// is seen where the source mirrored at the wall is, through the wall. The light is what the
// point of the wall on that line gets from the source, times the share the face mirrors at
// that angle; and it has thinned out as the light of a point does that is as far away as the
// whole way is, of which the wall is only part.
vec3 imaged(vec3 place) \{
	vec3 sum = vec3(0.0);
	for (int i = 0; i < u_wallCount; i++) \{
		vec4 faces = texelFetch(u_walls, ivec2(2, i), 0);
		if (min(spreadOf(faces.y), spreadOf(faces.w)) >= SOFT) continue;
		vec4 wall = texelFetch(u_walls, ivec2(0, i), 0);
		vec4 stands = texelFetch(u_walls, ivec2(3, i), 0);
		float long2 = dot(wall.zw, wall.zw);
		if (long2 <= 0.0) continue;
		for (int k = 0; k < u_lightCount; k++) \{
			vec4 where = texelFetch(u_lights, ivec2(0, k), 0);
			vec2 foot = wall.xy + wall.zw * dot(where.xy - wall.xy, wall.zw) / long2;
			vec3 d = vec3(2.0 * foot - where.xy, texelFetch(u_lights, ivec2(3, k), 0).w) - place;
			float at;
			if (!hitsWall(place, d, wall, at) || at <= 0.0 || at >= 1.0) continue;
			vec3 point = place + d * at;
			if (point.z < stands.x || point.z > min(stands.y, stands.z)) continue;
			vec3 along = normalize(d);
			vec2 face = along.x * wall.w - along.y * wall.z < 0.0 ? faces.xy : faces.zw;
			if (spreadOf(face.y) >= SOFT) continue;
			vec3 normal = vec3(normalize(vec2(-wall.w, wall.z)), 0.0);
			if (dot(normal, along) > 0.0) normal = -normal;
			if (!open(place, point, i)) continue;
			vec3 toward;
			vec3 light = arriving(k, point + normal * NUDGE, normal, toward);
			float straight = mix(PLAIN, BASE, face.x);
			float shiny = straight + (1.0 - straight) * pow(1.0 - clamp(-dot(normal, along), 0.0, 1.0), 5.0);
			sum += shiny * light * (1.0 - at) * (1.0 - at);
		\}
	\}
	return sum;
\}

void main() \{
	vec2 pixel = gl_FragCoord.xy;
	vec3 place = placeOf(pixel);
	uint state = scramble(uint(pixel.x) + scramble(uint(pixel.y)));
	float turned = chance(state);
	float lifted = chance(state);
	vec3 bounced = vec3(0.0);
	for (int s = 0; s < u_samples; s++) \{
		float angle = TURN * (float(s) + turned) / float(u_samples);
		// how steeply the path sets off: every height of the half ball is as likely as another
		float rise = fract(float(s) * GOLDEN + lifted);
		float run = sqrt(1.0 - rise * rise);
		vec3 from = place;
		vec3 along = vec3(cos(angle) * run, sin(angle) * run, rise);
		// what is left of a face's light by the time it has come back along the path
		float carried = 1.0;
		for (int b = 0; b < u_bounces; b++) \{
			vec3 d = along * u_far;
			// the nearest wall that stops the path outright, and the two nearest limited walls
			float best = 2.0;
			int hit = -1;
			float first = 2.0;
			float second = 2.0;
			int firstHit = -1;
			int secondHit = -1;
			for (int i = 0; i < u_wallCount; i++) \{
				float at;
				vec4 candidate;
				int met = meets(from, d, i, from.xy, 0.0, false, at, candidate);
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
			// the second limited wall stops the path as a normal wall would
			if (second < best) \{
				best = second;
				hit = secondHit;
			\}
			// a flat surface that is nearer than that wall
			bool level = false;
			for (int i = 0; i < u_surfaceCount; i++) \{
				float at;
				if (hitsSurface(from, d, i, at) && at < best) \{
					best = at;
					level = true;
				\}
			\}
			// down on the ground, or off to the sky
			if (d.z < 0.0 && (u_floor - from.z) / d.z < best) break;
			if ((hit < 0 && !level) || best > 1.0) break;
			// the face the path arrived on, and what that face is like
			vec3 normal = vec3(0.0, 0.0, along.z > 0.0 ? -1.0 : 1.0);
			vec2 face = vec2(0.0);
			if (!level) \{
				vec4 wall = texelFetch(u_walls, ivec2(0, hit), 0);
				// higher up than the wall throws light back
				if (from.z + d.z * best > texelFetch(u_walls, ivec2(3, hit), 0).z) break;
				normal = vec3(normalize(vec2(-wall.w, wall.z)), 0.0);
				if (dot(normal, along) > 0.0) normal = -normal;
				vec4 faces = texelFetch(u_walls, ivec2(2, hit), 0);
				face = along.x * wall.w - along.y * wall.z < 0.0 ? faces.xy : faces.zw;
			\}
			// the shares of the light it mirrors and scatters, at the angle the path left it by
			float steep = clamp(-dot(normal, along), 0.0, 1.0);
			float straight = mix(PLAIN, BASE, face.x);
			float shiny = straight + (1.0 - straight) * pow(1.0 - steep, 5.0);
			float matt = BASE * (1.0 - face.x) * (1.0 - shiny);
			float spread = spreadOf(face.y);
			// what a sharp mirror shows of the sources: worked out for the first face of a path
			// (see imaged), and softened from there on
			bool sharp = spread < SOFT;
			vec3 mirror = along - 2.0 * dot(along, normal) * normal;
			from = from + d * best + normal * NUDGE;
			for (int k = 0; k < u_lightCount; k++) \{
				vec3 toward;
				vec3 light = arriving(k, from, normal, toward);
				float off = acos(clamp(dot(mirror, toward), -1.0, 1.0));
				float shown = sharp ? (b == 0 ? 0.0 : mirrored(off, LATER)) : mirrored(off, spread);
				bounced += carried * (matt * dot(normal, toward) / HALF_TURN + shiny * shown) * light;
			\}
			if (chance(state) * (shiny + matt) < shiny) \{
				// mirrored: off the mirrored direction more often by little than by much, as
				// `mirrored` has it
				float off = spread * (0.5 - sin(asin(1.0 - 2.0 * chance(state)) / 3.0));
				along = tilted(mirror, off, chance(state));
				// what would leave into the face leaves as far above it
				if (dot(along, normal) < 0.0) along -= 2.0 * dot(along, normal) * normal;
			\} else \{
				// scattered: more often near the normal, as much as the face shows of itself
				along = tilted(normal, asin(sqrt(chance(state))), chance(state));
			\}
			carried *= shiny + matt;
			if (carried <= 0.0) break;
		\}
	\}
	o_color = vec4(stored(TURN * bounced / float(u_samples) + imaged(place)), 1.0);
\}
"

// Step 2, run several times: each pixel of u_picture averaged with the pixels u_step and
// 2 * u_step away from it in every direction, the nearer ones counting for more. A pixel on
// the far side of a wall that stands on the floor is left out, so light never seeps through
// such a wall, and so is a pixel whose floor lies at another height: the light on a raised
// floor is not the light on the ground beside it.
//
// Where little light is thrown back, few of a pixel's paths find any of it, so that the little
// there is comes out in spots; and a pixel holds light to the power of 1 / GAMMA, which shows
// faint light, and its spots, far brighter than it is. So after the runs that were asked for,
// further runs go on smoothing where the light is dim (u_dim): a pixel whose averaged light is
// below DIM_LOW takes the average, one above DIM_HIGH keeps what it had, and in between it
// takes part of each. Light that is bright enough to show how it lies stays as sharp as it was.
// A run that looks far leaves its own marks where a wall ends, since of two pixels next to each
// other one may be averaged with what lies past the wall and the other not; the last of these
// runs look near again and take those marks out.
//
// A pixel is averaged with pixels at most 2 * u_step away, so only a wall that reaches into that
// neighbourhood can lie between it and one of them. Those walls are picked out once per pixel
// (up to MOST_NEARBY of them; with more, every wall is gone through as before), and each of the
// pixels around is tested against them alone.
let SMOOTH_SOURCE = "
uniform sampler2D u_picture;
uniform int u_step;
uniform int u_dim;
const float DIM_LOW = 0.004;
const float DIM_HIGH = 0.03;
const int MOST_NEARBY = 24;

float share(int apart) \{
	return apart == 0 ? 0.375 : (apart == 1 ? 0.25 : 0.0625);
\}

void main() \{
	ivec2 pixel = ivec2(gl_FragCoord.xy);
	vec3 here = placeOf(gl_FragCoord.xy);
	vec2 place = here.xy;
	vec3 sum = vec3(0.0);
	float shares = 0.0;
	// the walls that stand at this height and reach into the neighbourhood of the pixel; a wall
	// counts as half a map unit longer at both ends (see parts)
	vec2 around = 2.0 * float(u_step) * abs(u_area.zw - u_area.xy) / u_size + 1.0;
	int nearby[MOST_NEARBY];
	int count = 0;
	bool all = false;
	for (int w = 0; w < u_wallCount; w++) \{
		vec4 stands = texelFetch(u_walls, ivec2(3, w), 0);
		if (here.z < stands.x || here.z > stands.y) continue;
		vec4 wall = texelFetch(u_walls, ivec2(0, w), 0);
		vec2 low = min(wall.xy, wall.xy + wall.zw);
		vec2 high = max(wall.xy, wall.xy + wall.zw);
		if (low.x > place.x + around.x || high.x < place.x - around.x || low.y > place.y + around.y || high.y < place.y - around.y) continue;
		if (count == MOST_NEARBY) \{
			all = true;
			break;
		\}
		nearby[count++] = w;
	\}
	for (int j = -2; j <= 2; j++) \{
		for (int i = -2; i <= 2; i++) \{
			ivec2 other = pixel + ivec2(i, j) * u_step;
			if (other.x < 0 || other.y < 0 || other.x >= int(u_size.x) || other.y >= int(u_size.y)) continue;
			vec3 across = placeOf(vec2(other) + 0.5);
			if (abs(across.z - here.z) > 0.5) continue;
			vec2 there = across.xy;
			bool parted = false;
			if (all) \{
				for (int w = 0; w < u_wallCount; w++) \{
					vec4 stands = texelFetch(u_walls, ivec2(3, w), 0);
					if (here.z < stands.x || here.z > stands.y) continue;
					if (parts(place, there, texelFetch(u_walls, ivec2(0, w), 0))) \{
						parted = true;
						break;
					\}
				\}
			\} else \{
				for (int n = 0; n < count; n++) \{
					if (parts(place, there, texelFetch(u_walls, ivec2(0, nearby[n]), 0))) \{
						parted = true;
						break;
					\}
				\}
			\}
			if (parted) continue;
			float part = share(abs(i)) * share(abs(j));
			sum += unstored(texelFetch(u_picture, other, 0).rgb) * part;
			shares += part;
		\}
	\}
	vec3 evened = sum / shares;
	if (u_dim != 0) \{
		float most = max(evened.r, max(evened.g, evened.b));
		evened = mix(evened, unstored(texelFetch(u_picture, pixel, 0).rgb), smoothstep(DIM_LOW, DIM_HIGH, most));
	\}
	o_color = vec4(stored(evened), 1.0);
\}
"

// Step 3: the light u_picture holds for the pixel's place, and the light that place gets
// straight from the sources, but for those that say theirs is left out.
//
// u_picture is smaller than the picture, u_held pixels in size over the same area. The light
// it holds for a place is that of the four of its pixels round the place, each counting for
// more the nearer it is (see thrownBack). As in step 2, a pixel on the far side of a wall or on
// a floor at another height is left out; a place for which all four are, gets none.
//
// That light ends at sharp edges: where a wall's shadow begins, and where a source's reach
// ends. A pixel that such an edge runs through is neither lit nor dark, so the light is taken
// at u_fine by u_fine places spread evenly over the pixel and averaged; with 1 it is taken at
// the middle of the pixel only, and edges come out in steps.
let SHOW_SOURCE = "
uniform sampler2D u_picture;
uniform vec2 u_held;
uniform int u_fine;
const int MOST_BESIDE = 16;

// the light thrown back to the place a pixel of the picture shows
vec3 thrownBack(vec2 pixel) \{
	vec3 here = placeOf(pixel);
	vec2 at = pixel / u_size * u_held - 0.5;
	ivec2 base = ivec2(floor(at));
	vec2 part = at - vec2(base);
	// the walls that stand at this height and reach as far as those four pixels do
	vec2 around = abs(u_area.zw - u_area.xy) / u_held + 1.0;
	int beside[MOST_BESIDE];
	int count = 0;
	bool all = false;
	for (int w = 0; w < u_wallCount; w++) \{
		vec4 stands = texelFetch(u_walls, ivec2(3, w), 0);
		if (here.z < stands.x || here.z > stands.y) continue;
		vec4 wall = texelFetch(u_walls, ivec2(0, w), 0);
		vec2 low = min(wall.xy, wall.xy + wall.zw);
		vec2 high = max(wall.xy, wall.xy + wall.zw);
		if (low.x > here.x + around.x || high.x < here.x - around.x || low.y > here.y + around.y || high.y < here.y - around.y) continue;
		if (count == MOST_BESIDE) \{
			all = true;
			break;
		\}
		beside[count++] = w;
	\}
	vec3 sum = vec3(0.0);
	float shares = 0.0;
	for (int j = 0; j <= 1; j++) \{
		for (int i = 0; i <= 1; i++) \{
			ivec2 other = base + ivec2(i, j);
			if (other.x < 0 || other.y < 0 || other.x >= int(u_held.x) || other.y >= int(u_held.y)) continue;
			vec2 middle = (vec2(other) + 0.5) / u_held;
			vec2 there = vec2(mix(u_area.x, u_area.z, middle.x), mix(u_area.w, u_area.y, middle.y));
			if (abs(floorAt(there) - here.z) > 0.5) continue;
			bool parted = false;
			if (all) \{
				for (int w = 0; w < u_wallCount; w++) \{
					vec4 stands = texelFetch(u_walls, ivec2(3, w), 0);
					if (here.z < stands.x || here.z > stands.y) continue;
					if (parts(here.xy, there, texelFetch(u_walls, ivec2(0, w), 0))) \{
						parted = true;
						break;
					\}
				\}
			\} else \{
				for (int n = 0; n < count; n++) \{
					if (parts(here.xy, there, texelFetch(u_walls, ivec2(0, beside[n]), 0))) \{
						parted = true;
						break;
					\}
				\}
			\}
			if (parted) continue;
			float share = (i == 0 ? 1.0 - part.x : part.x) * (j == 0 ? 1.0 - part.y : part.y);
			sum += unstored(texelFetch(u_picture, other, 0).rgb) * share;
			shares += share;
		\}
	\}
	return shares > 0.0001 ? sum / shares : vec3(0.0);
\}

void main() \{
	vec2 pixel = gl_FragCoord.xy;
	vec3 straight = vec3(0.0);
	vec3 toward;
	for (int j = 0; j < u_fine; j++) \{
		for (int i = 0; i < u_fine; i++) \{
			vec3 place = placeOf(pixel + (vec2(float(i), float(j)) + 0.5) / float(u_fine) - 0.5);
			for (int k = 0; k < u_lightCount; k++) \{
				if (texelFetch(u_lights, ivec2(3, k), 0).z != 0.0) continue;
				straight += arriving(k, place, vec3(0.0), toward);
			\}
		\}
	\}
	vec3 light = thrownBack(pixel) + straight / float(u_fine * u_fine);
	vec3 shown = stored(light);
	// less than one step of a pixel's range of noise hides the steps in a slow fade
	uint state = scramble(uint(pixel.x) + scramble(uint(pixel.y) + 977u));
	shown += (chance(state) - 0.5) / 255.0;
	o_color = vec4(shown, 1.0);
\}
"

// test_light_adaptive's light is half as strong this far from it, as a share of the map's
// diagonal.
let HALF_LIGHT = 0.15

// Step 2 of the picture is asked for at most this many times; each run looks twice as far. The
// runs are counted in pixels of the picture: the first looks at the pixels next to each one.
// Step 2 works on a picture of half the size, where that is half a pixel, and bringing the
// light to the size of the picture (see SHOW_SOURCE) does what that run would: so one run
// fewer is made than was asked for, each looking as far on the map as it would in the picture.
let MOST_SMOOTHING = 6

// After those runs, step 2 is run this many times more for the dim light only (see
// SMOOTH_SOURCE), each looking twice as far again, and then once more looking near.
let DIM_SMOOTHING = 2

// Step 3 takes the light straight from the sources at this many places of a pixel's side at most.
let MOST_FINE = 4

// How many pixels a wall, a light source and a flat surface take in the textures.
let WALL_PIXELS = 4
let LIGHT_PIXELS = 4
let FLAT_PIXELS = 2

// Foundry's CONST.EDGE_SENSE_TYPES, which CONST.WALL_MOVEMENT_TYPES takes its two values from.
let SENSE_NONE = 0
let SENSE_NORMAL = 20

// What a flat surface can stop, for flatsOf.
let STOPS_LIGHT = 1
let STOPS_MOVE = 2

var gpuReady = false
var nearestProgram: uint
var coverProgram: uint
var hitsProgram: uint
var bounceProgram: uint
var smoothProgram: uint
var showProgram: uint
var pictureA: uint
var pictureB: uint
var pictureTarget: uint
var wallsTexture: uint
var lightsTexture: uint
var flatsTexture: uint
var floorsTexture: uint
var fullTarget: uint
var entriesTexture: uint
var raysTexture: uint
var resultTexture: uint
var resultTarget: uint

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

// What a call that is answered in two halves keeps from the first for the second (see coverBegin
// and wgpu_test).
// The scene asked about last (see keep).
var kept: Scene
var keptText: string
var keptReady = false
var keptEntries: array<float4>
var keptNodes: array<float4>
// how many times a scene was read from its text
var parsed = 0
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

// The objects whose bounding box the ray from ta to tb crosses, then those of them whose wall
// it crosses as well: two JSON arrays, one after the other. The box of a wall stands from the
// wall's bottom to its top, and so does the wall.
[export]
def test(var treeS:string; var ta:float3; var tb:float3) : string
	keep(treeS)
	var scene & = kept
	var inscope entries: array<Entry>
	flatten(scene.tree, entries, false)
	uploadEntries(entries)
	var inscope hits <- castOne(ta, tb - ta, length(entries))
	return hitsJson(entries, hits)

// test, worked out here instead of by the graphics card. The answer is the same.
[export]
def cpu_test(var treeS:string; var ta:float3; var tb:float3) : string
	keep(treeS)
	var inscope entries: array<Entry>
	flatten(kept.tree, entries, false)
	var inscope data <- entryData(entries)
	var inscope hits: array<int>
	cpuOne(ta, tb - ta, data, length(entries), hits)
	return hitsJson(entries, hits)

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

// Returns two rays per wall visible from p, one after the other: from each end of the wall to
// p. Where such a ray would cross another visible wall, that end is hidden, and the ray starts
// from the end of the visible part of the wall instead (see visibleParts and visibleEnd). The
// look is level, at the height of p, and takes in the walls that stand at that height.
[export]
def test_rad_adaptive(var treeS:string; var p:float3) : string
	var inscope sight <- visibleParts(treeS, p)
	var inscope rays: array<Ray>
	for i in sight.parts
		let endA = i.wall.origin + i.wall.dir * i.first
		let endB = i.wall.origin + i.wall.dir * i.last
		push(rays, Ray(dir = p - endA, origin = endA))
		push(rays, Ray(dir = p - endB, origin = endB))
	return sprint_json(rays, false)

// Reads p as a light source. Returns one entry per wall the light reaches: the wall, the two
// rays test_rad_adaptive returns for it, and the corners of the area that wall keeps the light
// from. That area starts at the lit part of the wall and runs away from the light, between the
// two rays continued past the wall, to well outside the map.
//
// With a width and a height above 0 it also draws a picture of the light onto the canvas of
// the WebGL context, that many pixels in size, which the caller has to give the canvas
// beforehand. The picture covers the root cell of the tree and shows how bright each place of
// the floor is, the floor being at the height of p: lit straight from p, and by light that
// walls throw back, followed for up to `bounces` walls along `samples` paths per pixel (see
// BOUNCE_SOURCE). The light has no end: it is 1 bright next to p and a half at HALF_LIGHT of
// the map's diagonal away. Every wall stops it between its bottom and its top, and scatters
// what it throws back (it is neither metallic nor smooth). No flat surface takes part, and the
// picture is not smoothed. The function returns when the picture is drawn.
[export]
def test_light_adaptive(var treeS:string; var p:float3; width:int; height:int; samples:int; bounces:int) : string
	var inscope sight <- visibleParts(treeS, p)
	if width > 0 && height > 0
		let across = length(float2(sight.bounds.max.x - sight.bounds.min.x, sight.bounds.max.y - sight.bounds.min.y))
		var inscope lights: array<float4>
		push(lights, float4(p.x, p.y, 0.0, across * HALF_LIGHT))
		push(lights, float4(1.0, 1.0, 1.0, 1.0))
		push(lights, float4(0.0, 0.0, -2.0, 0.0))
		push(lights, float4(0.0, 0.0, 0.0, p.z))
		var inscope flats: array<float4>
		var inscope floors: array<float4>
		tracePicture(sight.bounds, sight.walls, length(sight.walls) / WALL_PIXELS, lights, 1, flats, floors, width, height, samples, bounces, 0, 1, p.z)
	// corners this far from p are outside the map, and so is every edge between two of them
	// that are at most a quarter turn apart
	let radius = sight.reach * 3.0
	var inscope shadows: array<Shadow>
	for i in sight.parts
		let endA = i.wall.origin + i.wall.dir * i.first
		let endB = i.wall.origin + i.wall.dir * i.last
		var area: array<float3>
		// a light sitting on the wall itself has no direction to cast its shadow in
		if length(endA - p) > 0.001 && length(endB - p) > 0.001
			let toA = normalize(endA - p)
			let toB = normalize(endB - p)
			push(area, endA)
			push(area, endB)
			push(area, p + toB * radius)
			// a corner halfway round keeps the far edge outside the map for a wide shadow
			if length(toA + toB) > 0.001
				push(area, p + normalize(toA + toB) * radius)
			push(area, p + toA * radius)
		var shadow <- Shadow(wall = i.wall, partly = i.first > 0.0 || i.last < 1.0, rayA = Ray(dir = p - endA, origin = endA), rayB = Ray(dir = p - endB, origin = endB), area <- area)
		emplace(shadows, shadow)
	return sprint_json(shadows, false)

// Draws a picture of the light of `count` light sources onto the canvas of the WebGL context,
// width by height pixels over the root cell of the tree; the caller has to give the canvas
// that size beforehand. The picture shows the light on the floor of the map. The ground lies
// level at the height `floor`; where a flat surface that stops movement lies over a place, at
// the height of the ground or above it and below `ceiling`, the highest such surface is the
// floor there (see LIGHT_SOURCE). `lights` points at the first of count * LIGHT_PIXELS float4 that lie
// one after the other in memory, four per source, as sourcesOf reads them. Each wall
// acts on the light the way it says, between its bottom and its top (see wallOf and
// LIGHT_SOURCE); walls that do nothing to light are left out. The flat surfaces that stop light
// stop it. Light that walls and surfaces throw back is followed for up to `bounces` of them
// along `samples` paths per pixel, and the noise that leaves is smoothed out in `smoothing`
// runs (0 to MOST_SMOOTHING; 0 leaves it as it is). A wall without a top throws light back up
// to `wallHeight` map units above the floor (or above its own bottom, where that is higher);
// with 0 it does so as high as it is lit. The light that comes straight from the sources is
// taken at `fine` by `fine` places of each pixel, which smooths its edges (1 to MOST_FINE; see
// SHOW_SOURCE). Returns how many sources, walls and triangles of surfaces took part, when the
// picture is drawn.
[export]
def trace_lights(var treeS:string; lights:float4?; count:int; width:int; height:int; samples:int; bounces:int; smoothing:int; wallHeight:float; fine:int; floor:float; ceiling:float) : string
	return traceInto(treeS, lights, count, width, height, samples, bounces, smoothing, wallHeight, fine, floor, ceiling, null)

// trace_lights' work. The picture is drawn onto the canvas of the WebGL context, or, with a
// texture named, into that texture with WebGPU (see wgpu_trace_lights).
def traceInto(var treeS:string; lights:float4?; count:int; width:int; height:int; samples:int; bounces:int; smoothing:int; wallHeight:float; fine:int; floor:float; ceiling:float; var into:WGPUTexture) : string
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
	elif width > 0 && height > 0
		tracePicture(scene.tree.bounds, walls, wallCount, sources, sourceCount, flats, floors, width, height, samples, bounces, smoothing, fine, floor)
	return sprint_json(Traced(lights = sourceCount, walls = wallCount, surfaces = flatCount), false)

// The light sources as the path tracer takes them (see LIGHT_SOURCE), from the way a caller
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
[export]
def test_cover(var treeS:string; var source:float3; targets:float?; count:int; ds:float; n:int; m:int; keep:int) : string
	coverBegin(treeS, source, targets, count, ds, n, m)
	uploadEntries(heldEntries)
	let flatCount = uploadFlats(heldFlats)
	var inscope masks <- castCover(heldDirections, length(heldEntries), flatCount)
	return coverEnd(masks, keep)

// test_cover, worked out here instead of by the graphics card. The answer is the same.
[export]
def cpu_test_cover(var treeS:string; var source:float3; targets:float?; count:int; ds:float; n:int; m:int; keep:int) : string
	coverBegin(treeS, source, targets, count, ds, n, m)
	var inscope masks: array<int>
	cpuCover(heldDirections, keptEntries, keptNodes, heldFlats, masks)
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
// point's directions go to the end of `rays`, two float4 each, as COVER_SOURCE reads them, and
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
// LIGHT_SOURCE), unless it says `noFloor`: 1, as a surface does that is not part of what the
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
// is kept to tell. With the scene are kept what the cover test goes through when it is worked
// out here (see cpu_cast.das): the entries that stop movement, as numbers, and the cells of the
// tree they are of.
def keep(treeS: string)
	if keptReady && treeS == keptText
		return
	keptReady = false
	delete kept
	kept <- readScene(treeS)
	keptText = clone_string(treeS)
	var inscope entries: array<Entry>
	delete keptNodes
	treeData(kept.tree, true, entries, keptNodes)
	delete keptEntries
	keptEntries <- entryData(entries)
	keptReady = true

// flatten, and with it the cells as cpu_cast.das reads them, two float4 each: a cell before the
// cells below it.
def treeData(node: Znode; moveOnly: bool; var entries: array<Entry>; var nodes: array<float4>)
	let place = length(nodes)
	let first = length(entries)
	for i in node.objects
		if !moveOnly || i.move != SENSE_NONE
			push(entries, Entry(cell = node.bounds, obj = i))
	push(nodes, float4(node.bounds.min.x, node.bounds.min.y, node.bounds.max.x, node.bounds.max.y))
	push(nodes, float4(float(first), float(length(entries) - first), 0.0, 0.0))
	for i in node.nodes
		treeData(i, moveOnly, entries, nodes)
	nodes[place + 1].z = float(length(nodes) / 2)

// Adds one entry per object of the cell and of the cells below it: a cell's own objects, then
// each of its child cells. With moveOnly, objects whose wall lets movement through are left out.
def flatten(node: Znode; var entries: array<Entry>; moveOnly: bool)
	for i in node.objects
		if !moveOnly || i.move != SENSE_NONE
			push(entries, Entry(cell = node.bounds, obj = i))
	for i in node.nodes
		flatten(i, entries, moveOnly)

// Every wall of the entries once, however many cells store it, as the path tracer takes them:
// WALL_PIXELS float4 per wall (see LIGHT_SOURCE). With asTheySay, each wall acts on light the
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

// Spins a ray around p in 1 degree steps (360 rays) to find the walls visible from p: each ray
// stops at the first wall it meets, and a wall met by several rays counts once. A ray is long
// enough to reach the farthest corner of the map from p. Then finds the visible part of each
// of those walls. After that, lookCloser sends more rays where that result calls for them,
// and the visible parts are found again if it adds a wall. All of it happens level, at the
// height of p: a wall that does not stand at that height is not there.
def visibleParts(treeS: string; p: float3) : Sight
	keep(treeS)
	var scene & = kept
	var inscope entries: array<Entry>
	flatten(scene.tree, entries, false)
	uploadEntries(entries)
	let far = max(abs(p - scene.tree.bounds.min), abs(scene.tree.bounds.max - p))
	let reach = length(float2(far.x, far.y))
	var inscope walls: array<Zobjects>
	var inscope rays: array<float4>
	for turn in range(360)
		push(rays, rayAlong(p, float(turn), reach))
	lookAlong(rays, p.z, entries, walls)
	var sight: Sight
	sight.reach = reach
	sight.bounds = scene.tree.bounds
	sight.walls <- wallsOf(entries, false, p.z, 0.0)
	sight.parts <- partsOf(p, walls, reach)
	if lookCloser(p, sight.parts, reach, entries, walls)
		delete sight.parts
		sight.parts <- partsOf(p, walls, reach)
	return <- sight

// The ray from p in the given direction, as castRays takes it: origin x and y, then direction
// x and y.
def rayAlong(p: float3; degrees: float; reach: float) : float4
	let angle = degrees * PI / 180.0
	let dir = float3(cos(angle), sin(angle), 0.0) * reach
	return float4(p.x, p.y, dir.x, dir.y)

// Sends the rays and adds the first wall each of them meets to walls, in the order of the
// rays, unless that wall is there already.
def lookAlong(var rays: array<float4>; z: float; entries: array<Entry>; var walls: array<Zobjects>)
	var inscope hits <- castRays(rays, z, length(entries), false)
	for hit in hits
		if hit > 0 && !hasWall(walls, entries[hit - 1].obj)
			push_clone(walls, entries[hit - 1].obj)

// The visible part of each wall in walls, seen from p; a wall with no visible part between its
// ends is left out.
def partsOf(p: float3; walls: array<Zobjects>; reach: float) : array<Seen>
	var parts: array<Seen>
	for i, index in walls, count()
		let first = visibleEnd(p, walls, index, 0.0, reach * 2.0)
		let last = visibleEnd(p, walls, index, 1.0, reach * 2.0)
		if first >= 0.0 && last >= first
			push(parts, Seen(wall = i.t, first = first, last = last))
	return <- parts

// The second pass, which makes the sweep adaptive. Two rays from visible wall ends that are
// less than a degree apart, seen from p, mark a place the sweep was too coarse for, such as a
// narrow gap between two walls. Around the middle between two such rays, one degree to either
// side, this sends a ray every 0.05 degrees and adds the walls those rays meet first. Returns
// true when that added a wall the sweep had missed.
def lookCloser(p: float3; parts: array<Seen>; reach: float; entries: array<Entry>; var walls: array<Zobjects>) : bool
	var inscope angles: array<float>
	for i in parts
		let endA = i.wall.origin + i.wall.dir * i.first
		let endB = i.wall.origin + i.wall.dir * i.last
		push(angles, atan2(endA.y - p.y, endA.x - p.x) * 180.0 / PI)
		push(angles, atan2(endB.y - p.y, endB.x - p.x) * 180.0 / PI)
	if length(angles) < 2
		return false
	sort(angles)
	// closes the circle: the last ray is a neighbour of the first as well
	let again = angles[0] + 360.0
	push(angles, again)
	let before = length(walls)
	// sectors overlap; a direction already looked along is not looked along again
	var covered = -1000.0
	var inscope rays: array<float4>
	for i in range(length(angles) - 1)
		if angles[i + 1] - angles[i] < 1.0
			let middle = (angles[i] + angles[i + 1]) * 0.5
			var at = max(middle - 1.0, covered)
			while at <= middle + 1.0
				push(rays, rayAlong(p, at, reach))
				at += 0.05
			covered = at
	lookAlong(rays, p.z, entries, walls)
	return length(walls) > before

// Where the visible part of walls[own] begins, coming from one of its ends: fromEnd is 0.0 for
// its origin, 1.0 for its far end, and the result is a position along the wall on that scale.
// A point of the wall is visible when the ray from it to p crosses none of the other walls.
// While the ray is blocked, the point steps over the part the blocking wall hides, which ends
// where the line from p past an end of the blocker meets the wall, or where the blocker crosses
// the wall, whichever comes first. Returns -1 when the far side of the wall is reached without
// finding a visible point.
// This runs in the script, not on the graphics card: each step depends on the one before, and
// only the few visible walls take part.
def visibleEnd(p: float3; walls: array<Zobjects>; own: int; fromEnd: float; reach: float) : float
	let wall = walls[own].t
	let wallLength = length(wall.dir)
	if wallLength < 0.001
		return fromEnd
	let side = fromEnd == 0.0 ? 1.0 : -1.0
	var at = fromEnd
	for turn in range(length(walls))
		let point = wall.origin + wall.dir * at
		let sight = Ray(dir = p - point, origin = point)
		var blocker = -1
		for v, index in walls, count()
			// a wall that only touches the point itself, such as one sharing this end, does not block
			if index != own && is_intersecting(sight, v.t) && hitFraction(sight, v.t) > 0.0001
				blocker = index
				break
		if blocker < 0
			return at
		var gain = 2.0
		for corner in range(2)
			let cornerAt = walls[blocker].t.origin + walls[blocker].t.dir * float(corner)
			let edge = Ray(dir = normalize(cornerAt - p) * reach, origin = p)
			if is_intersecting(wall, edge)
				let moved = (hitFraction(wall, edge) - at) * side
				if moved > 0.0 && moved < gain
					gain = moved
		// a blocker that crosses the wall hides it only up to the crossing
		if is_intersecting(wall, walls[blocker].t)
			let moved = (hitFraction(wall, walls[blocker].t) - at) * side
			if moved > 0.0 && moved < gain
				gain = moved
		if gain > 1.0
			return -1.0
		// half a unit further, so that the next ray clears the blocker's end
		at += (gain + 0.5 / wallLength) * side
		if at < 0.0 || at > 1.0
			return -1.0
	return -1.0

// Where r1 crosses r2, seen from above, as a fraction of r1's length: 0 at its origin, 1 at its
// end. Only meaningful for a pair is_intersecting(r1, r2) accepts.
def hitFraction(r1, r2 : Ray) : float
	let w = r2.origin - r1.origin
	let d = r1.dir.x * r2.dir.y - r1.dir.y * r2.dir.x
	return (w.x * r2.dir.y - w.y * r2.dir.x) / d

// True when arr already holds the wall of ob. One wall is stored in every tree cell it
// touches and is crossed by many neighbouring rays, so it turns up many times.
def hasWall(arr: array<Zobjects>; ob: Zobjects) : bool
	for i in arr
		if i.t.origin == ob.t.origin && i.t.dir == ob.t.dir && i.bottom == ob.bottom && i.top == ob.top
			return true
	return false

def is_intersecting(r1, r2 : Ray) : bool
	let w = r2.origin - r1.origin
	let d = r1.dir.x * r2.dir.y - r1.dir.y * r2.dir.x
	if d == 0.0
		return false
	let t = w.x * r2.dir.y - w.y * r2.dir.x
	let u = w.x * r1.dir.y - w.y * r1.dir.x
	if d > 0.0
		return t >= 0.0 && t <= d && u >= 0.0 && u <= d
	return t <= 0.0 && t >= d && u <= 0.0 && u >= d

// --- graphics card -------------------------------------------------------------------------

// Builds the programs and the objects every call reuses, on the first call that needs them.
def gpuInit
	if gpuReady
		return
	nearestProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + NEAREST_SOURCE)
	coverProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + COVER_SOURCE)
	hitsProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + HITS_SOURCE)
	bounceProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + LIGHT_SOURCE + BOUNCE_SOURCE)
	smoothProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + LIGHT_SOURCE + SMOOTH_SOURCE)
	showProgram = create_shader_program(VERTEX_SOURCE, COMMON_SOURCE + LIGHT_SOURCE + SHOW_SOURCE)
	glGenVertexArrays(1, safe_addr(fullTarget))
	entriesTexture = dataTexture()
	raysTexture = dataTexture()
	resultTexture = dataTexture()
	wallsTexture = dataTexture()
	lightsTexture = dataTexture()
	flatsTexture = dataTexture()
	floorsTexture = dataTexture()
	pictureA = dataTexture()
	pictureB = dataTexture()
	glGenFramebuffers(1, safe_addr(pictureTarget))
	glGenFramebuffers(1, safe_addr(resultTarget))
	gpuReady = true

// A texture that is read value by value, never blended between neighbours.
def dataTexture : uint
	var texture: uint
	glGenTextures(1, safe_addr(texture))
	glBindTexture(GL_TEXTURE_2D, texture)
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, int(GL_NEAREST))
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, int(GL_NEAREST))
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, int(GL_CLAMP_TO_EDGE))
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, int(GL_CLAMP_TO_EDGE))
	return texture

// Fills a texture with four floats per pixel.
def uploadFloats(texture: uint; width, height: int; var data: array<float4>)
	glBindTexture(GL_TEXTURE_2D, texture)
	unsafe
		glTexImage2D(GL_TEXTURE_2D, 0, int(GL_RGBA32F), width, height, 0, GL_RGBA, GL_FLOAT, addr(data[0]))

// The entries as a texture four pixels wide and one row per entry: the cell's box (min x,
// min y, max x, max y), the object's box in the same form, its wall (origin x, origin y,
// direction x, direction y), and the wall's EDGE_DIRECTIONS value with its bottom and its
// top. It stays on texture unit 0 for the draw calls of this call.
def uploadEntries(entries: array<Entry>)
	gpuInit()
	var inscope data <- entryData(entries)
	// a tree without objects still needs a texture to bind
	if empty(data)
		resize(data, 4)
	glActiveTexture(GL_TEXTURE0)
	uploadFloats(entriesTexture, 4, length(data) / 4, data)

// The flat surfaces as a texture FLAT_PIXELS wide and one row per triangle (see flatsOf). It
// stays on texture unit 6 for the draw calls of this call. Returns how many triangles there are.
def uploadFlats(var data: array<float4>) : int
	gpuInit()
	let count = length(data) / FLAT_PIXELS
	// a map without surfaces still needs a texture to bind
	if empty(data)
		resize(data, FLAT_PIXELS)
	glActiveTexture(GL_TEXTURE6)
	uploadFloats(flatsTexture, FLAT_PIXELS, length(data) / FLAT_PIXELS, data)
	return count

// The entries as numbers, four float4 each (see uploadEntries).
def entryData(entries: array<Entry>) : array<float4>
	var data: array<float4>
	for i in entries
		push(data, float4(i.cell.min.x, i.cell.min.y, i.cell.max.x, i.cell.max.y))
		push(data, float4(i.obj.r.min.x, i.obj.r.min.y, i.obj.r.max.x, i.obj.r.max.y))
		push(data, float4(i.obj.t.origin.x, i.obj.t.origin.y, i.obj.t.dir.x, i.obj.t.dir.y))
		push(data, float4(float(i.obj.dir), i.obj.bottom, i.obj.top, 0.0))
	return <- data

// Draws once into a target of the given size with the program in use and reads back four
// bytes per pixel.
def drawAndRead(width, height: int; var pixels: array<uint8>)
	resize(pixels, width * height * 4)
	glActiveTexture(GL_TEXTURE2)
	glBindTexture(GL_TEXTURE_2D, resultTexture)
	glTexImage2D(GL_TEXTURE_2D, 0, int(GL_RGBA8), width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, null)
	glBindFramebuffer(GL_FRAMEBUFFER, resultTarget)
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, resultTexture, 0)
	glViewport(0, 0, width, height)
	glBindVertexArray(fullTarget)
	glDrawArrays(GL_TRIANGLES, 0, 3)
	unsafe
		glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, addr(pixels[0]))
	glBindFramebuffer(GL_FRAMEBUFFER, 0u)

// The numbers a draw call wrote, one per pixel in its first three bytes, for the first `count`
// pixels.
def numbersOf(pixels: array<uint8>; count: int) : array<int>
	var numbers: array<int>
	resize(numbers, count)
	for i in range(count)
		numbers[i] = int(pixels[i * 4]) + int(pixels[i * 4 + 1]) * 256 + int(pixels[i * 4 + 2]) * 65536
	return <- numbers

// Tests every ray against every entry in one draw call. A ray is origin x and y, then
// direction x and y; all of them lie level at the height z. Returns, per ray, the number of
// the entry whose wall the ray meets first, counted from 1, or 0 when it meets none. With
// oneWay, a one-way wall is met only from the side it acts from.
def castRays(var rays: array<float4>; z: float; entryCount: int; oneWay: bool) : array<int>
	let count = length(rays)
	if count == 0
		var none: array<int>
		return <- none
	// whole rows; the rays added to fill the last one have no length and meet nothing
	let height = (count + BATCH_WIDTH - 1) / BATCH_WIDTH
	resize(rays, height * BATCH_WIDTH)
	glUseProgram(nearestProgram)
	glActiveTexture(GL_TEXTURE1)
	uploadFloats(raysTexture, BATCH_WIDTH, height, rays)
	glUniform1i(glGetUniformLocation(nearestProgram, "u_entries"), 0)
	glUniform1i(glGetUniformLocation(nearestProgram, "u_rays"), 1)
	glUniform1i(glGetUniformLocation(nearestProgram, "u_count"), entryCount)
	glUniform1f(glGetUniformLocation(nearestProgram, "u_z"), z)
	glUniform1i(glGetUniformLocation(nearestProgram, "u_oneWay"), oneWay ? 1 : 0)
	var inscope pixels: array<uint8>
	drawAndRead(BATCH_WIDTH, height, pixels)
	resize(rays, count)
	return <- numbersOf(pixels, count)

// Tests every direction of test_cover against every entry and every flat surface in one draw
// call. A direction is two float4, as COVER_SOURCE reads them. Returns, per direction, one bit
// per height the target is looked at, set when the ray to that height is stopped.
def castCover(var rays: array<float4>; entryCount: int; flatCount: int) : array<int>
	let count = length(rays) / 2
	if count == 0
		var none: array<int>
		return <- none
	// whole rows; the directions added to fill the last one look at no height at all
	let height = (count + BATCH_WIDTH - 1) / BATCH_WIDTH
	resize(rays, height * BATCH_WIDTH * 2)
	glUseProgram(coverProgram)
	glActiveTexture(GL_TEXTURE1)
	uploadFloats(raysTexture, BATCH_WIDTH * 2, height, rays)
	glUniform1i(glGetUniformLocation(coverProgram, "u_entries"), 0)
	glUniform1i(glGetUniformLocation(coverProgram, "u_rays"), 1)
	glUniform1i(glGetUniformLocation(coverProgram, "u_count"), entryCount)
	glUniform1i(glGetUniformLocation(coverProgram, "u_surfaces"), 6)
	glUniform1i(glGetUniformLocation(coverProgram, "u_surfaceCount"), flatCount)
	var inscope pixels: array<uint8>
	drawAndRead(BATCH_WIDTH, height, pixels)
	resize(rays, count * 2)
	return <- numbersOf(pixels, count)

// Draws the picture of the light of the sources onto the canvas, width by height pixels over
// `area`, in the three steps LIGHT_SOURCE describes. walls, lights and flats are as the shaders
// read them; the first wallCount walls and lightCount sources take part, and every triangle of
// flats. The light that is thrown back is drawn into one of two textures of half the width and
// half the height of the picture, smoothed from one into the other, and the last of them goes
// into the picture on the canvas. The ground lies at the height `floor`, the triangles of `floors`
// are the floors above it (as flatsOf lists surfaces), and the light straight from the sources
// is taken at fine by fine places of each pixel.
def tracePicture(area: AABB; var walls: array<float4>; wallCount: int; var lights: array<float4>; lightCount: int; var flats: array<float4>; var floors: array<float4>; width, height, samples, bounces, smoothing, fine: int; floor: float)
	gpuInit()
	pictureWidth = width
	pictureHeight = height
	pictureArea = float4(area.min.x, area.min.y, area.max.x - area.min.x, area.max.y - area.min.y)
	// a texture needs something to hold even when there is no wall or no source
	if empty(walls)
		resize(walls, WALL_PIXELS)
	if empty(lights)
		resize(lights, LIGHT_PIXELS)
	glActiveTexture(GL_TEXTURE3)
	uploadFloats(wallsTexture, WALL_PIXELS, length(walls) / WALL_PIXELS, walls)
	glActiveTexture(GL_TEXTURE4)
	uploadFloats(lightsTexture, LIGHT_PIXELS, length(lights) / LIGHT_PIXELS, lights)
	let flatCount = uploadFlats(flats)
	let floorCount = length(floors) / FLAT_PIXELS
	if empty(floors)
		resize(floors, FLAT_PIXELS)
	glActiveTexture(GL_TEXTURE7)
	uploadFloats(floorsTexture, FLAT_PIXELS, length(floors) / FLAT_PIXELS, floors)
	// the light that is thrown back is worked out at half the size of the picture
	let heldWidth = (width + 1) / 2
	let heldHeight = (height + 1) / 2
	glActiveTexture(GL_TEXTURE5)
	for picture in [[uint pictureA; pictureB]]
		glBindTexture(GL_TEXTURE_2D, picture)
		glTexImage2D(GL_TEXTURE_2D, 0, int(GL_RGBA8), heldWidth, heldHeight, 0, GL_RGBA, GL_UNSIGNED_BYTE, null)
	glViewport(0, 0, heldWidth, heldHeight)
	glBindVertexArray(fullTarget)
	glBindFramebuffer(GL_FRAMEBUFFER, pictureTarget)
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, pictureA, 0)
	// the texture that holds the light thrown back so far, and the one the next step draws into
	var held = pictureA
	var next = pictureB
	if bounces > 0
		let across = length(float2(area.max.x - area.min.x, area.max.y - area.min.y))
		lightProgram(bounceProgram, area, wallCount, lightCount, flatCount, floorCount, heldWidth, heldHeight, floor)
		// long enough to leave the map from anywhere on it
		glUniform1f(glGetUniformLocation(bounceProgram, "u_far"), across * 2.0)
		// A pixel here stands for four of the picture. With the paths asked for it would follow a
		// quarter of the paths in all, and the light would come out in spots where it is neither
		// dim nor smoothed far; with twice as many it is as even as at the full size, at half the
		// paths.
		let paths = clamp(samples * 2, 1, 1024)
		glUniform1i(glGetUniformLocation(bounceProgram, "u_samples"), paths)
		glUniform1i(glGetUniformLocation(bounceProgram, "u_bounces"), clamp(bounces, 0, 16))
		// In strips where the picture asks much (see stripRows), each handed to the card by itself.
		let rows = stripRows(heldWidth, heldHeight, paths, clamp(bounces, 0, 16))
		if rows < heldHeight
			glEnable(GL_SCISSOR_TEST)
			var row = 0
			while row < heldHeight
				glScissor(0, row, heldWidth, rows)
				glDrawArrays(GL_TRIANGLES, 0, 3)
				glFlush()
				row += rows
			glDisable(GL_SCISSOR_TEST)
		else
			glDrawArrays(GL_TRIANGLES, 0, 3)
		lightProgram(smoothProgram, area, wallCount, lightCount, flatCount, floorCount, heldWidth, heldHeight, floor)
		glUniform1i(glGetUniformLocation(smoothProgram, "u_picture"), 5)
		// A picture that is not to be smoothed is left as it is, its dim light too. Otherwise: the
		// runs asked for but the first (see MOST_SMOOTHING), the runs for the dim light that look
		// farther still, and one for it that looks near again.
		let runs = clamp(smoothing, 0, MOST_SMOOTHING) - 1
		let far = runs + DIM_SMOOTHING
		for run in range(runs >= 0 ? far + 1 : 0)
			glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, next, 0)
			glBindTexture(GL_TEXTURE_2D, held)
			glUniform1i(glGetUniformLocation(smoothProgram, "u_step"), run < far ? 1 << run : 1)
			glUniform1i(glGetUniformLocation(smoothProgram, "u_dim"), run >= runs ? 1 : 0)
			glDrawArrays(GL_TRIANGLES, 0, 3)
			swap(held, next)
	else
		// nothing is thrown back
		glClearColor(0.0, 0.0, 0.0, 1.0)
		glClear(GL_COLOR_BUFFER_BIT)
	glBindFramebuffer(GL_FRAMEBUFFER, 0u)
	glViewport(0, 0, width, height)
	lightProgram(showProgram, area, wallCount, lightCount, flatCount, floorCount, width, height, floor)
	glBindTexture(GL_TEXTURE_2D, held)
	glUniform1i(glGetUniformLocation(showProgram, "u_picture"), 5)
	glUniform2f(glGetUniformLocation(showProgram, "u_held"), float(heldWidth), float(heldHeight))
	glUniform1i(glGetUniformLocation(showProgram, "u_fine"), clamp(fine, 1, MOST_FINE))
	glDrawArrays(GL_TRIANGLES, 0, 3)
	// reading a pixel back makes the call wait until the picture is drawn
	var inscope done: array<uint8>
	resize(done, 4)
	unsafe
		glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, addr(done[0]))

// Makes one of the three programs of the picture the one in use and tells it what LIGHT_SOURCE
// needs to know: where the walls, the light sources, the flat surfaces and the floors are, what
// the picture covers and how high the ground lies. The texture of the picture stays the active
// one.
def lightProgram(program: uint; area: AABB; wallCount, lightCount, flatCount, floorCount, width, height: int; floor: float)
	glUseProgram(program)
	glUniform1i(glGetUniformLocation(program, "u_walls"), 3)
	glUniform1i(glGetUniformLocation(program, "u_wallCount"), wallCount)
	glUniform1i(glGetUniformLocation(program, "u_lights"), 4)
	glUniform1i(glGetUniformLocation(program, "u_lightCount"), lightCount)
	glUniform1i(glGetUniformLocation(program, "u_surfaces"), 6)
	glUniform1i(glGetUniformLocation(program, "u_surfaceCount"), flatCount)
	glUniform1i(glGetUniformLocation(program, "u_floors"), 7)
	glUniform1i(glGetUniformLocation(program, "u_floorCount"), floorCount)
	glUniform4f(glGetUniformLocation(program, "u_area"), area.min.x, area.min.y, area.max.x, area.max.y)
	glUniform2f(glGetUniformLocation(program, "u_size"), float(width), float(height))
	glUniform1f(glGetUniformLocation(program, "u_floor"), floor)

// Tests one ray against every entry in one draw call. Returns, per entry, 1 when the ray
// crosses its cell and its box, 2 when it crosses its wall as well, and 0 otherwise.
def castOne(origin: float3; dir: float3; entryCount: int) : array<int>
	var hits: array<int>
	if entryCount == 0
		return <- hits
	let height = (entryCount + BATCH_WIDTH - 1) / BATCH_WIDTH
	glUseProgram(hitsProgram)
	glUniform1i(glGetUniformLocation(hitsProgram, "u_entries"), 0)
	glUniform1i(glGetUniformLocation(hitsProgram, "u_count"), entryCount)
	glUniform1i(glGetUniformLocation(hitsProgram, "u_width"), BATCH_WIDTH)
	glUniform3f(glGetUniformLocation(hitsProgram, "u_origin"), origin.x, origin.y, origin.z)
	glUniform3f(glGetUniformLocation(hitsProgram, "u_dir"), dir.x, dir.y, dir.z)
	var inscope pixels: array<uint8>
	drawAndRead(BATCH_WIDTH, height, pixels)
	resize(hits, entryCount)
	for i in range(entryCount)
		hits[i] = int(pixels[i * 4 + 1]) > 127 ? 2 : (int(pixels[i * 4]) > 127 ? 1 : 0)
	return <- hits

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
// face are, 0 to 1 each (see LIGHT_SOURCE for which face is which and BOUNCE_SOURCE for what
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

// One wall visible from a point, and the part of it that is visible: first and last are
// positions along the wall, 0 at its origin and 1 at its far end.
struct Seen
	wall: Ray
	first: float
	last: float

// What visibleParts found, how far the map reaches from the point it looked from, the root
// cell of the tree, and every wall of the tree once, as wallsOf lists them.
struct Sight
	reach: float
	parts: array<Seen>
	bounds: AABB
	walls: array<float4>

// One entry of test_light_adaptive's result.
struct Shadow
	wall: Ray
	partly: bool
	rayA: Ray
	rayB: Ray
	area: array<float3>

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

// Works out from the picture of the light on the canvas where its light counts as lit, and
// keeps that for lit_at. `dim` is how bright dim light looks next to bright light (0 to 1) and
// `share` the share of that from which a place counts as lit; a place counts as brightly lit
// from half way between how bright dim light looks and how bright bright light does. `image`
// points at four bytes per pixel of the picture, which are filled as a picture of the lit
// places, top row first: red and solid where a place is lit, nothing elsewhere. Returns how
// many pixels the picture has, 0 when there is none.
[export]
def read_lit(dim: double; share: double; var image: uint8?) : int
	let width = pictureWidth
	let height = pictureHeight
	if width <= 0 || height <= 0
		return 0
	gpuInit()
	var inscope data: array<uint8>
	resize(data, width * height * 4)
	glBindFramebuffer(GL_FRAMEBUFFER, 0u)
	unsafe
		glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, addr(data[0]))
		// the picture comes bottom row first
		return litOf(addr(data[0]), true, dim, share, image)

// read_lit's work on the pixels of the picture, four bytes each, which begin with its bottom
// row (`upward`) or with its top row.
def litOf(data: uint8?; upward: bool; dim: double; share: double; var image: uint8?) : int
	let width = pictureWidth
	let height = pictureHeight
	let least = max(1, int(floor(255.0lf * dim * share + 0.5lf)))
	let bright = int(floor(255.0lf * (dim + 1.0lf) / 2.0lf + 0.5lf))
	resize(litLevels, width * height)
	for y in range(height)
		var from = (upward ? height - 1 - y : y) * width * 4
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

// --- worked out with WebGPU (webgpu_compute.das) ---------------------------------------------------

// Takes the WebGPU device to draw with. The functions below work after this.
[export]
def wgpu_use(var device: WGPUDevice)
	cmpUse(device)

// test, first half: draws what the ray crosses into `into`, one pixel per entry, BATCH_WIDTH a
// row. Returns how many rows that takes; the caller reads them and hands them to wgpu_test_end.
// `into` has `room` rows: where the answer takes more, nothing is drawn, and the caller comes
// again with a texture that has them.
[export]
def wgpu_test(var treeS:string; var ta:float3; var tb:float3; var into:WGPUTexture; room:int) : int
	keep(treeS)
	var scene & = kept
	delete heldEntries
	flatten(scene.tree, heldEntries, false)
	var inscope data <- entryData(heldEntries)
	cmpEntries(data)
	return cmpOne(ta, tb - ta, length(heldEntries), into, room)

// test, second half: the answer, from the pixels wgpu_test drew, four bytes each, top row first.
[export]
def wgpu_test_end(pixels: uint8?) : string
	var inscope hits: array<int>
	resize(hits, length(heldEntries))
	for i in range(length(hits))
		unsafe
			hits[i] = int(pixels[i * 4 + 1]) > 127 ? 2 : (int(pixels[i * 4]) > 127 ? 1 : 0)
	return hitsJson(heldEntries, hits)

// test_cover, first half: draws what every direction meets into `into`, one pixel each,
// BATCH_WIDTH a row. Returns how many rows that takes; the caller reads them and hands them to
// wgpu_test_cover_end. `into` and `room` are as for wgpu_test.
[export]
def wgpu_test_cover(var treeS:string; var source:float3; targets:float?; count:int; ds:float; n:int; m:int; var into:WGPUTexture; room:int) : int
	coverBegin(treeS, source, targets, count, ds, n, m)
	var inscope data <- entryData(heldEntries)
	cmpEntries(data)
	let flatCount = cmpFlats(heldFlats)
	return cmpCover(heldDirections, length(heldEntries), flatCount, into, room)

// test_cover, second half: the answer, from the pixels wgpu_test_cover drew, four bytes each,
// top row first.
[export]
def wgpu_test_cover_end(pixels: uint8?; keep: int) : string
	var inscope masks: array<int>
	resize(masks, length(heldDirections) / 2)
	for i in range(length(masks))
		unsafe
			masks[i] = int(pixels[i * 4]) + int(pixels[i * 4 + 1]) * 256 + int(pixels[i * 4 + 2]) * 65536
	return coverEnd(masks, keep)

// trace_lights, drawn into `into`, a texture of width by height pixels. It returns before the
// picture is drawn: reading the texture waits for it.
[export]
def wgpu_trace_lights(var treeS:string; lights:float4?; count:int; width:int; height:int; samples:int; bounces:int; smoothing:int; wallHeight:float; fine:int; floor:float; ceiling:float; var into:WGPUTexture) : string
	return traceInto(treeS, lights, count, width, height, samples, bounces, smoothing, wallHeight, fine, floor, ceiling, into)

// read_lit for a picture wgpu_trace_lights drew: `pixels` holds it, four bytes per pixel, top
// row first.
[export]
def wgpu_read_lit(pixels: uint8?; dim: double; share: double; var image: uint8?) : int
	if pictureWidth <= 0 || pictureHeight <= 0
		return 0
	return litOf(pixels, false, dim, share, image)
