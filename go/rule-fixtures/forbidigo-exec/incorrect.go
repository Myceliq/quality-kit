// Package version is a forbidigo fixture: it starts a command no context can cancel.
package version

import (
	"fmt"
	"os/exec"
)

// Go reports the output of `go version`.
func Go() ([]byte, error) {
	out, err := exec.Command("go", "version").Output()
	if err != nil {
		return nil, fmt.Errorf("go version: %w", err)
	}

	return out, nil
}
