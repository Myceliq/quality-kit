// Package fixture is a wsl_v5 fixture: Sum cuddles an if under two statements, which wsl_v5
// reports in non-test code. excluded_test.go cuddles the same way.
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
