package dom

import "core:testing"

@(test)
test_parse_calc :: proc(t: ^testing.T) {
	viewport := [2]f32{1000, 600}
	// resolved with font size 10 and a containing block 200px wide
	cases := []struct {
		value: string,
		px:    f32,
		ok:    bool,
	} {
		{"calc(1120px - 1px)", 1119, true},
		{"calc(100% - 2em)", 180, true},
		{"calc(50% + 10px)", 110, true},
		{"calc(2 * 1rem)", 32, true},
		{"calc(1em * 3)", 30, true},
		{"calc(100% / 4)", 50, true},
		{"calc(10vw - 1em)", 90, true},
		{"calc((100% - 20px) / 2)", 90, true},
		{"calc(100% - calc(2 * 10px))", 180, true},
		{"calc( 1px + 2px )", 3, true},
		{"calc(1px + 2px - 3px)", 0, true},
		{"calc(-1em + 5px)", -5, true},
		{"calc(1px\t+\n2px)", 3, true},
		{"calc(100%-2em)", 0, false}, // + and - need spaces
		{"calc(100% -2em)", 0, false},
		{"calc(1px * 2px)", 0, false}, // an area, not a length
		{"calc(1px / 0)", 0, false},
		{"calc(2 / 1px)", 0, false},
		{"calc(1 + 2px)", 0, false},
		{"calc(3)", 0, false}, // a number, not a length
		{"calc(1px + 2px", 0, false},
		{"calc(1px) 2px", 0, false},
		{"calc(1ch)", 0, false},
		// min(), max(), clamp(); the viewport is 1000 wide
		{"calc(min(1px, 2px))", 1, true},
		{"min(25vw, 350px)", 250, true}, // the Python docs' sidebar
		{"min(25vw, 100px)", 100, true},
		{"min(1px)", 1, true},
		{"max(1px,2px)", 2, true},
		{"calc(max(calc(1rem - 4px),10px))", 12, true}, // Wikipedia's icons
		{"clamp(11rem, 13vw, 14rem)", 176, true},       // odin-lang.org
		{"clamp(1px, 50%, 300px)", 100, true},
		{"calc(min(10%, 5px) * 2 + 1em)", 20, true},
		{"calc(100% - max(10px, 2em))", 180, true},
		{"calc(min(1, 2) * 3px)", 3, true},
		{"max(0, 1px)", 0, false}, // 0 is a number here
		{"min(1px, 2px", 0, false},
		{"min()", 0, false},
		{"clamp(1px, 2px)", 0, false},
		{"min(2)", 0, false},
	}
	for c in cases {
		length, ok := parse_calc(c.value, context.temp_allocator)
		testing.expectf(t, ok == c.ok, "%q: ok = %v", c.value, ok)
		if ok && c.ok {
			testing.expectf(t, resolve_length(length, 10, 200, viewport) == c.px, "%q: %v", c.value, resolve_length(length, 10, 200, viewport))
		}
	}
}

@(test)
test_calc_single_unit :: proc(t: ^testing.T) {
	// a result in one unit is a normal length, only mixed units need .Calc
	length, _ := parse_calc("calc(1120px - 1px)", context.temp_allocator)
	testing.expect_value(t, length, px(1119))
	length, _ = parse_calc("calc(50% * 2)", context.temp_allocator)
	testing.expect_value(t, length, Length{unit = .Percent, value = 100})
	length, _ = parse_calc("calc(100% - 2em)", context.temp_allocator)
	testing.expect_value(t, length.unit, Length_Unit.Calc)
	testing.expect(t, has_percent(length), "100% - 2em depends on the containing block")
	testing.expect(t, !is_zero(length), "a calc() is not 0")

	// min()/max() in one unit are decided right away, mixed ones in the layout
	length, _ = parse_calc("max(calc(1rem - 4px), 10px)", context.temp_allocator)
	testing.expect_value(t, length, px(12))
	length, _ = parse_calc("min(25vw, 350px)", context.temp_allocator)
	testing.expect_value(t, length.unit, Length_Unit.Calc)
	testing.expect(t, uses_unit(length, .Vw) && !has_percent(length), "min(25vw, 350px) uses vw, not %")
	length, _ = parse_calc("calc(1px + min(10%, 1em))", context.temp_allocator)
	testing.expect(t, has_percent(length), "a % inside min() counts")
}

@(test)
test_calc_in_style :: proc(t: ^testing.T) {
	doc, err := parse(`<div style="margin: 0 calc(10% + 4px); width: calc(100% - 2em); padding-left: calc(1em / 2)">a</div>`)
	if e, ok := err.?; ok {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)

	div := find_element(doc.root, "div")
	testing.expect_value(t, resolve_length(div.style.margin[.Left], 16, 200, {}), 24)
	testing.expect_value(t, resolve_length(div.style.margin[.Top], 16, 200, {}), 0)
	testing.expect_value(t, resolve_length(div.style.width, 16, 200, {}), 168)
	testing.expect_value(t, div.style.padding[.Left], em(0.5))
}

@(test)
test_min_max_in_style :: proc(t: ^testing.T) {
	doc, err := parse(`<style>
		nav { width: min(25vw, 350px); padding: clamp(1rem, 2vw, 2rem) 0 }
		main { max-width: min(44rem, calc(100vw - 1rem)); margin-left: max(1em, 5%) }
		aside { --w: clamp(11rem, 13vw, 14rem); flex: 0 0 var(--w) }
	</style><nav>a</nav><main>b</main><aside>c</aside>`)
	if e, ok := err.?; ok {
		testing.fail_now(t, e.message)
	}
	defer destroy(doc)

	nav := find_element(doc.root, "nav").style
	testing.expect_value(t, resolve_length(nav.width, 16, 0, {1024, 700}), 256)
	testing.expect_value(t, resolve_length(nav.width, 16, 0, {2000, 700}), 350)
	testing.expect_value(t, resolve_length(nav.padding[.Top], 16, 0, {1000, 700}), 20)
	testing.expect_value(t, resolve_length(nav.padding[.Top], 16, 0, {500, 700}), 16)
	main := find_element(doc.root, "main").style
	testing.expect_value(t, resolve_length(main.max_width, 16, 0, {500, 700}), 484)
	testing.expect_value(t, resolve_length(main.margin[.Left], 16, 1000, {}), 50)
	// odin-lang.org's sidebar: clamp() with spaces inside the flex shorthand
	aside := find_element(doc.root, "aside").style
	testing.expect_value(t, resolve_length(aside.flex.basis, 16, 0, {1024, 700}), 176)
	testing.expect_value(t, aside.flex.grow, 0)
}
