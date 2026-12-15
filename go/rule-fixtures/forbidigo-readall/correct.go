// Package body is a forbidigo fixture: it reads at most MaxSize bytes, the two bounded ways.
package body

import (
	"bytes"
	"errors"
	"fmt"
	"io"
)

// MaxSize bounds a read, in bytes.
const MaxSize = 64 << 10

// Read reads at most MaxSize bytes of r: io.ReadAll over an io.LimitReader, the form #184 prescribes.
func Read(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r, MaxSize))
	if err != nil {
		return nil, fmt.Errorf("read: %w", err)
	}

	return b, nil
}

// Copy reads at most MaxSize bytes of r with io.CopyN.
func Copy(r io.Reader) ([]byte, error) {
	var buf bytes.Buffer

	_, err := io.CopyN(&buf, r, MaxSize)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("copy: %w", err)
	}

	return buf.Bytes(), nil
}
