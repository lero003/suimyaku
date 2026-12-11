package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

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
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	conn.SetDeadline(time.Now().Add(60 * time.Second))
	ops := make(chan request)
	go func() {
		defer cancel()
		r := bufio.NewReaderSize(conn, maxFrame)
		for {
			line, err := r.ReadSlice('\n')
			if err != nil || !utf8.Valid(line) {
				return
			}
			d := json.NewDecoder(bytes.NewReader(line))
			d.DisallowUnknownFields()
			var req request
			if d.Decode(&req) != nil || d.Decode(new(any)) != io.EOF || req.Version != 1 || !jobIDPattern.MatchString(req.JobID) {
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
	if err := requireDenied(filepath.Join(container, "verified.txt")); err != nil {
		return err
	}
	if audit.Op == "verifyCanaries" {
		for _, dir := range []string{home, filepath.Join(home, "Downloads")} {
			if err := requireDenied(filepath.Join(dir, ".suimyaku-test-"+id)); err != nil {
				return err
			}
		}
	}
	return reply("isolated", n)
}
