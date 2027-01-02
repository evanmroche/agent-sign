//go:build !linux

package server

import "golang.org/x/sys/unix"

// pollLeft: macOS reports POLLHUP also when the client closed only its write side.
const pollLeft = unix.POLLHUP
