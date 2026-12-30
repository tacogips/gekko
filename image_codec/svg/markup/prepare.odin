package gekko_svg_markup

import "../../container"
import "base:runtime"

check :: proc(encoded: []u8, allocator := context.allocator) -> container.Error {
	_, err := inspect(encoded, allocator)
	return err
}

// Checks structural bounds and PNG streams. Native JPEG decoding and orientation
// are checked by svg.decode.
inspect :: proc(encoded: []u8, allocator := context.allocator) -> (Report, container.Error) {
	_, report, err := process(encoded, false, allocator)
	return report, err
}

// Returns bytes borrowed from encoded until it is released, or owned until prepared_destroy.
prepare :: proc(encoded: []u8, allocator := context.allocator) -> (Prepared, Report, container.Error) {
	return process(encoded, true, allocator)
}

prepared_destroy :: proc(prepared: ^Prepared) {
	if prepared == nil {return}
	if prepared.pictures != nil {delete(prepared.pictures, prepared.allocator)}
	if prepared.raster != nil {delete(prepared.raster, prepared.allocator)}
	if prepared.owned != nil {delete(prepared.owned, prepared.allocator)}
	prepared^ = {}
}

@(private)
allocate_document :: proc(doc: ^Document, counts: ^Document, allocator: runtime.Allocator) -> container.Error {
	nodes, node_err := make([]Node, counts.elements, allocator)
	if node_err != nil {return .Out_Of_Memory}
	doc.nodes = nodes
	if counts.identifiers > 0 {
		ids, err := make([]Identifier, counts.identifiers, allocator)
		if err != nil {return .Out_Of_Memory}
		doc.ids = ids
	}
	if counts.references > 0 {
		refs, err := make([]Reference, counts.references, allocator)
		if err != nil {return .Out_Of_Memory}
		doc.refs = refs
	}
	if counts.pattern_count > 0 {
		patterns, err := make([]Pattern, counts.pattern_count, allocator)
		if err != nil {return .Out_Of_Memory}
		doc.patterns = patterns
	}
	if counts.inline_images > 0 {
		pictures, err := make([]Picture, counts.inline_images, allocator)
		if err != nil {return .Out_Of_Memory}
		doc.pictures = pictures
	}
	if counts.raster_capacity > 0 {
		raster, err := make([]u8, counts.raster_capacity, allocator)
		if err != nil {return .Out_Of_Memory}
		doc.raster = raster
	}
	return .None
}

@(private)
destroy_document :: proc(doc: ^Document, allocator: runtime.Allocator) {
	if doc.patterns != nil {delete(doc.patterns, allocator)}
	if doc.pictures != nil {delete(doc.pictures, allocator)}
	if doc.raster != nil {delete(doc.raster, allocator)}
	if doc.refs != nil {delete(doc.refs, allocator)}
	if doc.ids != nil {delete(doc.ids, allocator)}
	if doc.nodes != nil {delete(doc.nodes, allocator)}
	doc^ = {}
}

@(private)
validate_rewrite :: proc(doc: ^Document) -> container.Error {
	for node in doc.nodes {
		if node.kind == "style" {
			validate_style(doc, node) or_return
		}
		if node.kind != "use" {continue}
		if node.in_text {return refuse(doc, .Placement, node.first)}
		attrs := use_attrs(doc, node, node.in_clip) or_return
		target := use_target(doc, node)
		if target < 0 {continue}
		if node.in_clip && !plain_shape(doc.nodes[target].kind) {
			return refuse(doc, .Clip, node.first)
		}
		viewport(doc, doc.nodes[target], attrs, node.first) or_return
	}
	return .None
}

@(private)
process :: proc(encoded: []u8, publish: bool, allocator: runtime.Allocator) -> (Prepared, Report, container.Error) {
	counts := Document{source = string(encoded)}
	err := read(&counts)
	if err != .None {return {}, {reason = .Markup}, err}

	report := Report{references = counts.references, elements = counts.elements}
	if counts.references > MAX_REFERENCES {
		report.reason = .References
		report.at = counts.reference_limit_at
		return {}, report, .Too_Large
	}
	// The prefix is retained on the no-rewrite path unless it contains the doctype.
	first := counts.first if counts.has_doctype else 0
	report.expanded_elements = counts.elements
	report.expanded_bytes = len(encoded)-first+64*counts.stars
	report.depth = counts.depth
	if report.expanded_bytes > MAX_EXPANDED_BYTES {
		report.reason, report.at = .Bytes, counts.first
		return {}, report, .Too_Large
	}
	rewrite := counts.uses > 0 || counts.stars > 0 || counts.images > 0 || counts.pattern_count > 0
	if counts.references == 0 && counts.uses == 0 && counts.images == 0 && counts.pattern_count == 0 && (!rewrite || !publish) {
		return {bytes = encoded[first:]}, report, .None
	}

	doc := Document{source = counts.source, report = report}
	defer destroy_document(&doc, allocator)
	err = allocate_document(&doc, &counts, allocator)
	if err != .None {return {}, report, err}
	err = read(&doc)
	if err != .None {return {}, {reason = .Markup}, err}
	sort_ids(&doc)
	if doc.images > 0 {
		err = read_pictures(&doc, allocator)
		if err != .None {return {}, doc.report, err}
	}
	if doc.references > 0 || doc.uses > 0 || doc.images > 0 || doc.pattern_count > 0 {
		cost, graph_err := visit(&doc, 0, 1, 0)
		if graph_err != .None {return {}, doc.report, graph_err}
		doc.report.expanded_elements = cost.elements
		doc.report.expanded_bytes = cost.bytes
		doc.report.depth = cost.height
		doc.report.pictures, doc.report.picture_pixels = cost.pictures, cost.pixels
	}
	if !rewrite {
		doc.report.expanded_bytes = max(doc.report.expanded_bytes, len(encoded)-first)
		return {bytes = encoded[first:]}, doc.report, .None
	}
	if doc.uses > 0 {
		err = validate_rewrite(&doc)
		if err != .None {return {}, doc.report, err}
	}
	if doc.pattern_count > 0 {
		err = resolve_patterns(&doc)
		if err != .None {return {}, doc.report, err}
		err = check_pattern_work(&doc)
		if err != .None {return {}, doc.report, err}
	}
	writer := Writer{doc = &doc}
	err = write_node(&writer, 0, false, false, false, {})
	if err != .None || !publish {return {}, doc.report, err}

	buffer, alloc_err := make([]u8, writer.size, allocator)
	if alloc_err != nil {return {}, doc.report, .Out_Of_Memory}
	writer = {doc = &doc, out = buffer}
	err = write_node(&writer, 0, false, false, false, {})
	if err != .None || writer.size != len(buffer) {
		delete(buffer, allocator)
		if err == .None {err = refuse(&doc, .Bytes, doc.first)}
		return {}, doc.report, err
	}
	prepared := Prepared{bytes = buffer, owned = buffer, allocator = allocator,
	                     pictures = doc.pictures, raster = doc.raster}
	doc.pictures, doc.raster = nil, nil
	return prepared, doc.report, .None
}
