package server

import "golang.org/x/sys/unix"

// pollLeft asks poll also about a client that closed only its write side.
const pollLeft = unix.POLLRDHUP
