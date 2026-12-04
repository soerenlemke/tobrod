package layout

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "../dom"
import "../svg"

// Turns a styled DOM into a "display list" of background boxes and positioned
// pieces of text, which the ui just has to draw. Simplified block and inline layout:
// - block elements stack vertically: CSS box model with margin, padding, width,
//   max-width, auto margins (centering) and collapsing vertical margins
// - inline text is split into words and wrapped into lines
// - a line is as high as its largest font, smaller text sits at the bottom
// layout knows nothing about fonts: text width comes from a Measure_Text proc,
// the ui passes one that asks raylib, the tests a fake one.

// One piece of text with a single style, x/y is its top left corner.
Text_Run :: struct {
	text:      string,
	x, y:      f32,
	width:     f32,
	font_size: f32,
	font:      Font,
	letter_spacing: f32, // px after every character
	color:     dom.Color,
	link:      string, // href of the surrounding <a>, as written in the page; "" if none
	hidden:    bool,   // visibility: hidden - takes up space, but is dropped in finish_line
	clip:      Clip,
	decoration: dom.Decoration, // underline etc., drawn by the ui with the text
	decoration_lead: f32,       // the lines also cover this much space before the run
	line_height: f32,           // of its text (line-height in px); the text sits in the middle
}

// A block box: background (alpha 0 = none) and borders. x/y/width/height is
// the border box (border + padding + content), the background fills all of it.
Box :: struct {
	x, y, width, height: f32,
	color:               dom.Color,
	border:              [dom.Edge]f32, // widths in px, 0 = none
	border_color:        [dom.Edge]dom.Color,
	clip:                Clip,
	radius:              [dom.Corner]f32, // rounded corners in px, see box_radius
	mask:                Box_Image,       // mask-image, see image_layer.odin
	background_image:    Box_Image,       // drawn over the background color
	shadows:             Box_Shadows,     // box-shadow, see image_layer.odin
}

// An <img>: where it goes and how big it is. The ui draws the decoded image
// there, or a placeholder while it is not loaded (yet).
Image_Item :: struct {
	src:                 string, // as written in the page, also the key for Image_Sizes
	svg:                 ^dom.Node, // an inline <svg>: the ui draws it from the DOM (src is "")
	x, y, width, height: f32,
	link:                string, // href of the surrounding <a>, "" if none
	hidden:              bool,   // visibility: hidden
	fade:                f32,    // opacity, as in dom.Style.fade: 0 = opaque
	transform:           Maybe(Matrix), // in its own coordinates: (0, 0) is its top left corner
	clip:                Clip,
}

// overflow: hidden cuts off what sticks out of a box. Every box, run and
// image of such a box refers to the clip rectangle it must be drawn in:
// 0 = none, otherwise Layout.clips[clip - 1] (in the coordinates of the
// layer the item is in). Nested clips are already intersected.
Clip :: distinct int

Clip_Rect :: struct {
	x, y, width, height: f32,
}

// Natural sizes of the images that are already loaded, by src as written in
// the page. Images not in the map get their size from the page or a placeholder.
Image_Sizes :: map[string]Natural_Size

// An SVG without width and height has no size of its own, only an aspect
// ratio (that of size): without a size from the page, such an <img> is as
// wide as its containing block.
Natural_Size :: struct {
	size:       [2]f32,
	ratio_only: bool,
}

// Owns all boxes, runs, images and their strings; destroy frees everything at once.
// Draw order: background, then boxes in order (parents before children), then
// images and runs.
Layout :: struct {
	arena:      virtual.Arena,
	background: dom.Color, // page background from <html> or <body> ("canvas")
	boxes:      [dynamic]Box,
	runs:       [dynamic]Text_Run,
	images:     [dynamic]Image_Item,
	viewport:   [2]f32, // the size this layout was made for (width, height of the page view)
	height:     f32,    // total content height
	layers:     [dynamic]Layer, // paint order of boxes, images and runs, see stacking.odin
	fixed:      Fixed_Layer, // position: fixed, drawn last and not scrolled
	clips:      [dynamic]Clip_Rect, // see Clip
}

// The clip rectangle of an item, false if it is not clipped.
clip_rect :: proc(l: ^Layout, clip: Clip) -> (Clip_Rect, bool) {
	if clip == 0 {
		return {}, false
	}
	return l.clips[clip - 1], true
}

// Elements with position: fixed stay where they are when the page scrolls.
// Their coordinates are relative to the top left of the viewport (the page
// view), not the page; the ui draws them after everything else.
Fixed_Layer :: struct {
	boxes:  [dynamic]Box,
	runs:   [dynamic]Text_Run,
	images: [dynamic]Image_Item,
	layers: [dynamic]Layer, // paint order, see stacking.odin
}

PAGE_BACKGROUND :: dom.Color{255, 255, 255, 255}

Measure_Text :: #type proc(text: string, font_size: f32, font: Font) -> f32

// Which of the ui's fonts a piece of text is drawn in.
Font :: struct {
	mono, bold, italic: bool,
}

font_of :: proc(style: dom.Style) -> Font {
	return {mono = style.font_family == .Mono, bold = style.font_weight >= BOLD_WEIGHT, italic = style.font_italic}
}

// The content area of text, what an inline background covers: about the
// height of the font's glyphs, independent of line-height.
CONTENT_AREA_FACTOR :: dom.NORMAL_LINE_HEIGHT
IMAGE_PLACEHOLDER_SIZE :: f32(16) // for an image whose size is not known (yet)
// Other replaced elements (video, iframe, canvas, ...) are 300x150 by default,
// like in every browser.
REPLACED_DEFAULT_SIZE :: [2]f32{300, 150}
BOLD_WEIGHT :: 600              // from this font-weight on we draw bold
FIT_TOLERANCE :: f32(0.01)      // px: text this much too wide still fits (rounding)

// viewport is the visible page area: its width is the page width, both
// together resolve vw/vh.
build :: proc(doc: ^dom.Document, viewport: [2]f32, measure: Measure_Text, image_sizes: Image_Sizes = nil) -> ^Layout {
	l := new(Layout)
	l.viewport = viewport
	width := viewport.x
	if err := virtual.arena_init_growing(&l.arena); err != nil {
		// out of memory: an empty layout is the best we can do
		return l
	}
	allocator := virtual.arena_allocator(&l.arena)
	l.runs.allocator = allocator
	l.boxes.allocator = allocator
	l.images.allocator = allocator
	l.clips.allocator = allocator
	l.background = PAGE_BACKGROUND

	// the page margin is no special case anymore: it is the default margin of body
	b := Builder {
		layout    = l,
		allocator = allocator,
		measure   = measure,
		left      = 0,
		right     = width,
		viewport  = viewport,
		image_sizes = image_sizes,
	}
	b.line.allocator = allocator
	b.line_images.allocator = allocator
	b.floats.allocator = allocator
	b.block_tops.allocator = allocator
	b.positioned.allocator = allocator
	b.containing.allocator = allocator
	b.fixed_waiting.allocator = allocator
	b.inline_fragments.allocator = allocator
	b.line_blocks.allocator = allocator
	measured := make(map[Measure_Key]f32)
	defer delete(measured)
	b.measured = &measured

	// the initial containing block: absolute elements without a positioned
	// ancestor are placed against the first screen of the page
	begin_containing_block(&b)
	layout_node(&b, doc.root)
	finish_line(&b)
	b.last_box = {width = viewport.x, height = viewport.y, index = -1}
	end_containing_block(&b)
	l.layers = resolve_layers(&b)
	l.height = max(b.y + b.pending_margin, b.overflow)
	place_fixed(&b) // they don't make the page taller
	for f in b.floats {
		l.height = max(l.height, f.y + f.height) // the page grows with its floats
	}
	return l
}

destroy :: proc(l: ^Layout) {
	virtual.arena_destroy(&l.arena)
	free(l)
}

// The link under a point of the page (layout coordinates), "" if there is none.
// The whole line box of a run counts, so clicks between the lines still hit.
// Fixed elements are on top: they are checked first, in viewport coordinates
// (scroll_y is how far the page is scrolled).
link_at :: proc(l: ^Layout, x, y: f32, scroll_y: f32 = 0) -> (link: string, ok: bool) {
	if link, ok = link_in(l, l.fixed.runs[:], l.fixed.images[:], x, y - scroll_y); ok {
		return
	}
	return link_in(l, l.runs[:], l.images[:], x, y)
}

@(private)
link_in :: proc(l: ^Layout, runs: []Text_Run, images: []Image_Item, x, y: f32) -> (link: string, ok: bool) {
	// a clipped part of a link is not there
	visible :: proc(l: ^Layout, clip: Clip, x, y: f32) -> bool {
		r, clipped := clip_rect(l, clip)
		return !clipped || x >= r.x && x <= r.x + r.width && y >= r.y && y <= r.y + r.height
	}
	for image in images {
		if image.link != "" && x >= image.x && x <= image.x + image.width && y >= image.y && y <= image.y + image.height && visible(l, image.clip, x, y) {
			return image.link, true
		}
	}
	for run in runs {
		if run.link == "" {
			continue
		}
		top := run.y - (run.line_height - run.font_size) / 2
		if x >= run.x && x <= run.x + run.width && y >= top && y <= top + run.line_height && visible(l, run.clip, x, y) {
			return run.link, true
		}
	}
	return "", false
}

@(private)
Builder :: struct {
	layout:         ^Layout,
	allocator:      mem.Allocator,
	measure:        Measure_Text,
	left, right:    f32,                 // horizontal space of the current block
	y:              f32,                 // top of the current line
	x:              f32,                 // where the next word goes
	line:           [dynamic]Text_Run,   // runs of the current line, y is set in finish_line
	pending_space:  bool,                // a collapsed space waiting for the next word
	space_style:    dom.Style,           // style of that space (for its width)
	pending_margin: f32,                 // collapsed vertical margin before the next line
	can_extend:     bool,                // the next word may be appended to the last run
	link:           string,              // href of the <a> we are in, "" outside of links
	block_tops:     [dynamic]Block_Top,  // one per open block, see flush_margin
	canvas_from_html: bool,              // <html> set the page background, <body> must not override it
	viewport:       [2]f32,
	text_align:     dom.Text_Align,      // of the block the current line belongs to
	line_images:    [dynamic]Image_Item, // images of the current line, y is set in finish_line
	pending_marker: Maybe(Pending_Marker), // list marker waiting for the first line of its li
	image_sizes:    Image_Sizes,
	extent:         f32, // rightmost edge of text and images so far (for measuring, see table.odin)
	measuring:      bool, // a trial layout to measure content width: no text-align
	line_left:      f32,  // the space of the current line: between the floats (see float.odin)
	line_right:     f32,
	floats:         [dynamic]Float_Box, // of the current block formatting context
	last_float_top: f32,  // a float is never placed above an earlier one
	unfloat:        ^dom.Node, // the float whose own box is being laid out right now
	offset:         [2]f32, // of the open position: relative inline elements, see layout_element
	positioned:     [dynamic]Positioned, // positioned elements, for the paint order (stacking.odin)
	seq:            int,                 // counts starts and ends of positioned elements
	using layer_state: Layer_State,      // opacity of the current layer (enter_layer)
	containing:     [dynamic]Containing_Block, // open positioned elements, see position.odin
	fixed_waiting:  [dynamic]Waiting_Absolute, // position: fixed, placed at the end
	inline_fragments: [dynamic]Inline_Fragment, // decorated inline elements on the current line, see inline.odin
	pending_inline_left: f32, // room the left side of inline elements wants before the next word
	marker_run:     int,  // index + 1 of the list marker in b.line, 0 = none
	line_blocks:    [dynamic]Inline_Block_Item, // inline blocks of the current line, see inline_block.odin
	last_box:       Placed_Box, // border box of the block (or table, flex container) laid out last
	overflow:       f32,  // bottom of absolute elements: the page grows with them
	measured:       ^map[Measure_Key]f32, // trial layouts done so far, shared by all builders of a build (see measure)
}

// The top edge of an open block. It is only known once the collapsed margin
// above it is applied (the top margin of the block may still collapse with
// the one of its first child), so it stays unresolved until then.
// A list marker belongs to the first line of its list item, which may be deep
// inside nested blocks (<li><div><a>...). So it waits until a line starts.
@(private)
Pending_Marker :: struct {
	text:  string,
	right: f32, // the content edge of the li: the marker hangs left of it
	style: dom.Style,
	scale: f32, // of the font size (the triangles of <summary> are big glyphs)
}

@(private)
Block_Top :: struct {
	y:        f32,
	resolved: bool,
}

@(private)
layout_node :: proc(b: ^Builder, node: ^dom.Node) {
	switch node.kind {
	case .Document:
		for child in node.children {
			layout_node(b, child)
		}
	case .Comment:
	case .Text:
		if dom.hidden_by_details(node) {
			return
		}
		style := node.parent.style
		switch {
		case dom.keeps_spaces(style.white_space):
			layout_pre_text(b, node.text, style)
		case style.white_space == .Pre_Line:
			// line breaks are kept, spaces collapse
			rest := node.text
			first := true
			for line in strings.split_iterator(&rest, "\n") {
				if !first {
					line_break(b, style)
				}
				first = false
				layout_text(b, line, style)
			}
		case:
			layout_text(b, node.text, style)
		}
	case .Element:
		layout_element(b, node)
	}
}

@(private)
layout_element :: proc(b: ^Builder, node: ^dom.Node) {
	style := node.style
	if style.display == .None {
		return
	}
	// out of the normal flow: absolute elements are placed when their
	// containing block is done, fixed ones at the very end (position.odin).
	// b.unfloat is the element being laid out as its own root.
	if style.position == .Absolute && node != b.unfloat {
		register_absolute(b, node)
		return
	}
	if style.position == .Fixed && node != b.unfloat {
		register_fixed(b, node)
		return
	}
	if style.float != .None && node != b.unfloat {
		layout_float(b, node)
		return
	}
	if node.tag == "br" {
		line_break(b, style)
		return
	}
	// placed in the line as a whole; inside, laid out as its own root below
	if (style.display == .Inline_Block || style.display == .Inline_Flex || style.display == .Inline_Grid) && node != b.unfloat && !is_replaced_element(node.tag) {
		layout_inline_block(b, node)
		return
	}

	// position: relative moves the element after the layout, without changing
	// the place of anything else. Blocks are moved as a whole when they are
	// done; inline content is still waiting in the current line, so its runs
	// and images remember the offset until finish_line places them.
	// (defer is per block in Odin, so these are at proc level.)
	offset := relative_offset(b, style)
	moves_as_block := style.position == .Relative && (style.display != .Inline || style.float != .None) && !is_replaced_element(node.tag)
	// opacity: a block gets a layer that is drawn as a group (stacking.odin);
	// absolute and fixed ones get it in layout_absolute
	groups := has_own_opacity(node) && style.position != .Absolute && style.position != .Fixed &&
		(style.display != .Inline || style.float != .None) && !is_replaced_element(node.tag) && !b.measuring
	// transform: also a stacking context (transform.odin); inline elements can't be transformed
	transformed := style.transform.count > 0 && style.position != .Absolute && style.position != .Fixed &&
		(style.display != .Inline || style.float != .None) && !is_replaced_element(node.tag) && !b.measuring
	layered := moves_as_block || groups || transformed
	// overflow: hidden cuts off the content when the element is done: after a
	// relative shift (this defer runs after the one below)
	clips_x, clips_y := clips_overflow(style)
	clips := (clips_x || clips_y) && !b.measuring && style.display != .Inline && !is_replaced_element(node.tag)
	if (layered || clips) && style.float == .None {
		finish_line(b) // the lines before belong to the parent
	}
	clipped := display_range_start(b)
	defer if clips {
		clipped = display_range_end(b, clipped)
		clip_contents(b, clipped, clips_x, clips_y, offset if moves_as_block else {})
	}
	moved := display_range_start(b)
	pre := b.seq
	z := style.z_index if moves_as_block else nil
	if (groups || transformed) && z == nil {
		z = 0 // opacity < 1 and transform make a stacking context
	}
	layer_state: Layer_State
	layer_fade: f32
	if layered {
		b.seq += 1
		layer_state, layer_fade = enter_layer(b, style, z != nil)
	}
	defer if layered {
		moved = display_range_end(b, moved)
		shift_items(b, moved, offset.y, offset.x)
		leave_layer(b, layer_state)
		transform: Maybe(svg.Matrix)
		anchor: [2]f32
		if transformed {
			box := b.last_box // the element's own border box, before the relative shift
			box.x += offset.x
			box.y += offset.y
			transform, anchor = apply_element_transform(b, style, moved, box)
		}
		add_positioned(b, moved, z, pre, layer_fade, transform, anchor)
	}
	inline_offset := offset if !moves_as_block else {}
	if style.display == .Inline && node.parent != nil {
		inline_offset.y += baseline_shift(style.vertical_align, node.parent.style.font_size)
	}
	if inline_offset != {} {
		b.offset += inline_offset
		b.can_extend = false // a run must not continue across the edge
	}
	defer if inline_offset != {} {
		b.offset -= inline_offset
		b.can_extend = false
	}

	// Everything inside an <a href> belongs to that link (the innermost one wins).
	// Note: defer is scoped to the block in Odin, so it must be at proc level here,
	// inside the if it would restore the link right away.
	outer_link := b.link
	defer b.link = outer_link
	if node.tag == "a" {
		if href, ok := dom.attribute(node, "href"); ok {
			b.link = strings.clone(href, b.allocator)
		}
	}

	if is_replaced_element(node.tag) && style.display != .None {
		layout_image(b, node)
		return
	}

	// a positioned element is the containing block of the absolute elements
	// inside it; they are placed when it is done (before a relative shift,
	// which then moves them along)
	out_of_flow := style.position == .Absolute || style.position == .Fixed
	is_container := style.position != .Static && !b.measuring && (style.display != .Inline || out_of_flow)
	if is_container {
		begin_containing_block(b)
	}
	defer if is_container {
		end_containing_block(b)
	}

	if style.display == .Table {
		layout_table(b, node)
		return
	}
	if dom.is_flex_container(style.display) {
		layout_flex(b, node)
		return
	}
	if dom.is_grid_container(style.display) {
		layout_grid(b, node)
		return
	}

	// (table rows and cells outside of a table are laid out like blocks;
	// absolute and fixed elements are blocks, too)
	if style.display == .Inline && !out_of_flow {
		decorated := inline_decorated(style)
		if decorated {
			begin_inline(b, node)
		}
		for child in node.children {
			layout_node(b, child)
		}
		if decorated {
			end_inline(b, node)
		}
		return
	}

	layout_block(b, node)
}

// A block or list item: the CSS box model, simplified (box-sizing is
// always content-box).
@(private)
layout_block :: proc(b: ^Builder, node: ^dom.Node) {
	finish_line(b)
	style := node.style
	font_size := style.font_size
	available := b.right - b.left // width of the containing block

	// all percentages (even vertical ones) refer to the width of the containing block
	// padding and border both sit between the margin and the content; for the
	// width calculation and margin collapsing they behave the same, so "inset"
	// is their sum
	margin, padding, border, inset: [dom.Edge]f32
	for edge in dom.Edge {
		margin[edge] = dom.resolve_length(style.margin[edge], font_size, available, b.viewport)
		padding[edge] = max(dom.resolve_length(style.padding[edge], font_size, available, b.viewport), 0) // calc() can be negative
		border[edge] = dom.border_width_px(style.border[edge], font_size, b.viewport)
		inset[edge] = padding[edge] + border[edge]
	}

	// horizontal: content width first, then auto margins take what is left
	inset_x := inset[.Left] + inset[.Right]
	width, has_width := specified_width(b, style, available, inset_x)
	if !has_width {
		width = available - margin[.Left] - margin[.Right] - inset_x
	}
	width = clamp_width(b, style, available, inset_x, width)

	left_auto := style.margin[.Left].unit == .Auto || centered_by_parent(node)
	right_auto := style.margin[.Right].unit == .Auto || centered_by_parent(node)
	free := available - width - inset[.Left] - inset[.Right] - margin[.Left] - margin[.Right]
	if free > 0 {
		if left_auto && right_auto {
			margin[.Left] += free / 2 // margin: 0 auto -> centered
		} else if left_auto {
			margin[.Left] += free // pushed to the right
		}
	}
	box_x := b.left + margin[.Left]
	box_width := inset[.Left] + width + inset[.Right]

	// vertical: the top margin joins the pending (collapsing) margin. Padding or
	// a border separates this block from its children, so then the margin is
	// applied now.
	add_margin(b, margin[.Top])
	if style.clear != .None {
		// below the floats (the margin above is then applied right away)
		if y := clear_y(b, style.clear); y > b.y + b.pending_margin {
			flush_margin(b)
			b.y = y
		}
	}
	append(&b.block_tops, Block_Top{})
	if inset[.Top] > 0 {
		flush_margin(b)
		b.y += inset[.Top]
	}

	// html and body paint their background on the whole page ("canvas")
	box_background := style.background
	if box_background[3] > 0 && (node.tag == "html" || node.tag == "body") {
		if node.tag == "html" || !b.canvas_from_html {
			b.layout.background = box_background
		}
		b.canvas_from_html ||= node.tag == "html"
		box_background = {}
	}

	// reserve the box slot now: parents are drawn before their children
	has_border := border[.Top] > 0 || border[.Right] > 0 || border[.Bottom] > 0 || border[.Left] > 0
	box_index := -1
	if (box_background[3] > 0 || has_border || style.background_image.image != "" || style.box_shadow.count > 0) && style.visibility == .Visible {
		append(&b.layout.boxes, Box{})
		box_index = len(b.layout.boxes) - 1
	}

	old_left, old_right, old_align := b.left, b.right, b.text_align
	b.left = box_x + inset[.Left]
	b.right = b.left + width
	b.x = b.left
	b.text_align = style.text_align

	if style.display == .List_Item {
		set_pending_marker(b, node)
	}
	// measuring (shrink-to-fit): a block inside the measured box reaches as
	// far as its own content plus its right padding, border and margin - not
	// just to its text. Not the measured box itself (b.unfloat): its callers
	// add its own sides, and a flex item wants its content size, not its width.
	adds_own_sides := b.measuring && node != b.unfloat
	outer_extent := b.extent
	if adds_own_sides {
		b.extent = b.left
	}
	for child in node.children {
		layout_node(b, child)
	}

	finish_line(b)
	if style.display == .List_Item {
		b.pending_marker = nil // an empty list item: no line got the marker
	}
	if adds_own_sides {
		right := b.extent + inset[.Right]
		if has_width {
			right = box_x + box_width
		}
		b.extent = max(outer_extent, right + margin[.Right])
	}
	apply_block_height(b, style, inset[.Top], inset[.Top] + inset[.Bottom], available)
	if inset[.Bottom] > 0 {
		flush_margin(b) // the bottom margin of the last child stays inside
		b.y += inset[.Bottom]
	}

	top := pop(&b.block_tops)
	if !top.resolved {
		top.y = b.y // no content and no padding: an empty box
	}
	b.last_box = {box_x, top.y, box_width, b.y - top.y, border, box_index}
	if box_index >= 0 {
		box := Box{box_x, top.y, box_width, b.y - top.y, box_background, border, {}, 0, box_radius(b, style, box_width, b.y - top.y), {}, {}, {}}
		set_box_colors(b, &box, style, box_background)
		b.layout.boxes[box_index] = box
	}

	b.left, b.right, b.text_align = old_left, old_right, old_align
	b.x = b.left
	add_margin(b, margin[.Bottom])
}

// height, min-height and max-height: moves y to the bottom of the content box.
// Content taller than the box overflows (it stays visible, like overflow:
// visible), the next block then starts at the box's bottom.
@(private)
apply_block_height :: proc(b: ^Builder, style: dom.Style, inset_top, inset_y, available: f32) {
	height, has_height := block_height(b, style, style.height, available, inset_y)
	min_height, has_min := block_height(b, style, style.min_height, available, inset_y)
	max_height, has_max := block_height(b, style, style.max_height, available, inset_y)
	has_min = has_min && min_height > 0
	if !has_height && !has_min && !has_max {
		return
	}
	// a box with a height keeps the bottom margin of its last child inside;
	// this also fixes the top of the box if it is still empty
	flush_margin(b)
	content_top := b.block_tops[len(b.block_tops) - 1].y + inset_top
	h := height if has_height else b.y - content_top
	if has_max {
		h = min(h, max_height)
	}
	if has_min {
		h = max(h, min_height) // min-height wins over max-height
	}
	b.y = content_top + max(h, 0)
}

// A height in px, or false for auto. Percentages would refer to the height
// of the containing block, which is usually not known (auto), so they count
// as auto.
@(private)
block_height :: proc(b: ^Builder, style: dom.Style, length: dom.Length, available, inset_y: f32) -> (f32, bool) {
	if length.unit == .Auto || dom.has_percent(length) {
		return 0, false
	}
	return content_size(b, style, length, available, inset_y), true // box-sizing
}

// Normal text: whitespace collapses to single spaces, lines wrap at spaces.
@(private)
layout_text :: proc(b: ^Builder, text: string, style: dom.Style) {
	if len(text) == 0 {
		return
	}
	if is_space(text[0]) {
		request_space(b, style)
	}
	rest := text
	first := true
	for word in next_word(&rest) {
		if !first {
			request_space(b, style)
		}
		place_word(b, word, style)
		first = false
	}
	if !first && is_space(text[len(text) - 1]) {
		request_space(b, style)
	}
}

// Text with white-space: pre or pre-wrap: spaces and line breaks are kept;
// long lines only wrap with pre-wrap (place_word decides).
@(private)
layout_pre_text :: proc(b: ^Builder, text: string, style: dom.Style) {
	rest := text
	first_line := true
	for line in strings.split_iterator(&rest, "\n") {
		if !first_line {
			line_break(b, style)
		}
		first_line = false

		i := 0
		for i < len(line) {
			start := i
			if line[i] == ' ' || line[i] == '\t' {
				for i < len(line) && (line[i] == ' ' || line[i] == '\t') {
					i += 1
				}
				spaces, _ := strings.replace_all(line[start:i], "\t", "    ", context.temp_allocator)
				place_spaces(b, spaces, style)
			} else {
				for i < len(line) && line[i] != ' ' && line[i] != '\t' {
					i += 1
				}
				place_word(b, strings.trim_right(line[start:i], "\r"), style)
			}
		}
	}
}

@(private)
request_space :: proc(b: ^Builder, style: dom.Style) {
	// no space at the start of a line
	if line_empty(b) {
		return
	}
	b.pending_space = true
	b.space_style = style
}

// Places a word on the current line, wrapping first if it doesn't fit; a
// word too long for a line is broken if overflow-wrap/word-break allow it.
@(private)
place_word :: proc(b: ^Builder, word: string, style: dom.Style) {
	if len(word) == 0 {
		return
	}
	word := transform_text(word, style.text_transform)
	// a word can have places to wrap inside it, like a space without the space:
	// after a hyphen or a slash followed by a letter ("well-|known", "a/|path")
	rest := word
	for len(rest) > 0 {
		part := rest
		if dom.wraps(style.white_space) {
			part = rest[:soft_break(rest)]
		}
		rest = rest[len(part):]
		// break-word doesn't make the min-content smaller: not while measuring
		breakable := style.overflow_wrap != .Normal && dom.wraps(style.white_space) && !(style.overflow_wrap == .Break_Word && b.measuring)
		if !breakable || !place_broken_word(b, part, style) {
			place_text(b, part, style)
		}
	}
}

// Where the first part of a word ends: after the first hyphen or slash
// that has a letter before and after it, else the whole word.
@(private)
soft_break :: proc(word: string) -> int {
	for i in 1 ..< len(word) - 1 {
		if (word[i] == '-' || word[i] == '/') && is_letter(word[i - 1]) && is_letter(word[i + 1]) {
			return i + 1
		}
	}
	return len(word)
}

@(private)
is_letter :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80 // also non-ASCII letters
}

// The width of text including letter-spacing (after every character).
@(private)
text_width :: proc(b: ^Builder, text: string, style: dom.Style) -> f32 {
	return b.measure(text, style.font_size, font_of(style)) + style.letter_spacing * f32(utf8.rune_count_in_string(text))
}

// A word that doesn't fit, broken between letters into pieces that do.
// Returns false if it isn't needed (the word fits on this line, or - unless
// break-all - on the next one): then it is placed as usual. Floats next to
// the line are not taken into account.
@(private)
place_broken_word :: proc(b: ^Builder, word: string, style: dom.Style) -> bool {
	break_all := style.overflow_wrap == .Break_All
	// a shrink-to-fit box is exactly as wide as its measured text; rounding
	// must not make that text "too long" and break it
	full := b.right - b.left + FIT_TOLERANCE
	space := pending_width(b)
	if line_empty(b) {
		space = b.pending_inline_left
	}
	width := text_width(b, word, style)
	if (line_empty(b) || b.x + space + width <= b.line_right + FIT_TOLERANCE) && width <= full - space {
		return false // fits where it is
	}
	if !break_all && width <= full {
		return false // fits on the next line: place_text wraps
	}

	rest := word
	for len(rest) > 0 {
		room := full - b.pending_inline_left
		if !line_empty(b) {
			if !break_all {
				finish_line(b) // break-word: the long word starts a line of its own
				continue
			}
			room = b.line_right + FIT_TOLERANCE - b.x - pending_width(b)
		}
		// the longest beginning that fits, at least one letter on an empty line
		cut := 0
		for i in 0 ..< len(rest) {
			if i > 0 && utf8.rune_start(rest[i]) {
				if text_width(b, rest[:i], style) > room {
					break
				}
				cut = i
			}
		}
		if text_width(b, rest, style) <= room {
			cut = len(rest)
		}
		if cut == 0 {
			if !line_empty(b) {
				finish_line(b)
				continue
			}
			_, cut = utf8.decode_rune_in_string(rest)
		}
		place_text(b, rest[:cut], style)
		rest = rest[cut:]
		if len(rest) > 0 {
			finish_line(b)
		}
	}
	return true
}

// The space (and padding etc. of inline elements) waiting before the next word.
@(private)
pending_width :: proc(b: ^Builder) -> f32 {
	space: f32 = b.pending_inline_left
	if b.pending_space {
		space += text_width(b, " ", b.space_style)
	}
	return space
}

// Places a piece of text on the current line, wrapping first if it doesn't fit.
@(private)
place_text :: proc(b: ^Builder, word: string, style: dom.Style) {
	font := font_of(style)
	width := text_width(b, word, style)

	space_width: f32 = 0
	if b.pending_space {
		space_width = text_width(b, " ", b.space_style)
	}
	inline_left := b.pending_inline_left // padding etc. of inline elements starting here

	// wrap (unless white-space forbids it); a word wider than the line stays
	// alone on its line
	if !line_empty(b) && dom.wraps(style.white_space) && b.x + space_width + inline_left + width > b.line_right {
		finish_line(b)
		space_width = 0
	}
	if line_empty(b) {
		line_height := dom.line_height_px(style)
		start_line(b, line_height)
		fit_line(b, inline_left + width, line_height) // below a float if it doesn't fit next to it
		space_width = 0
	}
	only_space := space_width // without the padding etc. of inline elements
	space_width += take_inline_left(b)

	// same style as the previous run: extend it instead of starting a new one
	if b.can_extend && len(b.line) > 0 {
		last := &b.line[len(b.line) - 1]
		if b.can_extend && same_style(b, last^, style) && last.link == b.link && last.hidden == (style.visibility == .Hidden) {
			separator := " " if space_width > 0 else ""
			last.text = strings.concatenate({last.text, separator, word}, b.allocator)
			b.x += space_width + width
			last.width = b.x - last.x
			b.pending_space = false
			return
		}
	}

	append(&b.line, Text_Run {
		text      = strings.clone(word, b.allocator),
		x         = b.x + space_width + b.offset.x,
		y         = b.offset.y, // the line's y is added in finish_line
		width     = width,
		font_size = style.font_size,
		font      = font,
		letter_spacing = style.letter_spacing,
		color     = dom.faded(style.color, item_fade(b, style)),
		link      = b.link,
		hidden    = style.visibility == .Hidden,
		decoration = faded_decoration(b, style),
		line_height = dom.line_height_px(style),
		// a space that is itself decorated (inside the same link) is drawn
		// with the line, like "with a" -> "bold" in <a>with a <b>bold</b></a>
		decoration_lead = only_space if b.pending_space && b.space_style.decoration == style.decoration else 0,
	})
	b.x += space_width + width
	b.pending_space = false
	b.can_extend = true
}

// Preserved spaces (in <pre>) only move the cursor; dropped at a wrap.
@(private)
place_spaces :: proc(b: ^Builder, spaces: string, style: dom.Style) {
	if line_empty(b) {
		start_line(b, dom.line_height_px(style))
	}
	b.x += text_width(b, spaces, style)
	b.pending_space = false
	b.can_extend = false // the run would lose the exact spacing
}

// The marker of a list item, placed on its first line (see start_line).
@(private)
set_pending_marker :: proc(b: ^Builder, node: ^dom.Node) {
	style := node.style
	marker: string
	scale: f32 = 1
	switch style.list_style {
	case .Disc:
		marker = "•"
	case .Circle:
		marker = "◦"
	case .Square:
		marker = "▪"
	case .Decimal:
		marker = fmt.aprintf("%d.", list_index(node), allocator = b.allocator)
	case .Disclosure_Closed:
		marker = "▶"
		scale = 0.6
	case .Disclosure_Open:
		marker = "▼"
		scale = 0.6
	case .None:
		b.pending_marker = nil
		return
	}
	b.pending_marker = Pending_Marker{marker, b.left, style, scale}
}

// The marker hangs left of the content (list-style-position: outside), or
// with inside it is the first thing in the line.
@(private)
place_marker :: proc(b: ^Builder, marker: Pending_Marker) {
	style := marker.style
	font := font_of(style)
	gap := b.measure(" ", style.font_size, font)
	font_size := style.font_size * marker.scale
	width := b.measure(marker.text, font_size, font)
	x := marker.right - gap - width
	if style.list_inside {
		x = b.x
		b.x += width + gap
	} else {
		b.marker_run = len(b.line) + 1 // stays where it is with text-align
	}
	append(&b.line, Text_Run {
		text      = marker.text,
		x         = x,
		width     = width,
		// a smaller marker (the triangle of <summary>) doesn't make the line
		// higher, and is centered on the text instead of sitting on the baseline
		y           = -(style.font_size - font_size) / 2,
		line_height = dom.line_height_px(style) - style.font_size + font_size,
		font_size = font_size,
		font      = font,
		color     = dom.faded(style.color, item_fade(b, style)),
		hidden    = style.visibility == .Hidden,
	})
}

// A <br> or a newline in <pre>: ends the line; on an empty line it adds an empty one.
@(private)
line_break :: proc(b: ^Builder, style: dom.Style) {
	if line_empty(b) {
		start_line(b, dom.line_height_px(style))
		b.y += dom.line_height_px(style)
		b.x = b.left
		return
	}
	finish_line(b)
}

// First content on a line: the collapsed margin above becomes real space now,
// and the line gets the space next to the floats at its height.
@(private)
start_line :: proc(b: ^Builder, height: f32) {
	if !line_empty(b) {
		return
	}
	flush_margin(b)
	b.line_left, b.line_right = line_bounds(b, b.y, height)
	b.x = b.line_left
	b.can_extend = false
	if marker, ok := b.pending_marker.?; ok {
		b.pending_marker = nil
		place_marker(b, marker)
	}
}

// Applies the collapsed margin. Now the top edges of all blocks that were
// still waiting for it are known: they all start here.
@(private)
flush_margin :: proc(b: ^Builder) {
	b.y += b.pending_margin
	b.pending_margin = 0
	#reverse for &top in b.block_tops {
		if top.resolved {
			break // everything further out was resolved before
		}
		top = {b.y, true}
	}
}

// Fixes the vertical position of all runs of the line and moves y down.
@(private)
finish_line :: proc(b: ^Builder) {
	if line_empty(b) {
		return
	}
	// as high as the largest font or image on it; text and images sit on the
	// bottom of that, the "baseline" of the line. Inline blocks can hang
	// below it (their padding and border under their last line of text).
	block_above, below := line_block_extent(b)
	line_height := block_above
	for run in b.line {
		line_height = max(line_height, run.line_height)
	}
	for image in b.line_images {
		line_height = max(line_height, image.height)
	}

	// text-align: move the line by the free space (or half of it). List markers
	// hang left of b.left and stay where they are.
	// (not while measuring: centering in an "infinitely" wide trial layout
	// would move the content far to the right and make it look huge)
	align_shift: f32 = 0
	if b.text_align != .Left && !b.measuring {
		line_end := b.line_left
		for run in b.line {
			if run.x >= b.left {
				line_end = max(line_end, run.x + run.width)
			}
		}
		for image in b.line_images {
			line_end = max(line_end, image.x + image.width)
		}
		for item in b.line_blocks {
			line_end = max(line_end, item.x + item.width)
		}
		shift := max(b.line_right - line_end, 0)
		if b.text_align == .Center || b.text_align == .Legacy_Center {
			shift /= 2
		}
		for &run in b.line {
			if run.x >= b.left {
				run.x += shift
			}
		}
		for &image in b.line_images {
			image.x += shift
		}
		align_shift = shift
	}

	for &run in b.line {
		// bottom-align smaller text, centered in its own line box
		own_height := run.line_height
		run.y += b.y + (line_height - own_height) + (own_height - run.font_size) / 2
		b.extent = max(b.extent, run.x + run.width)
		if !run.hidden {
			append(&b.layout.runs, run)
		}
	}
	// images sit on the bottom of the line, like text
	for &image in b.line_images {
		image.y += b.y + line_height - image.height
		b.extent = max(b.extent, image.x + image.width)
		if !image.hidden {
			append(&b.layout.images, image)
		}
	}
	place_inline_boxes(b, b.y, line_height)
	place_line_blocks(b, align_shift, b.y + line_height)
	clear(&b.line)
	clear(&b.line_images)
	b.marker_run = 0
	b.y += line_height + below
	b.x = b.left
	b.pending_space = false
}

@(private)
line_empty :: proc(b: ^Builder) -> bool {
	return len(b.line) == 0 && len(b.line_images) == 0 && len(b.line_blocks) == 0
}

// An image is an inline box with a fixed size: it is placed in the line like
// a (big) word, wraps like one, and makes the line as high as itself.
@(private)
layout_image :: proc(b: ^Builder, node: ^dom.Node) {
	src := image_source(node)
	width, height := image_size(b, node, src)

	space_width: f32 = 0
	if b.pending_space {
		space_width = text_width(b, " ", b.space_style)
	}
	inline_left := b.pending_inline_left
	if !line_empty(b) && wraps_before(node) && b.x + space_width + inline_left + width > b.line_right {
		finish_line(b)
		space_width = 0
	}
	if line_empty(b) {
		start_line(b, height)
		fit_line(b, inline_left + width, height)
		space_width = 0
	}
	space_width += take_inline_left(b)

	append(&b.line_images, Image_Item {
		src    = strings.clone(src, b.allocator),
		x      = b.x + space_width + b.offset.x,
		y      = b.offset.y, // the line's y is added in finish_line
		width  = width,
		height = height,
		svg    = node if node.tag == "svg" else nil,
		link   = b.link,
		hidden = node.style.visibility == .Hidden,
		fade   = item_fade(b, node.style),
		transform = image_transform(b, node.style, width, height),
	})
	b.x += space_width + width
	b.pending_space = false
	b.can_extend = false // text after the image starts a new run
}

// The size of an image, like a browser picks it:
// 1. CSS width/height, 2. the width/height attributes, 3. the natural size of
// the loaded image. If only one side is given, the other keeps the aspect
// ratio of the image. Unknown sides get the placeholder size. max-width
// shrinks the image, keeping its proportions (often max-width: 100%).
@(private)
image_size :: proc(b: ^Builder, node: ^dom.Node, src: string) -> (width, height: f32) {
	style := node.style
	available := b.right - b.left

	w, h: Maybe(f32)
	if style.width.unit != .Auto {
		w = dom.resolve_length(style.width, style.font_size, available, b.viewport)
	} else if v, ok := attribute_px(node, "width"); ok {
		w = v
	}
	// percentages of a height would need the height of the containing block
	if style.height.unit != .Auto && !dom.has_percent(style.height) {
		h = dom.resolve_length(style.height, style.font_size, available, b.viewport)
	} else if v, ok := attribute_px(node, "height"); ok {
		h = v
	}

	entry, loaded := b.image_sizes[src]
	if node.tag == "svg" {
		// an inline <svg> knows its size right away
		size, has_size := svg.natural_size(node)
		entry, loaded = Natural_Size{size, !has_size}, true
	}
	natural := entry.size
	if loaded && natural.x > 0 && natural.y > 0 {
		ratio := natural.y / natural.x
		switch {
		case w == nil && h == nil && entry.ratio_only:
			w = available
			h = available * ratio
		case w == nil && h == nil:
			w, h = natural.x, natural.y
		case h == nil:
			h = w.? * ratio
		case w == nil:
			w = h.? / ratio
		}
	}
	placeholder := [2]f32{IMAGE_PLACEHOLDER_SIZE, IMAGE_PLACEHOLDER_SIZE} if node.tag == "img" else REPLACED_DEFAULT_SIZE
	width = w.? or_else placeholder.x
	height = h.? or_else placeholder.y

	if style.max_width.unit != .Auto {
		max_width := dom.resolve_length(style.max_width, style.font_size, available, b.viewport)
		if width > max_width && width > 0 {
			height *= max_width / width
			width = max_width
		}
	}
	return max(width, 0), max(height, 0)
}

// "Replaced elements": their content comes from outside the page (an image, a
// video, another page...), the layout only reserves a rectangle for them.
is_replaced_element :: proc(tag: string) -> bool {
	switch tag {
	case "img", "video", "iframe", "canvas", "embed", "object", "svg":
		return true
	}
	return false
}

// The picture to show for a replaced element: the image of <img>, the
// preview of a <video> ("poster"); others get a placeholder (an inline <svg>
// is drawn from its own elements, see Image_Item.svg). Also the key for
// Image_Sizes.
image_source :: proc(node: ^dom.Node) -> string {
	switch node.tag {
	case "img":
		src, _ := dom.attribute(node, "src")
		return src
	case "video":
		poster, _ := dom.attribute(node, "poster")
		return poster
	}
	return ""
}

// width="200" -> 200. Percentages and junk are ignored.
@(private)
attribute_px :: proc(node: ^dom.Node, name: string) -> (value: f32, ok: bool) {
	text := dom.attribute(node, name) or_return
	text = strings.trim_suffix(strings.trim_space(text), "px")
	value = strconv.parse_f32(text) or_return
	return value, value >= 0
}

// Adjacent vertical margins collapse: the larger one wins instead of adding up.
@(private)
add_margin :: proc(b: ^Builder, margin: f32) {
	b.pending_margin = max(b.pending_margin, margin)
}

@(private)
same_style :: proc(b: ^Builder, run: Text_Run, style: dom.Style) -> bool {
	// the colors as the run has them: faded by opacity
	return run.font_size == style.font_size && run.font == font_of(style) && run.color == dom.faded(style.color, item_fade(b, style)) &&
		run.letter_spacing == style.letter_spacing && run.decoration == faded_decoration(b, style)
}

// 1-based position of a list item among its <li> siblings.
@(private)
list_index :: proc(node: ^dom.Node) -> int {
	index := 0
	for sibling in node.parent.children {
		if sibling.kind == .Element && sibling.tag == "li" {
			index += 1
		}
		if sibling == node {
			break
		}
	}
	return index
}

@(private)
is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

// Whether the line may wrap before an image or inline block: that is up to
// the white-space of the text it stands in (its parent's), not its own (an
// <input> keeps its own text on one line, but can still wrap as a whole).
@(private)
wraps_before :: proc(node: ^dom.Node) -> bool {
	return node.parent == nil || dom.wraps(node.parent.style.white_space)
}

// text-transform on a word. capitalize: the first letter of each word.
@(private)
transform_text :: proc(word: string, transform: dom.Text_Transform) -> string {
	switch transform {
	case .None:
	case .Uppercase:
		return strings.to_upper(word, context.temp_allocator)
	case .Lowercase:
		return strings.to_lower(word, context.temp_allocator)
	case .Capitalize:
		first, size := utf8.decode_rune_in_string(word)
		if unicode.is_lower(first) {
			return strings.concatenate({strings.to_upper(word[:size], context.temp_allocator), word[size:]}, context.temp_allocator)
		}
	}
	return word
}

// The next word of text, split at white space as CSS sees it: unlike
// strings.fields, not at a no-break space (U+00A0), which stays in the word.
@(private)
next_word :: proc(rest: ^string) -> (word: string, ok: bool) {
	start := 0
	for start < len(rest) && is_space(rest[start]) {
		start += 1
	}
	if start == len(rest) {
		rest^ = ""
		return "", false
	}
	end := start
	for end < len(rest) && !is_space(rest[end]) {
		end += 1
	}
	word = rest[start:end]
	rest^ = rest[end:]
	return word, true
}

// <center> (or align="center") around a block centers it, as if its side
// margins were auto - unless they are set.
@(private)
centered_by_parent :: proc(node: ^dom.Node) -> bool {
	if node.parent == nil || node.parent.style.text_align != .Legacy_Center {
		return false
	}
	margin := node.style.margin
	return dom.is_zero(margin[.Left]) && dom.is_zero(margin[.Right])
}

// vertical-align: super and sub move an inline element up or down, by a part
// of the parent's font size (like browsers do). The line doesn't get higher.
@(private)
baseline_shift :: proc(align: dom.Vertical_Align, parent_font_size: f32) -> f32 {
	#partial switch align {
	case .Super:
		return -parent_font_size / 3
	case .Sub:
		return parent_font_size / 5
	}
	return 0
}

// The colors of a box (background and borders), faded by the opacity of the
// element and its ancestors (the part its layer doesn't draw, item_fade),
// its images (background, mask) and shadows. Called when the box has its final size.
@(private)
set_box_colors :: proc(b: ^Builder, box: ^Box, style: dom.Style, background: dom.Color) {
	fade := item_fade(b, style)
	box.color = dom.faded(background, fade)
	for edge in dom.Edge {
		box.border_color[edge] = dom.faded(dom.border_color(style.border[edge], style.color), fade)
	}
	set_box_images(b, box, style)
	set_box_shadows(b, box, style)
}

@(private)
faded_decoration :: proc(b: ^Builder, style: dom.Style) -> dom.Decoration {
	d := style.decoration
	d.color = dom.faded(d.color, item_fade(b, style))
	return d
}
