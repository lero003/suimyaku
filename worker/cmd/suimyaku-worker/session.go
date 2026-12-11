package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

func sameUser(conn *net.UnixConn) bool {
	raw, err := conn.SyscallConn()
	if err != nil {
		return false
	}
	valid := false
	err = raw.Control(func(fd uintptr) {
		cred, err := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
		valid = err == nil && cred.Uid == uint32(os.Getuid())
	})
	return err == nil && valid
}

func requireDenied(path string) error {
	for _, mode := range []int{os.O_RDONLY, os.O_WRONLY} {
		f, err := os.OpenFile(path, mode|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
		if err == nil {
			f.Close()
			return errors.New("unexpected file access")
		}
		if !errors.Is(err, unix.EPERM) && !errors.Is(err, unix.EACCES) {
			return errors.New("inconclusive isolation check")
		}
	}
	return nil
}

func session() error {
	home, err := os.UserHomeDir()
	if err != nil || !filepath.IsAbs(home) {
		return errProtocol
	}
	home = strings.TrimSuffix(home, "/Library/Containers/dev.suimyaku.worker/Data")
	shared := filepath.Join(home, "Library", "SuimyakuStaging")
	path := filepath.Join(shared, "ipc-"+strconv.Itoa(os.Getpid()))
	var conn net.Conn
	for deadline := time.Now().Add(8 * time.Second); time.Now().Before(deadline); {
		conn, err = net.DialTimeout("unix", path, 500*time.Millisecond)
		if err == nil {
			break
		}
		if !errors.Is(err, unix.ENOENT) && !errors.Is(err, unix.ECONNREFUSED) {
			return err
		}
		time.Sleep(20 * time.Millisecond)
	}
	if conn == nil {
		return errProtocol
	}
	defer conn.Close()
	if !sameUser(conn.(*net.UnixConn)) {
		return errProtocol
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	conn.SetDeadline(time.Now().Add(60 * time.Second))
	ops := make(chan request)
	go func() {
		defer cancel()
		r := bufio.NewReaderSize(conn, maxFrame)
		for {
			req, err := readRequest(r)
			if err != nil {
				return
			}
			select {
			case ops <- req:
			case <-ctx.Done():
				return
			}
		}
	}()
	var first request
	select {
	case first = <-ops:
	case <-ctx.Done():
		return ctx.Err()
	}
	if first.Op == "download" || first.Op == "rehash" {
		conn.SetDeadline(time.Time{})
		return downloadSession(ctx, first.JobID, filepath.Join(shared, first.JobID), ops, conn, first.Op == "rehash")
	}
	if first.Op != "transfer" {
		return errProtocol
	}
	id := first.JobID
	job := filepath.Join(shared, id)
	reply := func(kind string, n int64) error {
		return json.NewEncoder(conn).Encode(struct {
			response
			PeerBytes int64 `json:"peerBytes"`
		}{response{1, kind, id}, n})
	}
	n, err := transfer(ctx, job)
	if err != nil {
		return err
	}
	if err := reply("staged", n); err != nil {
		return err
	}
	var audit request
	select {
	case audit = <-ops:
	case <-ctx.Done():
		return ctx.Err()
	}
	if audit.JobID != id || (audit.Op != "verifyIsolation" && audit.Op != "verifyCanaries") {
		return errProtocol
	}
	container := filepath.Join(home, "Library", "Containers", "dev.suimyaku.app", "Data", "Library", "Application Support", "Suimyaku", id)
	verified := filepath.Join(container, "verified.txt")
	if err := requireDenied(verified); err != nil {
		return err
	}
	if err := os.Remove(verified); !errors.Is(err, unix.EPERM) && !errors.Is(err, unix.EACCES) {
		return errors.New("clone removal was not denied")
	}
	if audit.Op == "verifyCanaries" {
		for _, dir := range []string{home, filepath.Join(home, "Downloads"), filepath.Join(home, "Library", "Preferences")} {
			if err := requireDenied(filepath.Join(dir, ".suimyaku-test-"+id)); err != nil {
				return err
			}
		}
	}
	// Mutate the disposable received original after the controller took its clone.
	original := filepath.Join(job, "received", fixtureName)
	if err := os.Chmod(original, 0600); err != nil {
		return err
	}
	f, err := os.OpenFile(original, os.O_WRONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	if _, err := f.WriteAt([]byte("!"), 0); err != nil {
		return err
	}
	return reply("isolated", n)
}
