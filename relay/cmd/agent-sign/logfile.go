package main

import (
	"bytes"
	"io"
	"os"
)

// A log over logMax is cut to about its last logKeep bytes.
const (
	logMax  = 5_000_000
	logKeep = 1_000_000
)

// trimWriter writes the log to out, and cuts the file at path before a line when it is too large. A log.Logger writes
// one line at a time, so no line gets lost in a cut.
type trimWriter struct {
	path string
	out  *os.File
}

func (w trimWriter) Write(b []byte) (int, error) {
	// A log that cannot be cut still gets its lines. serve has reported the error at its start.
	trimLog(w.path, w.out)
	return w.out.Write(b)
}

// trimLog cuts the log file at path when it is too large and out writes to it. launchd
// never rotates the log of a LaunchAgent. The file stays the same one, because launchd
// can hold it open. When out is a terminal, a pipe, or another file, nothing changes.
func trimLog(path string, out *os.File) error {
	cur, err := out.Stat()
	if path == "" || err != nil || !cur.Mode().IsRegular() || cur.Size() <= logMax {
		return nil
	}
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	if fi, err := f.Stat(); err != nil || !os.SameFile(fi, cur) {
		return err
	}
	tail := make([]byte, logKeep)
	n, err := f.ReadAt(tail, cur.Size()-logKeep)
	if err != nil && err != io.EOF {
		return err
	}
	tail = tail[:n]
	// Start with a whole line.
	if i := bytes.IndexByte(tail, '\n'); i >= 0 {
		tail = tail[i+1:]
	}
	if _, err := f.WriteAt(tail, 0); err != nil {
		return err
	}
	if err := f.Truncate(int64(len(tail))); err != nil {
		return err
	}
	// Without O_APPEND, the next line would go to the old end and leave a hole.
	_, err = out.Seek(0, io.SeekEnd)
	return err
}
