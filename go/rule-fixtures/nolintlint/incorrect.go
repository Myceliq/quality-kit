// Package nolintlint is the nolintlint fixture: both directives here are malformed.
package nolintlint

// Calls counts calls; its directive names a linter but gives no reason.
var Calls int //nolint:gochecknoglobals

// Total sums calls; its directive gives a reason but names no linter.
var Total int //nolint // a fixture needs a second package-level counter
