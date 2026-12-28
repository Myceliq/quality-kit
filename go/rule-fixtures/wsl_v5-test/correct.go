// Package fixture is a wsl_v5 fixture: Sum sets its if apart with a blank line.
package fixture

// Sum returns left doubled plus right plus one, or left doubled when that is larger.
func Sum(left, right int) int {
	left *= 2
	right++

	if left > right {
		return left
	}

	return left + right
}
