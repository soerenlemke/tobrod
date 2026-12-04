package dom

import "core:mem"
import "core:strconv"
import "core:strings"

// calc(): arithmetic on lengths, like calc(100% - 2em) or calc(3 * 1rem).
//
// Lengths in different units can only be added once the layout knows what
// em and % are, so a calc() is kept as an expression (Calc_Expr) and
// resolve_length evaluates it. Multiplying and dividing is only allowed by
// plain numbers (that is the rule in CSS too), so every calc() of lengths
// reduces to a sum with one term per unit, plus min()/max() of other
// expressions that are only decided in the layout: whether 25vw or 350px is
// smaller depends on the window.
//
// Grammar (a small recursive descent parser):
//   sum      = product (("+" | "-") product)*   + and - need spaces around them
//   product  = operand (("*" | "/") operand)*
//   operand  = number | number unit | "(" sum ")" | "calc(" sum ")"
//            | ("min(" | "max(") sum ("," sum)* ")" | "clamp(" sum "," sum "," sum ")"

// A calc() that is not one plain length: the sum of its terms (one per
// unit) and parts. Lives in the arena of the document (parse_calc's allocator).
Calc_Expr :: struct {
	terms: [Length_Unit]f32,
	parts: []Calc_Part,
}

// factor * min(args) or factor * max(args). clamp(a, b, c) is
// max(a, min(b, c)).
Calc_Part :: struct {
	factor: f32,
	max:    bool, // max() instead of min()
	args:   []Calc_Expr,
}

// A value while calculating: a plain number or a length.
@(private)
Calc_Value :: struct {
	expr:      Calc_Expr,
	number:    f32,
	is_number: bool,
}

@(private)
Calc_Parser :: struct {
	s:   string,
	pos: int,
}

// Parses "calc(...)", "min(...)", "max(...)" or "clamp(...)". A result in
// one unit becomes a normal length (calc(1120px - 1px) = 1119px), only mixed
// units need .Calc and an expression, which is allocated with the given
// allocator.
parse_calc :: proc(value: string, allocator := context.allocator) -> (length: Length, ok: bool) {
	if !is_math_function(value) {
		return
	}
	p := Calc_Parser{s = value}
	v := calc_operand(&p) or_return
	if p.pos != len(p.s) || v.is_number {
		return
	}
	return length_from_expr(v.expr, allocator), true
}

// A value that is a calc(), min(), max() or clamp().
is_math_function :: proc(value: string) -> bool {
	for f in ([]string{"calc(", "min(", "max(", "clamp("}) {
		if strings.has_prefix(value, f) {
			return true
		}
	}
	return false
}

// A value with a calc(), min(), max() or clamp() somewhere in it.
contains_math_function :: proc(value: string) -> bool {
	for f in ([]string{"calc(", "min(", "max(", "clamp("}) {
		if i := strings.index(value, f); i >= 0 && (i == 0 || !is_name_char(value[i - 1])) {
			return true
		}
	}
	return false
}


// true if the length depends on the size of the containing block.
has_percent :: proc(length: Length) -> bool {
	return uses_unit(length, .Percent)
}

// true if the length is in this unit or a calc() uses it.
uses_unit :: proc(length: Length, unit: Length_Unit) -> bool {
	if length.unit == .Calc && length.expr != nil {
		return expr_uses_unit(length.expr^, unit)
	}
	return length.unit == unit
}

@(private)
expr_uses_unit :: proc(e: Calc_Expr, unit: Length_Unit) -> bool {
	if e.terms[unit] != 0 {
		return true
	}
	for part in e.parts {
		for arg in part.args {
			if expr_uses_unit(arg, unit) {
				return true
			}
		}
	}
	return false
}

// true for lengths that are 0 (calc() counts as not 0, we only know later).
is_zero :: proc(length: Length) -> bool {
	return length.unit != .Auto && length.unit != .Calc && length.value == 0
}

// A sum of terms as a length: a plain one if it has at most one unit.
length_from_terms :: proc(terms: [Length_Unit]f32, allocator := context.allocator) -> Length {
	return length_from_expr({terms = terms}, allocator)
}

@(private)
length_from_expr :: proc(e: Calc_Expr, allocator: mem.Allocator) -> Length {
	if unit, value, ok := single_unit(e); ok {
		return {unit = unit, value = value}
	}
	expr := new(Calc_Expr, allocator)
	expr^ = clone_expr(e, allocator) // the parts were in the temp allocator
	return {unit = .Calc, expr = expr}
}

// An expression without parts in at most one unit is a plain length.
@(private)
single_unit :: proc(e: Calc_Expr) -> (unit: Length_Unit, value: f32, ok: bool) {
	if len(e.parts) > 0 {
		return
	}
	unit, ok = .Px, true
	count := 0
	for v, u in e.terms {
		if v != 0 {
			unit, value = u, v
			count += 1
		}
	}
	return unit, value, count <= 1
}

@(private)
clone_expr :: proc(e: Calc_Expr, allocator: mem.Allocator) -> Calc_Expr {
	result := Calc_Expr{terms = e.terms}
	if len(e.parts) > 0 {
		parts := make([]Calc_Part, len(e.parts), allocator)
		for part, i in e.parts {
			parts[i] = {part.factor, part.max, make([]Calc_Expr, len(part.args), allocator)}
			for arg, j in part.args {
				parts[i].args[j] = clone_expr(arg, allocator)
			}
		}
		result.parts = parts
	}
	return result
}

// The value of a calc() expression in px.
resolve_expr :: proc(e: Calc_Expr, font_size, containing_width: f32, viewport: [2]f32) -> f32 {
	sum: f32 = 0
	for value, unit in e.terms {
		if value != 0 {
			sum += resolve_length({unit = unit, value = value}, font_size, containing_width, viewport)
		}
	}
	for part in e.parts {
		extreme: f32
		for arg, i in part.args {
			v := resolve_expr(arg, font_size, containing_width, viewport)
			if i == 0 || (part.max && v > extreme) || (!part.max && v < extreme) {
				extreme = v
			}
		}
		sum += part.factor * extreme
	}
	return sum
}

@(private)
calc_sum :: proc(p: ^Calc_Parser) -> (result: Calc_Value, ok: bool) {
	result = calc_product(p) or_return
	for {
		before := p.pos
		calc_skip_spaces(p)
		if p.pos == len(p.s) || (p.s[p.pos] != '+' && p.s[p.pos] != '-') {
			p.pos = before
			return result, true
		}
		// "100% -2em" or "100%-2em" are not a subtraction in CSS
		sign: f32 = 1 if p.s[p.pos] == '+' else -1
		if before == p.pos || p.pos + 1 == len(p.s) || !is_calc_space(p.s[p.pos + 1]) {
			return {}, false
		}
		p.pos += 1
		right := calc_product(p) or_return
		if right.is_number != result.is_number {
			return {}, false // 1 + 2px makes no sense
		}
		result.number += sign * right.number
		for unit in Length_Unit {
			result.expr.terms[unit] += sign * right.expr.terms[unit]
		}
		if len(right.expr.parts) > 0 {
			right := calc_scale(right, sign)
			parts := make([dynamic]Calc_Part, context.temp_allocator)
			append(&parts, ..result.expr.parts)
			append(&parts, ..right.expr.parts)
			result.expr.parts = parts[:]
		}
	}
}

@(private)
calc_product :: proc(p: ^Calc_Parser) -> (result: Calc_Value, ok: bool) {
	result = calc_operand(p) or_return
	for {
		before := p.pos
		calc_skip_spaces(p)
		if p.pos == len(p.s) || (p.s[p.pos] != '*' && p.s[p.pos] != '/') {
			p.pos = before
			return result, true
		}
		divide := p.s[p.pos] == '/'
		p.pos += 1
		right := calc_operand(p) or_return
		switch {
		case divide:
			// only by a number, and not by 0
			if !right.is_number || right.number == 0 {
				return {}, false
			}
			result = calc_scale(result, 1 / right.number)
		case right.is_number:
			result = calc_scale(result, right.number)
		case result.is_number:
			result = calc_scale(right, result.number)
		case:
			return {}, false // 2px * 3px is an area, not a length
		}
	}
}

@(private)
calc_scale :: proc(v: Calc_Value, factor: f32) -> Calc_Value {
	v := v
	v.number *= factor
	for unit in Length_Unit {
		v.expr.terms[unit] *= factor
	}
	if len(v.expr.parts) > 0 {
		parts := make([]Calc_Part, len(v.expr.parts), context.temp_allocator)
		for part, i in v.expr.parts {
			parts[i] = part
			parts[i].factor *= factor
		}
		v.expr.parts = parts
	}
	return v
}

@(private)
calc_operand :: proc(p: ^Calc_Parser) -> (result: Calc_Value, ok: bool) {
	calc_skip_spaces(p)
	switch {
	case strings.has_prefix(p.s[p.pos:], "min("):
		p.pos += len("min(")
		return calc_extreme(p, false)
	case strings.has_prefix(p.s[p.pos:], "max("):
		p.pos += len("max(")
		return calc_extreme(p, true)
	case strings.has_prefix(p.s[p.pos:], "clamp("):
		p.pos += len("clamp(")
		args := calc_arguments(p) or_return
		if len(args) != 3 {
			return {}, false
		}
		// clamp(low, value, high) = max(low, min(value, high))
		upper := combine_extreme({args[1], args[2]}, false) or_return
		return combine_extreme({args[0], upper}, true)
	}
	nested := strings.has_prefix(p.s[p.pos:], "calc(")
	if nested || calc_take(p, '(') {
		if nested {
			p.pos += len("calc(")
		}
		result = calc_sum(p) or_return
		calc_skip_spaces(p)
		return result, calc_take(p, ')')
	}
	// a number with its unit ends at a space, a bracket or * and /
	start := p.pos
	for p.pos < len(p.s) && !is_calc_space(p.s[p.pos]) && !strings.contains_rune("()*/,", rune(p.s[p.pos])) {
		p.pos += 1
	}
	number, unit := split_number(p.s[start:p.pos])
	n := strconv.parse_f32(number) or_return
	if unit == "" {
		return {number = n, is_number = true}, true
	}
	length := length_with_unit(n, unit) or_return
	result.expr.terms[length.unit] = length.value
	return result, true
}

// min(...) or max(...), after the opening bracket.
@(private)
calc_extreme :: proc(p: ^Calc_Parser, is_max: bool) -> (result: Calc_Value, ok: bool) {
	args := calc_arguments(p) or_return
	return combine_extreme(args, is_max)
}

// A comma separated list of sums up to the closing bracket.
@(private)
calc_arguments :: proc(p: ^Calc_Parser) -> (args: []Calc_Value, ok: bool) {
	list := make([dynamic]Calc_Value, context.temp_allocator)
	for {
		append(&list, calc_sum(p) or_return)
		calc_skip_spaces(p)
		if calc_take(p, ')') {
			return list[:], true
		}
		if !calc_take(p, ',') {
			return nil, false
		}
	}
}

// min/max of values: of numbers a number; of lengths in one unit right away
// (max(1rem - 4px, 10px) = 12px); otherwise a part for the layout. Numbers
// and lengths can't be mixed.
@(private)
combine_extreme :: proc(args: []Calc_Value, is_max: bool) -> (result: Calc_Value, ok: bool) {
	if len(args) == 0 {
		return
	}
	numbers := 0
	for arg in args {
		if arg.is_number {
			numbers += 1
		}
	}
	if numbers == len(args) {
		result = args[0]
		for arg in args[1:] {
			result.number = max(result.number, arg.number) if is_max else min(result.number, arg.number)
		}
		return result, true
	}
	if numbers > 0 {
		return {}, false // max(0, 1px): 0 is a number here
	}
	// all in the same unit (or 0): compare now
	unit: Maybe(Length_Unit)
	values := make([]f32, len(args), context.temp_allocator)
	foldable := true
	for arg, i in args {
		u, v, single := single_unit(arg.expr)
		if !single {
			foldable = false
			break
		}
		values[i] = v
		if v != 0 {
			if known, has := unit.?; has && known != u {
				foldable = false
				break
			}
			unit = u
		}
	}
	if foldable {
		extreme := values[0]
		for v in values[1:] {
			extreme = max(extreme, v) if is_max else min(extreme, v)
		}
		result.expr.terms[unit.? or_else .Px] = extreme
		return result, true
	}
	exprs := make([]Calc_Expr, len(args), context.temp_allocator)
	for arg, i in args {
		exprs[i] = arg.expr
	}
	parts := make([]Calc_Part, 1, context.temp_allocator)
	parts[0] = {factor = 1, max = is_max, args = exprs}
	result.expr.parts = parts
	return result, true
}

@(private)
calc_skip_spaces :: proc(p: ^Calc_Parser) {
	for p.pos < len(p.s) && is_calc_space(p.s[p.pos]) {
		p.pos += 1
	}
}

@(private)
is_calc_space :: proc(c: byte) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private)
calc_take :: proc(p: ^Calc_Parser, c: byte) -> bool {
	if p.pos < len(p.s) && p.s[p.pos] == c {
		p.pos += 1
		return true
	}
	return false
}
