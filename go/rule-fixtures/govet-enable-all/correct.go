// Package entry is a govet fixture: its struct pads a bool on each side of an int64, which
// fieldalignment would report. The profile disables fieldalignment (quality-kit#223), so this
// half must lint clean; it fails again if the disable is dropped.
package entry

// Entry is one record.
type Entry struct {
	Seen bool
	Size int64
	Done bool
}
