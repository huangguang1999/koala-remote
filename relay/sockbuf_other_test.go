//go:build !unix

package main

import "syscall"

// socketBufferControl is a no-op on platforms without Unix socket options;
// the backpressure tests then run with the system's default buffer sizes.
func socketBufferControl(int) func(network, address string, c syscall.RawConn) error {
	return nil
}
