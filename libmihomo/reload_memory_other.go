//go:build !ios || !cgo

package libmihomo

func readSystemHeadroom() int64 { return -1 }
