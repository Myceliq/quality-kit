// Package greet is a forbidigo fixture: it writes to the io.Writer it is given.
package greet

import (
	"fmt"
	"io"
)

// Hello writes a greeting to w.
func Hello(w io.Writer) error {
	_, err := fmt.Fprintln(w, "hello")
	if err != nil {
		return fmt.Errorf("hello: %w", err)
	}

	return nil
}
