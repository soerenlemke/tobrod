package dom

import "core:testing"

// Parses html with a loader that answers every <link> with the CSS in ctx.
@(private = "file")
parse_with_sheet :: proc(t: ^testing.T, html: string, css: ^string) -> ^Document {
	load := proc(ctx: rawptr, href, base: string) -> (css, url: string, ok: bool) {
		return (cast(^string)ctx)^, href, true
	}
	doc, err := parse(html, {load = load, ctx = css})
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	return doc
}

@(test)
test_shorthand_after_longhand :: proc(t: ^testing.T) {
	// equally specific: the later one wins, shorthand or not (the Python docs
	// reset basic.css's margin-left: -100% with a later margin: 0)
	doc, err := parse(`<style>
		p { margin-left: 5px }
		p { margin: 0 }
		div { margin: 0 }
		div { margin-left: 5px }
	</style><p>a</p><div>b</div>`)
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.margin[.Left], px(0))
	testing.expect_value(t, find_element(doc.root, "div").style.margin[.Left], px(5))
}

@(test)
test_order_across_stylesheets :: proc(t: ^testing.T) {
	// <link> and <style> count in document order
	css := "p { margin: 0 }"
	doc := parse_with_sheet(t, `<style>p { margin-left: 5px }</style><link rel="stylesheet" href="a.css"><p>a</p>`, &css)
	testing.expect_value(t, find_element(doc.root, "p").style.margin[.Left], px(0))
	destroy(doc)

	doc = parse_with_sheet(t, `<link rel="stylesheet" href="a.css"><style>p { margin-left: 5px }</style><p>a</p>`, &css)
	testing.expect_value(t, find_element(doc.root, "p").style.margin[.Left], px(5))
	destroy(doc)

	// the same property: lexbor decides, in the order we attached the sheets
	css = "p { color: red }"
	doc = parse_with_sheet(t, `<link rel="stylesheet" href="a.css"><style>p { color: blue }</style><p>a</p>`, &css)
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{0, 0, 255, 255})
	destroy(doc)
}

@(test)
test_var_against_plain_declaration :: proc(t: ^testing.T) {
	// lexbor always lets the plain one win; the later one should
	doc, err := parse(`<style>
		:root { --c: blue }
		p { color: var(--c) }
		p { color: red }
		div { color: red }
		div { color: var(--c) }
	</style><p>a</p><div>b</div>`)
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{255, 0, 0, 255})
	testing.expect_value(t, find_element(doc.root, "div").style.color, Color{0, 0, 255, 255})
}

@(test)
test_logical_against_physical_order :: proc(t: ^testing.T) {
	doc, err := parse(`<style>
		p { margin-inline-start: 5px }
		p { margin-left: 0 }
		div { margin-left: 0 }
		div { margin-inline-start: 5px }
	</style><p>a</p><div>b</div>`)
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.margin[.Left], px(0))
	testing.expect_value(t, find_element(doc.root, "div").style.margin[.Left], px(5))
}

@(test)
test_style_elements_without_stylesheet :: proc(t: ^testing.T) {
	// lexbor makes no stylesheet for an empty <style> or one in SVG; taking
	// those out of the cascade must not crash, the others still apply
	doc, err := parse(`<style media="print"></style><style></style>
		<svg><style>circle { fill: red }</style></svg>
		<style media="screen">p { color: red }</style><style media="print">p { color: blue }</style><p>a</p>`)
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{255, 0, 0, 255})
}
