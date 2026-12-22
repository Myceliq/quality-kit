// Package body is a nolintlint fixture: its exception names the linter and the reason.
package body

import (
	"fmt"
	"io"
)

// MaxSize bounds a read, in bytes.
const MaxSize = 64 << 10

// Read reads at most MaxSize bytes of r.
func Read(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r, MaxSize)) //nolint:forbidigo // bounded by io.LimitReader(MaxSize)
	if err != nil {
		return nil, fmt.Errorf("read: %w", err)
	}

	return b, nil
}
