// Package main is built as a C archive (libwctransform.a) and linked into the iOS app.
// It lowers modern JavaScript that iOS 15 WebKit cannot run, using esbuild.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"strings"
	"unsafe"

	"github.com/evanw/esbuild/pkg/api"
)

// Features lowered even though Safari 15 claims them: JSC 15 mis-resolves outer variables in
// some class field initializers ("Can't find variable"), so all class fields/privates/static
// blocks are compiled to constructor code.
var forceLower = map[string]bool{
	"class-field":                false,
	"class-private-field":        false,
	"class-private-method":       false,
	"class-private-accessor":     false,
	"class-private-brand-check":  false,
	"class-static-field":         false,
	"class-private-static-field": false,
	"class-private-static-method": false,
	"class-private-static-accessor": false,
	"class-static-blocks":        false,
	"regexp-lookbehind-assertions": false,
	"regexp-unicode-property-escapes": true,
	"regexp-set-notation":        false,
}

//export WCTransformJS
func WCTransformJS(src *C.char, srcLen C.int, isModule C.int, out **C.char, outLen *C.int) C.int {
	code := C.GoStringN(src, srcLen)
	format := api.FormatDefault
	if isModule != 0 {
		format = api.FormatESModule
	}
	res := api.Transform(code, api.TransformOptions{
		Loader:            api.LoaderJS,
		Format:            format,
		Engines:           []api.Engine{{Name: api.EngineSafari, Version: "15.6"}},
		Supported:         forceLower,
		MinifyWhitespace:  false,
		MinifySyntax:      false,
		MinifyIdentifiers: false,
		LegalComments:     api.LegalCommentsNone,
		Charset:           api.CharsetUTF8,
		LogLevel:          api.LogLevelSilent,
	})
	if len(res.Errors) > 0 {
		var b strings.Builder
		for _, e := range res.Errors {
			b.WriteString(e.Text)
			if e.Location != nil {
				b.WriteString(" @")
				b.WriteString(e.Location.LineText[:min(len(e.Location.LineText), 120)])
			}
			b.WriteString("\n")
		}
		msg := b.String()
		*out = C.CString(msg)
		*outLen = C.int(len(msg))
		return 1
	}
	*out = (*C.char)(C.CBytes(res.Code))
	*outLen = C.int(len(res.Code))
	return 0
}

//export WCTransformCSS
func WCTransformCSS(src *C.char, srcLen C.int, out **C.char, outLen *C.int, reg **C.char, regLen *C.int) C.int {
	css, registry := transformCSS(C.GoStringN(src, srcLen))
	*out = (*C.char)(C.CBytes([]byte(css)))
	*outLen = C.int(len(css))
	*reg = (*C.char)(C.CBytes(registry))
	*regLen = C.int(len(registry))
	return 0
}

//export WCLowerMediaQuery
func WCLowerMediaQuery(src *C.char, srcLen C.int, out **C.char, outLen *C.int) {
	q := lowerMediaRange(C.GoStringN(src, srcLen))
	*out = C.CString(q)
	*outLen = C.int(len(q))
}

//export WCFree
func WCFree(p *C.char) { C.free(unsafe.Pointer(p)) }

func main() {}
