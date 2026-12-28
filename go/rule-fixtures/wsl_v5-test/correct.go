// Package fixture is a wsl_v5 fixture: Score sets its if apart with a blank line.
package fixture

// Score returns left doubled plus right plus one, or left doubled when that is larger.
func Score(left, right int) int {
	left *= 2
	right++

	if left > right {
		return left
	}

	return left + right
}
