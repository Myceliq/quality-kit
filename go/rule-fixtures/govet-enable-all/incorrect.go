// Package entry is a govet fixture: an inner err shadows the outer one, which only the shadow
// analyzer reports, and shadow is off in govet's default set. This half fails if enable-all goes.
package entry

import (
	"errors"
	"fmt"
	"strconv"
)

// errEmpty reports an empty input.
var errEmpty = errors.New("empty input")

// Parse reads text as a decimal integer.
func Parse(text string) (int, error) {
	value, err := strconv.Atoi(text)
	if text == "" {
		err := errEmpty

		return 0, err
	}

	if err != nil {
		return 0, fmt.Errorf("parse %q: %w", text, err)
	}

	return value, nil
}
