// Package body is a nolintlint fixture: its exception names the linter but gives no reason.
package body

import (
	"fmt"
	"io"
)

// MaxSize bounds a read, in bytes.
const MaxSize = 64 << 10

// Read reads at most MaxSize bytes of r.
func Read(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r, MaxSize)) //nolint:forbidigo
	if err != nil {
		return nil, fmt.Errorf("read: %w", err)
	}

	return b, nil
}
