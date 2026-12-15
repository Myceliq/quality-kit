// Package entry is a govet fieldalignment fixture: its struct pads a bool on each side of an int64.
package entry

// Entry is one record.
type Entry struct {
	Seen bool
	Size int64
	Done bool
}
