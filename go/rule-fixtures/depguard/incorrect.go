// Package store is a depguard fixture: it imports a sibling system its contract entry omits.
package store

import "example.com/fixture/internal/cache"

// Size is the cache size.
const Size = cache.Size
