options gen2 = false
module cpu_cast public

require math

// The ray test and the cover test worked out here, without a graphics card: what the shaders
// do (see COMMON_SOURCE and COVER_SOURCE of test_local_gpu.das), in the same single precision
// and by the same tests, so that the answers are the same. Two things are done otherwise in
// the cover test, neither of which changes what a ray meets but for the last digit of a ray's
// height: walls far from a sweep of directions are left out before any direction is tested,
// and the tangents of the rays of one direction come from one sine and cosine.
//
// The entries come as the shaders read them, four float4 each (see entryData). The cover test
// has the cells of the tree as well, two float4 each, a cell before the cells below it: its box
// (least x and y, greatest x and y), then which of the entries is its first, how many it has,
// and the cell that comes after the last cell below it. A ray that misses a cell misses every
// entry of it and of the cells below it, which lie inside it, and goes on past them all.

let private FAR = 1.0e9
let private ENTRY = 4
let private NODE = 2
let private FLAT = 2
let private MOST = 32

def private slab(o, d, lo, hi: float; var tmin: float&; var tmax: float&) : bool
	if d == 0.0
		return o >= lo && o <= hi
	let inv = 1.0 / d
	let t0 = (lo - o) * inv
	let t1 = (hi - o) * inv
	tmin = max(tmin, min(t0, t1))
	tmax = min(tmax, max(t0, t1))
	return true

def private crossesBox(o, d: float3; box: float4; low, high: float) : bool
	var tmin = 0.0
	var tmax = 1.0
	if !slab(o.x, d.x, box.x, box.z, tmin, tmax)
		return false
	if !slab(o.y, d.y, box.y, box.w, tmin, tmax)
		return false
	if !slab(o.z, d.z, low, high, tmin, tmax)
		return false
	return tmin < tmax

def private crossesWall(o, d: float3; wall: float4; var at: float&) : bool
	let wx = wall.x - o.x
	let wy = wall.y - o.y
	let den = d.x * wall.w - d.y * wall.z
	at = 0.0
	if den == 0.0
		return false
	let t = wx * wall.w - wy * wall.z
	let u = wx * d.y - wy * d.x
	at = t / den
	if den > 0.0
		return t >= 0.0 && t <= den && u >= 0.0 && u <= den
	return t <= 0.0 && t >= den && u <= 0.0 && u >= den

def private passes(d: float3; wall: float4; dir: float) : bool
	let den = d.x * wall.w - d.y * wall.z
	return (dir == 1.0 && den > 0.0) || (dir == 2.0 && den < 0.0)

def private inTriangle(px, py: float; one, two: float4) : bool
	let s1 = (one.z - one.x) * (py - one.y) - (one.w - one.y) * (px - one.x)
	let s2 = (two.x - one.z) * (py - one.w) - (two.y - one.w) * (px - one.z)
	let s3 = (one.x - two.x) * (py - two.y) - (one.y - two.y) * (px - two.x)
	return (s1 >= 0.0 && s2 >= 0.0 && s3 >= 0.0) || (s1 <= 0.0 && s2 <= 0.0 && s3 <= 0.0)

def private crossesFlat(o, d: float3; one, two: float4) : bool
	let z = two.z
	if !(z > min(o.z, o.z + d.z) && z <= max(o.z, o.z + d.z))
		return false
	let at = (z - o.z) / d.z
	return inTriangle(o.x + d.x * at, o.y + d.y * at, one, two)

// One ray against every entry: per entry 1 when the ray crosses its cell and its box, 2 when it
// crosses its wall as well, and 0 otherwise.
def cpuOne(origin, dir: float3; entries: array<float4>; count: int; var hits: array<int>)
	resize(hits, count)
	for i in range(count)
		hits[i] = 0
		if !crossesBox(origin, dir, entries[i * ENTRY], -FAR, FAR)
			continue
		let more = entries[i * ENTRY + 3]
		if !crossesBox(origin, dir, entries[i * ENTRY + 1], more.y, more.z)
			continue
		hits[i] = 1
		var at = 0.0
		if !crossesWall(origin, dir, entries[i * ENTRY + 2], at)
			continue
		let z = origin.z + dir.z * at
		if z >= more.y && z <= more.z
			hits[i] = 2

// Every direction of the cover test, two float4 each, against the entries and the triangles of
// the flat surfaces (two float4 each): per direction one bit per height, set where the ray is
// stopped. `nodes` are the cells of the tree the entries are of.
//
// The directions of one point of the source come one after the other and set off from one
// place, towards one target: they sweep a narrow part of the map. So the tree is gone through
// once for all of them, for the entries and the triangles whose box reaches into the sweep, and
// each direction is tested against those few.
def cpuCover(directions: array<float4>; entries: array<float4>; nodes: array<float4>; flats: array<float4>; var masks: array<int>)
	let count = length(directions) / 2
	let nodeCount = length(nodes) / NODE
	let flatCount = length(flats) / FLAT
	resize(masks, count)
	var rise: float[MOST]
	var inscope near: array<int>
	var inscope nearFlats: array<int>
	var from = 0
	while from < count
		// the directions of this point, and the box round them, a little larger than it is
		let start = directions[from * 2]
		var low = float2(start.x, start.y)
		var high = low
		var to = from
		let first = float2(directions[from * 2 + 1].x, directions[from * 2 + 1].y)
		var last = first
		while to < count
			let one = directions[to * 2]
			if one.x != start.x || one.y != start.y || one.z != start.z
				break
			let two = directions[to * 2 + 1]
			last = float2(two.x, two.y)
			let end = float2(one.x + two.x, one.y + two.y)
			low = min(low, end)
			high = max(high, end)
			to ++
		let spare = 1.0 + max(high.x - low.x, high.y - low.y) * 0.001
		low -= float2(spare, spare)
		high += float2(spare, spare)
		// The sweep is a fan that opens from where it sets off, between its first direction and
		// its last, the last to the left of the first. What lies wholly to the right of the first
		// or to the left of the last, by more than `spare`, is not met; nor is what lies outside
		// the box. Written out for cells, entries and triangles: a call for each costs more than
		// the test.
		let fan = first.x * last.y - first.y * last.x > 0.0
		let limitA = -spare * length(first)
		let limitB = -spare * length(last)
		clear(near)
		var n = 0
		while n < nodeCount
			let cell = nodes[n * NODE]
			var out = cell.z < low.x || cell.x > high.x || cell.w < low.y || cell.y > high.y
			if !out && fan
				// the corner of the box that lies furthest to the left of each line
				let leftA = first.x * ((first.x > 0.0 ? cell.w : cell.y) - start.y) - first.y * ((first.y > 0.0 ? cell.x : cell.z) - start.x)
				let rightB = last.y * ((last.y > 0.0 ? cell.z : cell.x) - start.x) - last.x * ((last.x > 0.0 ? cell.y : cell.w) - start.y)
				out = leftA < limitA || rightB < limitB
			let span = nodes[n * NODE + 1]
			if out
				n = int(span.z)
				continue
			let begins = int(span.x)
			for i in range(begins, begins + int(span.y))
				let box = entries[i * ENTRY + 1]
				if box.z < low.x || box.x > high.x || box.w < low.y || box.y > high.y
					continue
				if fan
					let leftA = first.x * ((first.x > 0.0 ? box.w : box.y) - start.y) - first.y * ((first.y > 0.0 ? box.x : box.z) - start.x)
					let rightB = last.y * ((last.y > 0.0 ? box.z : box.x) - start.x) - last.x * ((last.x > 0.0 ? box.y : box.w) - start.y)
					if leftA < limitA || rightB < limitB
						continue
				push(near, i)
			n ++
		clear(nearFlats)
		for i in range(flatCount)
			let one = flats[i * FLAT]
			let two = flats[i * FLAT + 1]
			let box = float4(min(min(one.x, one.z), two.x), min(min(one.y, one.w), two.y), max(max(one.x, one.z), two.x), max(max(one.y, one.w), two.y))
			if box.z < low.x || box.x > high.x || box.w < low.y || box.y > high.y
				continue
			if fan
				let leftA = first.x * ((first.x > 0.0 ? box.w : box.y) - start.y) - first.y * ((first.y > 0.0 ? box.x : box.z) - start.x)
				let rightB = last.y * ((last.y > 0.0 ? box.z : box.x) - start.x) - last.x * ((last.x > 0.0 ? box.y : box.w) - start.y)
				if leftA < limitA || rightB < limitB
					continue
			push(nearFlats, i)
		for r in range(from, to)
			let one = directions[r * 2]
			let two = directions[r * 2 + 1]
			let o = float3(one.x, one.y, one.z)
			let level = float3(two.x, two.y, 0.0)
			let heights = min(int(two.w), MOST)
			let slice = (two.z - one.w) / float(max(heights, 1))
			let reach = length(float2(two.x, two.y))
			// how far each ray of the direction rises over its run, worked out when first needed
			var risen = false
			// stopped at every height: nothing more can add to that
			let full = (1 << heights) - 1
			var mask = 0
			// The three tests of the shader for each entry near the sweep, the one most rays fail
			// first, written out here: a call for each costs more than the test.
			let level0 = o.z >= -FAR && o.z <= FAR
			let invX = level.x != 0.0 ? 1.0 / level.x : 0.0
			let invY = level.y != 0.0 ? 1.0 / level.y : 0.0
			let nearCount = length(near)
			for k in range(nearCount)
				if mask == full
					break
				let i = near[k]
				let wall = entries[i * ENTRY + 2]
				let wx = wall.x - o.x
				let wy = wall.y - o.y
				let den = level.x * wall.w - level.y * wall.z
				if den == 0.0
					continue
				let t = wx * wall.w - wy * wall.z
				let u = wx * level.y - wy * level.x
				if den > 0.0 ? !(t >= 0.0 && t <= den && u >= 0.0 && u <= den) : !(t <= 0.0 && t >= den && u <= 0.0 && u >= den)
					continue
				let at = t / den
				var inBoth = level0
				for part in range(2)
					let box = entries[i * ENTRY + part]
					var tmin = 0.0
					var tmax = 1.0
					if level.x == 0.0
						inBoth &&= o.x >= box.x && o.x <= box.z
					else
						let t0 = (box.x - o.x) * invX
						let t1 = (box.z - o.x) * invX
						tmin = max(tmin, min(t0, t1))
						tmax = min(tmax, max(t0, t1))
					if level.y == 0.0
						inBoth &&= o.y >= box.y && o.y <= box.w
					else
						let t0 = (box.y - o.y) * invY
						let t1 = (box.w - o.y) * invY
						tmin = max(tmin, min(t0, t1))
						tmax = min(tmax, max(t0, t1))
					inBoth &&= tmin < tmax
				if !inBoth
					continue
				let more = entries[i * ENTRY + 3]
				if (more.x == 1.0 && den > 0.0) || (more.x == 2.0 && den < 0.0)
					continue
				// a wall without a bottom and a top stops every ray that crosses its line
				if more.y <= -FAR && more.z >= FAR
					mask = full
					break
				if !risen
					// each ray's rise over its run is the tangent of its angle. The angles are equal steps
					// apart, so one sine and cosine are turned on by a step for each: a call per ray takes
					// longer than everything else here together
					var s = sin(one.w + slice * 0.5)
					var c = cos(one.w + slice * 0.5)
					let stepS = sin(slice)
					let stepC = cos(slice)
					for j in range(heights)
						rise[j] = s / c * reach
						let turned = s * stepC + c * stepS
						c = c * stepC - s * stepS
						s = turned
					risen = true
				for j in range(heights)
					let z = o.z + rise[j] * at
					if z >= more.y && z <= more.z
						mask |= 1 << j
			if mask != full && !empty(nearFlats)
				if !risen
					// each ray's rise over its run is the tangent of its angle. The angles are equal steps
					// apart, so one sine and cosine are turned on by a step for each: a call per ray takes
					// longer than everything else here together
					var s = sin(one.w + slice * 0.5)
					var c = cos(one.w + slice * 0.5)
					let stepS = sin(slice)
					let stepC = cos(slice)
					for j in range(heights)
						rise[j] = s / c * reach
						let turned = s * stepC + c * stepS
						c = c * stepC - s * stepS
						s = turned
				for k in range(length(nearFlats))
					let i = nearFlats[k]
					for j in range(heights)
						if crossesFlat(o, float3(two.x, two.y, rise[j]), flats[i * FLAT], flats[i * FLAT + 1])
							mask |= 1 << j
			masks[r] = mask
		from = to
