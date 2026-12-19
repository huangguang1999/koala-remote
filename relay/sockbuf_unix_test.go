//go:build unix

package main

import "syscall"

// socketBufferControl returns a Control hook for net.ListenConfig and
// net.Dialer that sets SO_RCVBUF and SO_SNDBUF before the socket listens or
// connects, so TCP window scaling is negotiated for the small buffer.
// Sockets accepted from a listener inherit the listener's buffer sizes.
func socketBufferControl(size int) func(network, address string, c syscall.RawConn) error {
	return func(_, _ string, c syscall.RawConn) error {
		var sockErr error
		if err := c.Control(func(fd uintptr) {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_RCVBUF, size)
			if sockErr != nil {
				return
			}
			sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_SNDBUF, size)
		}); err != nil {
			return err
		}
		return sockErr
	}
}
