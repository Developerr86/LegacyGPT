package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMediaRange(t *testing.T) {
	cases := map[string]string{
		"(width>=40rem)":                 "(min-width:40rem)",
		"(width < 40rem)":                "(max-width:39.998rem)",
		"(30rem<=width<40rem)":           "(min-width:30rem) and (max-width:39.998rem)",
		"screen and (height>600px)":      "screen and (min-height:600.02px)",
		"(min-width:10px)":               "(min-width:10px)",
		"(prefers-reduced-motion:reduce)": "(prefers-reduced-motion:reduce)",
	}
	for in, want := range cases {
		if got := lowerMediaRange(in); got != want {
			t.Errorf("%q -> %q, want %q", in, got, want)
		}
	}
}

func TestTransformSmall(t *testing.T) {
	in := `@layer a,b;@media (width<40rem){.b{color:red}}@container sidebar (width>=20rem){.g,.h:hover{color:color-mix(in oklab,var(--x) 20%,transparent)}}.c{container-type:inline-size;container-name:main;height:2lh}@keyframes k{0%{opacity:0}to{opacity:1}}@supports (color:color-mix(in srgb,red,red)){.d{color:red}}`
	out, reg := transformCSS(in)
	t.Log(out)
	t.Log(string(reg))
	for _, want := range []string{`@layer a,b;`, `(max-width:39.998rem)`, `:where([data-wcq~="q`, `var(--wcm-`, `height:3em`, `@keyframes k{0%{opacity:0}to{opacity:1}}`, `@supports (color:color-mix(in srgb,red,red))`} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q", want)
		}
	}
}

// Parser round trip on real stylesheets: WC_CSS=dir go test -run TestRoundTrip
func TestRoundTrip(t *testing.T) {
	dir := os.Getenv("WC_CSS")
	if dir == "" {
		t.Skip()
	}
	files, _ := filepath.Glob(filepath.Join(dir, "*.css"))
	for _, f := range files {
		b, _ := os.ReadFile(f)
		var sb strings.Builder
		serializeCSS(parseCSS(string(b)), &sb)
		norm := func(s string) string { return strings.Join(strings.Fields(s), "") }
		if norm(sb.String()) != norm(string(b)) {
			a, c := norm(sb.String()), norm(string(b))
			i := 0
			for i < len(a) && i < len(c) && a[i] == c[i] {
				i++
			}
			t.Errorf("%s: round trip differs at %d: got %q want %q", filepath.Base(f), i, a[max(0, i-80):min(len(a), i+80)], c[max(0, i-80):min(len(c), i+80)])
		}
		out, reg := transformCSS(string(b))
		t.Logf("%s: %d -> %d bytes, registry %d bytes", filepath.Base(f), len(b), len(out), len(reg))
		os.WriteFile(filepath.Join(os.TempDir(), "wc-"+filepath.Base(f)), []byte(out), 0o644)
	}
}
