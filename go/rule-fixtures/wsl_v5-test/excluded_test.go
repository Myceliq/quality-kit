// The test-file half: the if below is cuddled under two statements, as in incorrect.go, and
// must lint clean, because the profile drops wsl_v5 in _test.go files. It fails both halves if
// that exclusion rule is dropped.
package fixture_test

import (
	"testing"

	"example.com/fixture"
)

func TestSum(t *testing.T) {
	t.Parallel()

	got := fixture.Sum(1, 2)
	want := 4
	if got != want {
		t.Fatalf("Sum(1, 2) = %d, want %d", got, want)
	}
}
