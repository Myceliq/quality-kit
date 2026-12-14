// Package forbidigo is the forbidigo fixture: this file uses the sanctioned replacements.
package forbidigo

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os/exec"
)

// maxRead caps how many bytes ReadCapped consumes.
const maxRead = 1 << 20

// ReadCapped returns at most maxRead bytes from r.
func ReadCapped(r io.Reader) ([]byte, error) {
	var buf bytes.Buffer

	_, err := buf.ReadFrom(io.LimitReader(r, maxRead))
	if err != nil {
		return nil, fmt.Errorf("read capped: %w", err)
	}

	return buf.Bytes(), nil
}

// TruthContext builds a command that runs true and stops with ctx.
func TruthContext(ctx context.Context) *exec.Cmd {
	return exec.CommandContext(ctx, "true")
}
