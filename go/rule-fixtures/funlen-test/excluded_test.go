// The test-file half: the test below runs past funlen's default 40 statements, as
// incorrect.go does, and must lint clean, because the profile drops funlen in _test.go files.
// It fails both halves if that exclusion rule is dropped.
package fixture_test

import (
	"testing"

	"example.com/fixture"
)

func TestCount(t *testing.T) {
	t.Parallel()

	want := fixture.Count()
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--
	want--

	if want < 0 {
		t.Fatalf("Count() left %d", want)
	}
}
