// Package govet is the govet fixture: this file breaks a standard method signature.
package govet

import "io"

// Sink discards everything written to it.
type Sink struct{}

// WriteTo writes nothing, but not with the signature io.WriterTo requires.
func (Sink) WriteTo(_ io.Writer) error {
	return nil
}
