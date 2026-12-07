package main

// CSS lowering for iOS 15 WebKit (Safari 15.6 feature set), applied to stylesheets by the in-app proxy.
//
//   - media-query range syntax  (width >= 40rem)        -> (min-width:40rem)           [Safari 16.4]
//   - @container <name> <cond> { rules }                -> @media all { :where([data-wcq~="<tok>"]) rules }
//     plus a registry entry; css-compat.js measures containers and sets data-wcq.     [Safari 16]
//   - container-type / container-name declarations      -> registry of container selectors
//   - color-mix(...)                                     -> var(--wcm-<id>, <fallback>); css-compat.js
//     resolves the mix against the live theme and sets --wcm-<id> on <html>.          [Safari 16.2]
//   - lh units -> em, cq* units -> viewport units (approximations)                    [Safari 16.x]
//
// The parser is deliberately small: it understands blocks, strings, comments and parentheses, which is
// enough for minified bundler output.

import (
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
)

type cssNode struct {
	atName   string // "" for style rules
	prelude  string // selector, or at-rule prelude
	decls    string // declaration text (style rules and declaration at-rules)
	children []*cssNode
	hasBlock bool
	isDecls  bool // block holds declarations rather than rules
}

type cssRegistry struct {
	Containers []containerEntry `json:"containers"`
	Queries    []queryEntry     `json:"queries"`
	Mixes      []mixEntry       `json:"mixes"`
}
type containerEntry struct {
	Selector string   `json:"s"`
	Names    []string `json:"n"`
	Type     string   `json:"t"`
}
type queryEntry struct {
	Token     string `json:"t"`
	Name      string `json:"n"`
	Condition string `json:"c"`
}
type mixEntry struct {
	ID   string `json:"i"`
	Expr string `json:"e"`
}

// at-rules whose block contains rules (everything else with a block contains declarations)
var ruleBlockAtRules = map[string]bool{
	"media": true, "supports": true, "container": true, "layer": true, "scope": true,
	"starting-style": true, "document": true, "-moz-document": true,
	"keyframes": true, "-webkit-keyframes": true,
}

func parseCSS(s string) []*cssNode {
	p := &cssParser{s: s}
	return p.rules(false)
}

type cssParser struct {
	s string
	i int
}

// skipString advances past a quoted string starting at p.i.
func (p *cssParser) skipString() {
	q := p.s[p.i]
	p.i++
	for p.i < len(p.s) {
		c := p.s[p.i]
		if c == '\\' {
			p.i += 2
			continue
		}
		p.i++
		if c == q {
			return
		}
	}
}

// readUntil reads a prelude up to one of the stop bytes at paren depth 0, honouring strings,
// comments and escapes. Returns the text and the stop byte (0 at EOF).
func (p *cssParser) readUntil(stops string) (string, byte) {
	start := p.i
	depth := 0
	var b strings.Builder
	flushFrom := start
	for p.i < len(p.s) {
		c := p.s[p.i]
		switch {
		case c == '\\':
			p.i += 2
			continue
		case c == '"' || c == '\'':
			p.skipString()
			continue
		case c == '/' && p.i+1 < len(p.s) && p.s[p.i+1] == '*':
			b.WriteString(p.s[flushFrom:p.i])
			end := strings.Index(p.s[p.i+2:], "*/")
			if end < 0 {
				p.i = len(p.s)
			} else {
				p.i += end + 4
			}
			flushFrom = p.i
			continue
		case c == '(' || c == '[':
			depth++
		case c == ')' || c == ']':
			if depth > 0 {
				depth--
			}
		}
		if depth == 0 && strings.IndexByte(stops, c) >= 0 {
			b.WriteString(p.s[flushFrom:p.i])
			p.i++
			return b.String(), c
		}
		p.i++
	}
	b.WriteString(p.s[flushFrom:p.i])
	return b.String(), 0
}

// block reads a balanced block body (after '{') and returns its raw text.
func (p *cssParser) block() string {
	start := p.i
	depth := 1
	for p.i < len(p.s) {
		c := p.s[p.i]
		switch {
		case c == '\\':
			p.i += 2
			continue
		case c == '"' || c == '\'':
			p.skipString()
			continue
		case c == '/' && p.i+1 < len(p.s) && p.s[p.i+1] == '*':
			end := strings.Index(p.s[p.i+2:], "*/")
			if end < 0 {
				p.i = len(p.s)
			} else {
				p.i += end + 4
			}
			continue
		case c == '{':
			depth++
		case c == '}':
			depth--
			if depth == 0 {
				body := p.s[start:p.i]
				p.i++
				return body
			}
		}
		p.i++
	}
	return p.s[start:]
}

func (p *cssParser) rules(nested bool) []*cssNode {
	var out []*cssNode
	for {
		for p.i < len(p.s) && (p.s[p.i] == ' ' || p.s[p.i] == '\n' || p.s[p.i] == '\t' || p.s[p.i] == '\r') {
			p.i++
		}
		if p.i >= len(p.s) {
			return out
		}
		if p.s[p.i] == '}' {
			if nested {
				p.i++
				return out
			}
			p.i++
			continue
		}
		if p.s[p.i] == '@' {
			p.i++
			prelude, stop := p.readUntil("{;}")
			name := prelude
			rest := ""
			if k := strings.IndexAny(prelude, " \t\n(\"'"); k >= 0 {
				name, rest = prelude[:k], prelude[k:]
			}
			n := &cssNode{atName: strings.ToLower(name), prelude: strings.TrimSpace(rest)}
			if stop == '{' {
				n.hasBlock = true
				if ruleBlockAtRules[n.atName] {
					n.children = p.rules(true)
				} else {
					n.isDecls = true
					n.decls = p.block()
				}
			} else if stop == '}' {
				p.i-- // let the enclosing level consume it
			}
			out = append(out, n)
			continue
		}
		sel, stop := p.readUntil("{}")
		if stop != '{' {
			if stop == '}' && nested {
				return out
			}
			continue
		}
		n := &cssNode{prelude: strings.TrimSpace(sel), hasBlock: true, isDecls: true}
		n.decls = p.block()
		out = append(out, n)
	}
}

func serializeCSS(nodes []*cssNode, b *strings.Builder) {
	for _, n := range nodes {
		if n.atName != "" {
			b.WriteByte('@')
			b.WriteString(n.atName)
			if n.prelude != "" {
				b.WriteByte(' ')
				b.WriteString(n.prelude)
			}
			if !n.hasBlock {
				b.WriteByte(';')
				continue
			}
			b.WriteByte('{')
			if n.isDecls {
				b.WriteString(n.decls)
			} else {
				serializeCSS(n.children, b)
			}
			b.WriteByte('}')
			continue
		}
		b.WriteString(n.prelude)
		b.WriteByte('{')
		b.WriteString(n.decls)
		b.WriteByte('}')
	}
}

// ---------- media query range syntax ----------

var rangeFeature = regexp.MustCompile(`\(\s*([^()<>=:]+?)\s*(<=|>=|<|>|=)\s*([^()<>=:]+?)\s*(?:(<=|>=|<|>|=)\s*([^()<>=:]+?)\s*)?\)`)

var rangeFeatures = map[string]bool{"width": true, "height": true, "aspect-ratio": true, "resolution": true,
	"device-width": true, "device-height": true, "device-aspect-ratio": true}

func nudge(v string, down bool) string {
	m := regexp.MustCompile(`^(-?[0-9]*\.?[0-9]+)([a-z%]*)$`).FindStringSubmatch(strings.TrimSpace(v))
	if m == nil {
		return v
	}
	f, _ := strconv.ParseFloat(m[1], 64)
	eps := 0.02
	if m[2] == "rem" || m[2] == "em" {
		eps = 0.002
	}
	if down {
		f -= eps
	} else {
		f += eps
	}
	return strconv.FormatFloat(f, 'f', -1, 64) + m[2]
}

// one comparison "feature op value" -> Level 3 feature
func lowerCmp(feature, op, value string) string {
	switch op {
	case ">=":
		return "(min-" + feature + ":" + value + ")"
	case ">":
		return "(min-" + feature + ":" + nudge(value, false) + ")"
	case "<=":
		return "(max-" + feature + ":" + value + ")"
	case "<":
		return "(max-" + feature + ":" + nudge(value, true) + ")"
	default:
		return "(" + feature + ":" + value + ")"
	}
}

func flip(op string) string {
	switch op {
	case "<":
		return ">"
	case "<=":
		return ">="
	case ">":
		return "<"
	case ">=":
		return "<="
	}
	return op
}

// lowerMediaRange rewrites range-syntax features in a media query list.
func lowerMediaRange(q string) string {
	if !strings.ContainsAny(q, "<>=") {
		return q
	}
	return rangeFeature.ReplaceAllStringFunc(q, func(m string) string {
		g := rangeFeature.FindStringSubmatch(m)
		a, op1, b, op2, c := strings.TrimSpace(g[1]), g[2], strings.TrimSpace(g[3]), g[4], strings.TrimSpace(g[5])
		if op2 != "" { // value op feature op value
			if !rangeFeatures[b] {
				return m
			}
			return lowerCmp(b, flip(op1), a) + " and " + lowerCmp(b, op2, c)
		}
		if rangeFeatures[a] {
			return lowerCmp(a, op1, b)
		}
		if rangeFeatures[b] {
			return lowerCmp(b, flip(op1), a)
		}
		return m
	})
}

// ---------- declarations: color-mix, units, container declarations ----------

var lhUnit = regexp.MustCompile(`(^|[^\w.-])(-?[0-9]*\.?[0-9]+)lh\b`)
var cqUnit = regexp.MustCompile(`(^|[^\w.-])(-?[0-9]*\.?[0-9]+)cq(w|h|i|b|min|max)\b`)

func shortHash(s string) string {
	h := sha1.Sum([]byte(s))
	return hex.EncodeToString(h[:5])
}

type cssCtx struct {
	reg        cssRegistry
	seenQuery  map[string]bool
	seenMix    map[string]bool
	seenContSe map[string]bool
}

// replaceColorMix swaps every color-mix(...) in a declaration value for a var() the runtime fills in.
func (cx *cssCtx) replaceColorMix(v string) string {
	for {
		i := strings.Index(v, "color-mix(")
		if i < 0 {
			return v
		}
		// find the matching paren
		depth := 0
		j := i + len("color-mix")
		end := -1
		for k := j; k < len(v); k++ {
			if v[k] == '(' {
				depth++
			} else if v[k] == ')' {
				depth--
				if depth == 0 {
					end = k
					break
				}
			}
		}
		if end < 0 {
			return v
		}
		inner := cx.replaceColorMix(v[j+1 : end]) // nested mixes first
		expr := strings.TrimSpace(inner)
		id := shortHash(expr)
		if !cx.seenMix[id] {
			cx.seenMix[id] = true
			cx.reg.Mixes = append(cx.reg.Mixes, mixEntry{ID: id, Expr: expr})
		}
		v = v[:i] + "var(--wcm-" + id + "," + mixFallback(expr) + ")" + v[end+1:]
	}
}

// mixFallback picks something sensible while the runtime hasn't computed the mix (or can't).
func mixFallback(expr string) string {
	parts := splitTopLevel(expr, ',')
	if len(parts) < 3 {
		return "transparent"
	}
	a, pa := colorAndPct(parts[1])
	b, pb := colorAndPct(parts[2])
	if b == "transparent" {
		if pa < 0 || pa >= 50 {
			return a
		}
		return "transparent"
	}
	if a == "transparent" {
		if pb < 0 || pb >= 50 {
			return b
		}
		return "transparent"
	}
	if pa >= 0 && pa < 50 {
		return b
	}
	return a
}

func colorAndPct(s string) (string, float64) {
	s = strings.TrimSpace(s)
	pct := -1.0
	fields := splitTopLevel(s, ' ')
	var color []string
	for _, f := range fields {
		f = strings.TrimSpace(f)
		if strings.HasSuffix(f, "%") && !strings.Contains(f, "(") {
			if v, err := strconv.ParseFloat(strings.TrimSuffix(f, "%"), 64); err == nil {
				pct = v
				continue
			}
		}
		if f != "" {
			color = append(color, f)
		}
	}
	return strings.Join(color, " "), pct
}

func splitTopLevel(s string, sep byte) []string {
	var out []string
	depth := 0
	start := 0
	var quote byte
	for i := 0; i < len(s); i++ {
		c := s[i]
		if quote != 0 {
			if c == '\\' {
				i++
			} else if c == quote {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '\\':
			i++
		case '(', '[':
			depth++
		case ')', ']':
			depth--
		default:
			if c == sep && depth == 0 {
				out = append(out, s[start:i])
				start = i + 1
			}
		}
	}
	return append(out, s[start:])
}

func (cx *cssCtx) fixDecls(d string, selector string) string {
	if strings.Contains(d, "color-mix(") {
		d = cx.replaceColorMix(d)
	}
	if strings.Contains(d, "lh") {
		d = lhUnit.ReplaceAllStringFunc(d, func(m string) string {
			g := lhUnit.FindStringSubmatch(m)
			f, err := strconv.ParseFloat(g[2], 64)
			if err != nil {
				return m
			}
			return g[1] + strconv.FormatFloat(f*1.5, 'f', -1, 64) + "em"
		})
	}
	if strings.Contains(d, "cq") {
		d = cqUnit.ReplaceAllStringFunc(d, func(m string) string {
			g := cqUnit.FindStringSubmatch(m)
			unit := map[string]string{"w": "vw", "i": "vw", "h": "vh", "b": "vh", "min": "vmin", "max": "vmax"}[g[3]]
			return g[1] + g[2] + unit
		})
	}
	if selector != "" && strings.Contains(d, "container") {
		var names []string
		ctype := ""
		for _, decl := range splitTopLevel(d, ';') {
			k := strings.Index(decl, ":")
			if k < 0 {
				continue
			}
			prop := strings.TrimSpace(strings.ToLower(decl[:k]))
			val := strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(decl[k+1:]), "!important"))
			switch prop {
			case "container-type":
				ctype = val
			case "container-name":
				names = append(names, strings.Fields(val)...)
			case "container":
				parts := strings.SplitN(val, "/", 2)
				names = append(names, strings.Fields(parts[0])...)
				if len(parts) == 2 {
					ctype = strings.TrimSpace(parts[1])
				}
			}
		}
		if (ctype != "" && ctype != "normal") || len(names) > 0 {
			key := selector + "|" + strings.Join(names, " ") + "|" + ctype
			if !cx.seenContSe[key] {
				cx.seenContSe[key] = true
				cx.reg.Containers = append(cx.reg.Containers, containerEntry{Selector: selector, Names: names, Type: ctype})
			}
		}
	}
	return d
}

func prefixSelectors(sel, prefix string) string {
	parts := splitTopLevel(sel, ',')
	for i, p := range parts {
		parts[i] = prefix + strings.TrimSpace(p)
	}
	return strings.Join(parts, ",")
}

// walk transforms nodes in place. prefix is the accumulated container-query scope for style rules.
func (cx *cssCtx) walk(nodes []*cssNode, prefix string, inKeyframes bool) []*cssNode {
	for _, n := range nodes {
		switch {
		case n.atName == "":
			if prefix != "" && !inKeyframes {
				n.prelude = prefixSelectors(n.prelude, prefix)
			}
			sel := ""
			if !inKeyframes {
				sel = n.prelude
			}
			n.decls = cx.fixDecls(n.decls, sel)
		case n.atName == "media":
			n.prelude = lowerMediaRange(n.prelude)
			n.children = cx.walk(n.children, prefix, inKeyframes)
		case n.atName == "container":
			name, cond := "", n.prelude
			if cond != "" && cond[0] != '(' && !strings.HasPrefix(strings.ToLower(cond), "not ") && !strings.HasPrefix(cond, "style(") {
				if k := strings.IndexAny(cond, " ("); k > 0 {
					name, cond = cond[:k], strings.TrimSpace(cond[k:])
				}
			}
			tok := "q" + shortHash(name+"|"+cond)
			if !cx.seenQuery[tok] {
				cx.seenQuery[tok] = true
				cx.reg.Queries = append(cx.reg.Queries, queryEntry{Token: tok, Name: name, Condition: cond})
			}
			n.atName, n.prelude = "media", "all"
			n.children = cx.walk(n.children, prefix+`:where([data-wcq~="`+tok+`"]) `, inKeyframes)
		case n.atName == "keyframes" || n.atName == "-webkit-keyframes":
			n.children = cx.walk(n.children, "", true)
		case n.isDecls:
			if n.atName != "property" {
				n.decls = cx.fixDecls(n.decls, "")
			}
		default:
			n.children = cx.walk(n.children, prefix, inKeyframes)
		}
	}
	return nodes
}

// transformCSS returns lowered CSS and the JSON registry for css-compat.js.
func transformCSS(src string) (string, []byte) {
	cx := &cssCtx{seenQuery: map[string]bool{}, seenMix: map[string]bool{}, seenContSe: map[string]bool{}}
	nodes := cx.walk(parseCSS(src), "", false)
	var b strings.Builder
	b.Grow(len(src) + len(src)/8)
	serializeCSS(nodes, &b)
	reg, _ := json.Marshal(cx.reg)
	return b.String(), reg
}
