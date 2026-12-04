package dom

import "core:mem"
import "core:strings"
import lxb "../vendor/lexbor"

// A report of the CSS a page uses that we don't support (yet), to find out
// what to implement next (tools/cssreport). parse fills it if one is given;
// the browser doesn't pass one.
//
// It counts per element, after the cascade matched the rules:
// - properties we don't read at all (line-height, white-space, transform, ...)
// - values of properties we do read, but only approximate or ignore:
//   display modes we fall back from (grid, contents, ...), sticky, and
//   calc() where we can't evaluate it (font-size, min(), ...)
// - HTML elements and attributes we don't render the way a browser does
//   (element_report.odin)
Css_Report :: struct {
	allocator:  mem.Allocator,
	properties: map[string]int, // property -> number of elements it applies to
	values:     map[string]int, // "display: grid" -> number of elements
	elements:   map[string]int, // "input" -> number of visible elements
	attributes: map[string]int, // "td[bgcolor]" -> number of visible elements
}

css_report_init :: proc(allocator := context.allocator) -> Css_Report {
	return {
		allocator  = allocator,
		properties = make(map[string]int, allocator = allocator),
		values     = make(map[string]int, allocator = allocator),
		elements   = make(map[string]int, allocator = allocator),
		attributes = make(map[string]int, allocator = allocator),
	}
}

css_report_destroy :: proc(r: ^Css_Report) {
	for m in ([]^map[string]int{&r.properties, &r.values, &r.elements, &r.attributes}) {
		for key in m {
			delete(key, r.allocator)
		}
		delete(m^)
	}
}

@(private)
report_count :: proc(r: ^Css_Report, m: ^map[string]int, key: string) {
	if key in m {
		m[key] += 1
	} else {
		m[strings.clone(key, r.allocator)] = 1
	}
}

// Display values we lay out exactly as CSS says; others fall back to their
// outer behavior (see parse_display).
@(private)
SUPPORTED_DISPLAY :: []string {
	"none", "block", "inline", "list-item", "flex", "flow-root", "inline-block", "inline-flex", "grid", "inline-grid",
	"table", "table-row-group", "table-header-group", "table-footer-group",
	"table-row", "table-cell", "table-caption",
}

// Called by compute_style with what the walk found on one element.
@(private)
report_element :: proc(r: ^Css_Report, element: ^lxb.Dom_Element, declared: ^Declared, props: ^Custom_Props) {
	supported :: proc(property: string) -> bool {
		for p in STYLE_PROPERTIES {
			if p == property {
				return true
			}
		}
		for p in LOGICAL_PROPERTIES {
			if p == property {
				return true
			}
		}
		return false
	}
	check :: proc(r: ^Css_Report, element: ^lxb.Dom_Element, declared: ^Declared, props: ^Custom_Props, property: string) {
		if !supported(property) {
			report_count(r, &r.properties, property)
			return
		}
		// the winning typed value, or the raw text lexbor couldn't parse (calc(), var())
		value, ok := lxb.element_style(element, property, context.temp_allocator)
		plain, has_plain := declared.plain_rank[property]
		if raw, has_raw := declared.raw_values[property]; has_raw && (!ok || !has_plain || !outranks(plain, raw.rank)) {
			value, ok = raw.value, true
		}
		if !ok {
			return
		}
		switch {
		case property == "display":
			outer := value
			if i := strings.index_byte(outer, ' '); i >= 0 {
				outer = outer[:i]
			}
			for d in SUPPORTED_DISPLAY {
				if d == outer {
					return
				}
			}
			report_count(r, &r.values, strings.concatenate({"display: ", outer}, context.temp_allocator))
		case property == "position" && value == "sticky":
			report_count(r, &r.values, "position: sticky")
		case contains_math_function(value) && !calc_supported(property, value, props):
			report_count(r, &r.values, strings.concatenate({"calc() in ", property}, context.temp_allocator))
		}
	}
	for property in declared.plain_rank {
		check(r, element, declared, props, property)
	}
	for property in declared.raw_values {
		if !(property in declared.plain_rank) {
			check(r, element, declared, props, property)
		}
	}
}

// calc(), min(), max() and clamp() work in the lengths of the box model (they
// go through parse_length), if we can evaluate every one in the value.
@(private)
calc_supported :: proc(property, value: string, props: ^Custom_Props) -> bool {
	length_property :=
		strings.has_prefix(property, "margin") ||
		strings.has_prefix(property, "padding") ||
		(strings.has_prefix(property, "border") && strings.has_suffix(property, "width")) ||
		strings.has_suffix(property, "width") ||
		strings.has_suffix(property, "height") ||
		strings.has_suffix(property, "gap")
	switch property {
	case "top", "right", "bottom", "left", "inset", "flex-basis",
	     "background-size", "background-position", "mask-size", "mask-position", "-webkit-mask-size", "-webkit-mask-position":
		length_property = true
	}
	if !length_property {
		return false
	}
	value := value
	if contains_var(value) {
		// like compute_style does it, see custom_props.odin
		substituted := substitute_vars(value, props) or_return
		value = strings.to_lower(substituted, context.temp_allocator)
	}
	for part in split_outside_parens(value, context.temp_allocator) {
		if contains_math_function(part) {
			if _, ok := parse_calc(part, context.temp_allocator); !ok {
				return false
			}
		}
	}
	return true
}
