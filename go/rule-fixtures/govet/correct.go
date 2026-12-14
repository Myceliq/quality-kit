// Package govet is the govet fixture: this file keeps the standard method signature.
package govet

import "io"

// Drain discards everything written to it.
type Drain struct{}

// WriteTo writes nothing and reports zero bytes, as io.WriterTo requires.
func (Drain) WriteTo(_ io.Writer) (int64, error) {
	return 0, nil
}
