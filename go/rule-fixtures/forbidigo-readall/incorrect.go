// Package body is a forbidigo fixture: it reads a reader whole with io.ReadAll.
package body

import (
	"fmt"
	"io"
)

// Read reads r to its end, however long it is.
func Read(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("read: %w", err)
	}

	return b, nil
}
