// Package forbidigo is the forbidigo fixture: this file calls both forbidden functions.
package forbidigo

import (
	"fmt"
	"io"
	"os/exec"
)

// Slurp returns everything r yields, however much that is.
func Slurp(r io.Reader) ([]byte, error) {
	data, err := io.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("slurp: %w", err)
	}

	return data, nil
}

// Truth builds a command that runs true, with no context to stop it.
func Truth() *exec.Cmd {
	return exec.Command("true")
}
