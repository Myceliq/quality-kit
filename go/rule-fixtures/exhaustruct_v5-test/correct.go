// Package fixture is an exhaustruct_v5 fixture: Half names every field of its literal.
package fixture

// Pair holds two values.
type Pair struct {
	Left  int
	Right int
}

// Half sets Left and leaves Right zero.
func Half() Pair {
	return Pair{Left: 1, Right: 0}
}
