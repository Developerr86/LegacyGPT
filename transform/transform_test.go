package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/evanw/esbuild/pkg/api"
)

// WC_SAMPLES=dir go test -run TestSamples -v  — lowers every .js in dir into dir/../lowered
func TestSamples(t *testing.T) {
	dir := os.Getenv("WC_SAMPLES")
	if dir == "" {
		t.Skip("WC_SAMPLES not set")
	}
	outDir := filepath.Join(filepath.Dir(dir), "lowered")
	os.MkdirAll(outDir, 0o755)
	files, _ := filepath.Glob(filepath.Join(dir, "*.js"))
	start := time.Now()
	for _, f := range files {
		b, _ := os.ReadFile(f)
		res := api.Transform(string(b), api.TransformOptions{
			Loader: api.LoaderJS, Format: api.FormatESModule,
			Engines:   []api.Engine{{Name: api.EngineSafari, Version: "15.6"}},
			Supported: forceLower, Charset: api.CharsetUTF8, LogLevel: api.LogLevelSilent,
		})
		if len(res.Errors) > 0 {
			t.Errorf("%s: %v", f, res.Errors[0].Text)
			continue
		}
		os.WriteFile(filepath.Join(outDir, filepath.Base(f)), res.Code, 0o644)
	}
	t.Logf("%d files in %v", len(files), time.Since(start))
}
