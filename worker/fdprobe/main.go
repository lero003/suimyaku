//go:build darwin && suimyaku_probe

// Dedicated sandbox test helper. Not linked into the transfer worker.
package main

import (
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"time"

	"golang.org/x/sys/unix"
)

var uuid = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")

func denied(path string, flags int) bool {
	fd, err := unix.Open(path, flags|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err == nil {
		unix.Close(fd)
		return false
	}
	return errors.Is(err, unix.EPERM) || errors.Is(err, unix.EACCES)
}

func exercise(c *net.UnixConn, root string) string {
	var marker [1]byte
	control := make([]byte, unix.CmsgSpace(4))
	n, size, flags, _, err := c.ReadMsgUnix(marker[:], control)
	if err != nil || n != 1 || marker[0] != 'F' || flags&unix.MSG_CTRUNC != 0 {
		return "recvmsg"
	}
	messages, err := unix.ParseSocketControlMessage(control[:size])
	if err != nil || len(messages) != 1 {
		return "control"
	}
	fds, err := unix.ParseUnixRights(&messages[0])
	if err != nil || len(fds) != 1 {
		return "rights"
	}
	unix.CloseOnExec(fds[0])
	file := os.NewFile(uintptr(fds[0]), "approved")
	defer file.Close()
	var request struct{ Own, Other string }
	if json.NewDecoder(io.LimitReader(c, 512)).Decode(&request) != nil ||
		!uuid.MatchString(request.Own) || !uuid.MatchString(request.Other) || request.Own == request.Other {
		return "request"
	}
	var data [36]byte
	if _, err := file.ReadAt(data[:], 0); err != nil || string(data[:]) != request.Own {
		return "read"
	}
	if _, err := file.WriteAt([]byte("-ok"), int64(len(data))); err != nil {
		return "write"
	}
	// Even the approved payload must remain inaccessible by path. ENOENT
	// cannot count as success; the controller checks both contents again.
	for _, id := range []string{request.Own, request.Other} {
		path := filepath.Join(root, id, "payload")
		if !denied(filepath.Dir(path), unix.O_DIRECTORY|unix.O_RDONLY) {
			return "directory-open"
		}
		for _, name := range []string{"payload", "input.torrent"} {
			file := filepath.Join(root, id, name)
			if !denied(file, unix.O_RDONLY) || !denied(file, unix.O_WRONLY) {
				return "direct-open"
			}
			if err := unix.Unlink(file); !errors.Is(err, unix.EPERM) && !errors.Is(err, unix.EACCES) {
				return "unlink"
			}
		}
	}
	return "ok"
}

func main() {
	home := os.Getenv("SUIMYAKU_ACCOUNT_HOME")
	if !filepath.IsAbs(home) {
		os.Exit(1)
	}
	root := filepath.Join(home, "Library", "SuimyakuFDChecks")
	conn, err := net.DialTimeout("unix", filepath.Join(root, "ipc-0"), 2*time.Second)
	if err != nil {
		os.Exit(1)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(30 * time.Second))
	result := exercise(conn.(*net.UnixConn), root)
	if json.NewEncoder(conn).Encode(map[string]string{"result": result}) == nil {
		// Stay alive until the controller closes this job's socket.
		_, _ = io.CopyN(io.Discard, conn, 1)
	}
}
