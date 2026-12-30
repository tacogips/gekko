package gekko_svg_markup

import "../../container"
import "core:slice"

@(private)
refuse :: proc(doc: ^Document, reason: Reason, at: int) -> container.Error {
	doc.report.reason = reason
	doc.report.at = at
	#partial switch reason {
	case .References, .Depth, .Elements, .Bytes, .Pictures, .Tiles: return .Too_Large
	case .Base64: return .Malformed
	case: return .Unsupported
	}
}

@(private)
sort_ids :: proc(doc: ^Document) {
	slice.sort_by(doc.ids, proc(a, b: Identifier) -> bool {
		return a.node < b.node if a.name == b.name else a.name < b.name
	})
	for first := 0; first < len(doc.ids); {
		end := first+1
		for end < len(doc.ids) && doc.ids[end].name == doc.ids[first].name {end += 1}
		doc.ids[first].end = end
		doc.ids[first].paint_only = true
		for i in first..<end {
			if !gradient(doc.nodes[doc.ids[i].node].kind) {doc.ids[first].paint_only = false}
		}
		first = end
	}
}

@(private)
find_id :: proc "contextless" (doc: ^Document, id: string) -> int {
	first, end := 0, len(doc.ids)
	for first < end {
		mid := first+(end-first)/2
		if doc.ids[mid].name < id {first = mid+1} else {end = mid}
	}
	return first if first < len(doc.ids) && doc.ids[first].name == id else -1
}

@(private)
use_target :: proc(doc: ^Document, node: Node) -> int {
	if node.use_ref < 0 {return -1}
	id := find_id(doc, doc.refs[node.use_ref].name)
	return doc.ids[id].node if id >= 0 else -1
}

@(private)
gradient :: proc(kind: string) -> bool {
	return kind == "linearGradient" || kind == "radialGradient"
}

@(private)
paint_server :: proc(kind: string) -> bool {return gradient(kind) || kind == "pattern"}

@(private)
sum_within :: proc(a, b, cap: int) -> (int, bool) {
	if a > cap || b > cap-a {return 0, false}
	return a+b, true
}

@(private)
add_cost :: proc(doc: ^Document, total: ^Cost, extra: Cost, at: int) -> container.Error {
	elements, elements_ok := sum_within(total.elements, extra.elements, MAX_EXPANDED_ELEMENTS)
	if !elements_ok {return refuse(doc, .Elements, at)}
	bytes, bytes_ok := sum_within(total.bytes, extra.bytes, MAX_EXPANDED_BYTES)
	if !bytes_ok {return refuse(doc, .Bytes, at)}
	// Each child was already bounded. These sums fit int even before the cap.
	pictures := total.pictures + extra.pictures
	pixels := total.pixels + extra.pixels
	if !picture_budget(pictures, pixels) {return refuse(doc, .Pictures, at)}
	total.pictures, total.pixels = pictures, pixels
	total.elements = elements
	total.bytes = bytes
	total.height = max(total.height, extra.height)
	return .None
}

// A fan-out to duplicate identifiers is memoized separately from a use of the
// first identifier. Each bucket's members are scanned once across all references.
@(private)
visit_bucket :: proc(doc: ^Document, index, depth, from: int) -> (result: Cost, err: container.Error) {
	// lifetime: doc owns its fixed identifier array throughout traversal.
	bucket := &doc.ids[index]
	if bucket.state == .Active {return {}, refuse(doc, .Cycle, from)}
	if bucket.state == .Done {
		if depth+bucket.cost.height-1 > MAX_EXPANDED_DEPTH {return {}, refuse(doc, .Depth, from)}
		return bucket.cost, .None
	}
	bucket.state = .Active
	total: Cost
	for i in index..<bucket.end {
		target := doc.ids[i].node
		if i > index && doc.ids[i-1].node == target {continue}
		cost := visit(doc, target, depth, from) or_return
		if paint_server(doc.nodes[target].kind) {cost.elements, cost.bytes, cost.pictures, cost.pixels = 0, 0, 0, 0}
		add_cost(doc, &total, cost, from) or_return
	}
	bucket.cost, bucket.state = total, .Done
	return total, .None
}

@(private)
visit :: proc(doc: ^Document, index, depth, from: int) -> (result: Cost, err: container.Error) {
	// lifetime: doc owns its fixed node array throughout traversal.
	node := &doc.nodes[index]
	if node.state == .Active {return {}, refuse(doc, .Cycle, from)}
	if node.state == .Done {
		if depth+node.cost.height-1 > MAX_EXPANDED_DEPTH {return {}, refuse(doc, .Depth, from)}
		return node.cost, .None
	}
	box_candidate := doc.pattern_count > 0 && node.ref_first < node.ref_end &&
	                 (node.kind == "rect" || node.kind == "circle" || node.kind == "ellipse")
	levels := 2 if node.kind == "use" || node.kind == "image" || box_candidate else 1
	if depth+levels-1 > MAX_EXPANDED_DEPTH {return {}, refuse(doc, .Depth, node.first)}
	node.state = .Active
	own_bytes := node.last-node.first
	for child := index+1; child < node.next; child = doc.nodes[child].next {
		own_bytes -= doc.nodes[child].last-doc.nodes[child].first
	}
	if node.kind == "use" || node.kind == "image" {own_bytes += 64}
	if box_candidate {own_bytes += 256}
	if node.kind == "style" {own_bytes += 64*stroke_star_count(doc.source[node.tag_end:node.close])}
	if own_bytes > MAX_EXPANDED_BYTES {return {}, refuse(doc, .Bytes, node.first)}
	total := Cost{elements = levels, bytes = own_bytes}
	if node.picture >= 0 {
		picture := doc.pictures[node.picture]
		total.pictures, total.pixels = 1, int(picture.width)*int(picture.height)
	}
	for child := index+1; child < node.next; child = doc.nodes[child].next {
		cost := visit(doc, child, depth+levels, from) or_return
		add_cost(doc, &total, cost, node.first) or_return
	}
	for ref in node.ref_first..<node.ref_end {
		reference := doc.refs[ref]
		if node.kind == "use" && reference.href && ref != node.use_ref {continue}
		id := find_id(doc, reference.name)
		if id < 0 {continue}
		cost: Cost
		if node.kind == "use" && reference.href {
			target := doc.ids[id].node
			cost = visit(doc, target, depth+levels, node.first) or_return
			if paint_server(doc.nodes[target].kind) {cost.elements, cost.bytes, cost.pictures, cost.pixels = 0, 0, 0, 0}
		} else {
			cost = visit_bucket(doc, id, depth+levels, node.first) or_return
		}
		add_cost(doc, &total, cost, node.first) or_return
	}
	total.height += levels
	node.cost, node.state = total, .Done
	return total, .None
}
