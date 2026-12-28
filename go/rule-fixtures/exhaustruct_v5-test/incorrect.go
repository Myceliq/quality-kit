// Package fixture is an exhaustruct_v5 fixture: Half leaves Right out of its literal, which
// exhaustruct_v5 reports in non-test code. excluded_test.go leaves out the same field.
package fixture

// Pair holds two values.
type Pair struct {
	Left  int
	Right int
}

// Half sets Left only.
func Half() Pair {
	return Pair{Left: 1}
}
