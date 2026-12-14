// Package forbidigo is the forbidigo fixture: this file calls both forbidden functions.
package forbidigo

import (
	"fmt"
	stream "io"
	process "os/exec"
)

// Slurp returns everything r yields, however much that is.
func Slurp(r stream.Reader) ([]byte, error) {
	data, err := stream.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("slurp: %w", err)
	}

	return data, nil
}

// Truth builds a command that runs true, with no context to stop it.
func Truth() *process.Cmd {
	return process.Command("true")
}
