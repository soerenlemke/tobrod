package dom

import "core:strings"
import "core:testing"

@(test)
test_media_query_matches :: proc(t: ^testing.T) {
	desktop := Media_Env{1200, 800}
	cases := []struct {
		query: string,
		match: bool,
	} {
		{"", true},
		{"screen", true},
		{"all", true},
		{"print", false},
		{"print, screen", true},
		{"not print", true},
		{"only screen", true},
		{"screen and (min-width: 1120px)", true},
		{"screen and (min-width: 1680px)", false},
		{"screen and (max-width: calc(1120px - 1px))", false},
		{"all and (max-width:calc(640px - 1px))", false},
		{"(min-width: 40em)", true}, // 640px
		{"screen and (prefers-color-scheme: dark)", false},
		{"(prefers-color-scheme: light)", true},
		{"(width >= 640px)", true},
		{"(width < 1120px)", false},
		{"(orientation: landscape)", true},
		{"(min-resolution: 2dppx)", false}, // unknown -> no match
		{"SCREEN AND (MIN-WIDTH: 1px)", true},
	}
	for c in cases {
		testing.expectf(t, media_query_list_matches(c.query, desktop) == c.match, "%q: expected %v", c.query, c.match)
	}
}

@(test)
test_apply_media_queries :: proc(t: ^testing.T) {
	env := Media_Env{1200, 800}
	css := `a{color:red}
@media screen{b{color:blue}@media (max-width:600px){c{color:green}}}
/* @media in a comment { stays */
@media print{d{x:"}"}}
e{content:"@media"}`

	out := apply_media_queries(css, env)
	defer delete(out)
	expected := `a{color:red}
b{color:blue}

/* @media in a comment { stays */

e{content:"@media"}`
	testing.expect_value(t, out, expected)

	// for <style> elements: only what was inside matching @media blocks
	only := apply_media_queries(css, env, only_media = true)
	defer delete(only)
	testing.expect_value(t, only, "b{color:blue}\n")
}

@(test)
test_media_in_parse :: proc(t: ^testing.T) {
	html := `<html><head><style>
		p { color: red }
		@media (min-width: 800px) { p { color: blue } }
		@media print { div { display: none } }
	</style><link rel="stylesheet" href="a.css"></head><body><p>x</p><div>y</div><span>z</span></body></html>`

	load := proc(ctx: rawptr, href, base: string) -> (css, url: string, ok: bool) {
		return "@media screen and (max-width: 600px) { span { display: none } }", href, true
	}

	// wide: the min-width rule matches, the max-width rule doesn't
	doc, err := parse(html, {load = load}, Media_Env{1000, 700})
	if e, ok := err.?; ok {
		testing.fail_now(t, e.message)
	}
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{0, 0, 255, 255})
	testing.expect_value(t, find_element(doc.root, "div").style.display, Display.Block) // print ignored
	testing.expect_value(t, find_element(doc.root, "span").style.display, Display.Inline)
	destroy(doc)

	// narrow: the other way round
	doc, err = parse(html, {load = load}, Media_Env{500, 700})
	if e, ok := err.?; ok {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{255, 0, 0, 255})
	testing.expect_value(t, find_element(doc.root, "span").style.display, Display.None)
}

@(test)
test_supports_condition :: proc(t: ^testing.T) {
	cases := []struct {
		condition: string,
		matches:   bool,
	} {
		{"(display: grid)", true},
		{"(backdrop-filter: blur(4px))", false},
		{"not (backdrop-filter: blur(4px))", true},
		{"(display: flex) and (gap: 1px)", true},
		{"(display: flex) and (aspect-ratio: 1)", false},
		{"(aspect-ratio: 1) or (margin-inline: 0)", true},
		// Wikipedia's fallback for browsers without masks
		{"not ((-webkit-mask-image:none) or (mask-image:none))", false},
		{"selector(:has(a))", true},
		{"font-tech(color-COLRv1)", false},
		{"(--custom: 1)", true},
	}
	for c in cases {
		testing.expectf(t, supports_condition_matches(c.condition) == c.matches, "%s", c.condition)
	}
}

@(test)
test_supports_and_layer_blocks :: proc(t: ^testing.T) {
	// unwrapped: a matching @supports, a @layer block (also nested in
	// @media); dropped: a failing @supports; the @layer statement stays
	css := `@layer base, components; a{x:1} @supports (display:grid){b{x:2}} @supports (zoom:2){c{x:3}} @layer base{d{x:4} @media (min-width: 1px){e{x:5}}} @container (min-width: 1px){f{x:6}}`
	out := apply_media_queries(css, DEFAULT_MEDIA, allocator = context.temp_allocator)
	for rule in ([]string{"a{x:1}", "b{x:2}", "d{x:4}", "e{x:5}", "@layer base, components;", "@container"}) {
		testing.expectf(t, strings.contains(out, rule), "%s kept in %q", rule, out)
	}
	testing.expectf(t, !strings.contains(out, "c{x:3}"), "the failing @supports is dropped: %q", out)
	testing.expectf(t, !strings.contains(out, "@supports") && !strings.contains(out, "@layer base{"), "no wrappers left: %q", out)

	// and through the cascade, also for a <style> element
	doc, err := parse(`<style>@layer x { p { color: red } } @supports (display: grid) { span { color: blue } }</style><p>a</p><span>b</span>`)
	if e, failed := err.?; failed {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)
	testing.expect_value(t, find_element(doc.root, "p").style.color, Color{255, 0, 0, 255})
	testing.expect_value(t, find_element(doc.root, "span").style.color, Color{0, 0, 255, 255})
}
