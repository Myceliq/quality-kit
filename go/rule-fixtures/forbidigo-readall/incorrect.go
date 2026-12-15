// Package body is a forbidigo fixture: an unbounded read dressed as the bounded form. A bare
// io.ReadAll(r) is the runner's own self-check fixture (go/golangci-rules.test.sh).
package body

import (
	"bytes"
	"fmt"
	"io"
)

// MaxSize bounds a read, in bytes.
const MaxSize = 64 << 10

// Nested reads r whole first, then limits the copy: the inner ReadAll is unbounded.
func Nested(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(bytes.NewReader(Must(io.ReadAll(r))), MaxSize))
	if err != nil {
		return nil, fmt.Errorf("nested: %w", err)
	}

	return b, nil
}

// Must drops a read's error.
func Must(b []byte, _ error) []byte {
	return b
}
