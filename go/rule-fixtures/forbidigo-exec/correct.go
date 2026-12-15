// Package version is a forbidigo fixture: it starts a command ctx can cancel.
package version

import (
	"context"
	"fmt"
	"os/exec"
)

// Go reports the output of `go version`.
func Go(ctx context.Context) ([]byte, error) {
	out, err := exec.CommandContext(ctx, "go", "version").Output()
	if err != nil {
		return nil, fmt.Errorf("go version: %w", err)
	}

	return out, nil
}
