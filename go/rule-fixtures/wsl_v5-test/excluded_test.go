// The test-file half: the if below is cuddled under two statements, as in incorrect.go, and
// must lint clean, because the profile drops wsl_v5 in _test.go files. It fails both halves if
// that exclusion rule is dropped.
package fixture_test

import (
	"testing"

	"example.com/fixture"
)

func TestScore(t *testing.T) {
	t.Parallel()

	got := fixture.Score(1, 2)
	want := 5 // left doubles to 2, right steps to 3: 2 is not larger, so 2 + 3
	if got != want {
		t.Fatalf("Score(1, 2) = %d, want %d", got, want)
	}
}
