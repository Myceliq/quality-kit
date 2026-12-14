// Package body is a forbidigo fixture: it reads at most MaxSize bytes with io.CopyN.
package body

import (
	"bytes"
	"errors"
	"fmt"
	"io"
)

// MaxSize bounds a read, in bytes.
const MaxSize = 64 << 10

// Read reads at most MaxSize bytes of r.
func Read(r io.Reader) ([]byte, error) {
	var buf bytes.Buffer

	_, err := io.CopyN(&buf, r, MaxSize)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("read: %w", err)
	}

	return buf.Bytes(), nil
}
