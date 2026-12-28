// The test-file half: the literal below leaves out Right, as incorrect.go does, and must lint
// clean, because the profile drops exhaustruct_v5 in _test.go files. It fails both halves if
// that exclusion rule is dropped.
package fixture_test

import (
	"testing"

	"example.com/fixture"
)

func TestHalf(t *testing.T) {
	t.Parallel()

	if got := fixture.Half(); got != (fixture.Pair{Left: 1}) {
		t.Fatalf("Half() = %v", got)
	}
}
