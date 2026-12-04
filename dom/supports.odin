package dom

import "core:strings"

// @supports conditions, evaluated for what tobrod can do (a page's fallback
// for browsers without a feature is then what we get):
//
//   (display: grid)                  a declaration: true if we read the property
//   not (...), (...) and (...), (...) or (...)
//   selector(...)                    true: lexbor's selectors cover the usual ones
//   font-tech(...), font-format(...) false: no web fonts
//
// Only the property is checked, not the value: "(display: grid)" and
// "(display: ruby)" both hold. Unknown things are false, like in a browser.
supports_condition_matches :: proc(condition: string) -> bool {
	return supports_condition(strings.to_lower(strings.trim_space(condition), context.temp_allocator))
}

@(private)
supports_condition :: proc(s: string) -> bool {
	c := strings.trim_space(s)
	if strings.has_prefix(c, "not ") || strings.has_prefix(c, "not(") {
		return !supports_in_parens(strings.trim_space(c[3:]))
	}
	// "a and b and c" or "a or b": CSS doesn't allow both without parentheses
	if parts := split_top_level(c, " or "); len(parts) > 1 {
		for part in parts {
			if supports_in_parens(part) {
				return true
			}
		}
		return false
	}
	for part in split_top_level(c, " and ") {
		if !supports_in_parens(part) {
			return false
		}
	}
	return true
}

@(private)
supports_in_parens :: proc(s: string) -> bool {
	c := strings.trim_space(s)
	switch {
	case strings.has_prefix(c, "selector("):
		return true
	case strings.has_prefix(c, "font-tech("), strings.has_prefix(c, "font-format("):
		return false
	case !strings.has_prefix(c, "(") || !strings.has_suffix(c, ")"):
		return false
	}
	inner := strings.trim_space(c[1:len(c) - 1])
	// a nested condition, or a declaration "property: value"
	if strings.has_prefix(inner, "(") || strings.has_prefix(inner, "not ") || strings.has_prefix(inner, "selector(") {
		return supports_condition(inner)
	}
	colon := strings.index_byte(inner, ':')
	if colon < 0 {
		return supports_condition(inner)
	}
	return supports_property(strings.trim_space(inner[:colon]))
}

// Do we read this property (STYLE_PROPERTIES, the logical ones, custom ones)?
@(private)
supports_property :: proc(name: string) -> bool {
	if strings.has_prefix(name, "--") {
		return true
	}
	for p in STYLE_PROPERTIES {
		if p == name {
			return true
		}
	}
	for p in LOGICAL_PROPERTIES {
		if p == name {
			return true
		}
	}
	return false
}

// Splits at sep (" and ", " or ") outside of parentheses.
@(private)
split_top_level :: proc(s, sep: string) -> []string {
	parts := make([dynamic]string, context.temp_allocator)
	depth, start := 0, 0
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '(':
			depth += 1
		case ')':
			depth -= 1
		case ' ':
			if depth == 0 && strings.has_prefix(s[i:], sep) {
				append(&parts, s[start:i])
				start = i + len(sep)
				i = start - 1
			}
		}
	}
	append(&parts, s[start:])
	return parts[:]
}
