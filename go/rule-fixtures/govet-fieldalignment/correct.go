// Package entry is a govet fieldalignment fixture: its struct puts the int64 first, the bools after.
package entry

// Entry is one record.
type Entry struct {
	Size int64
	Seen bool
	Done bool
}
