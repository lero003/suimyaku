package main

import (
	"bufio"
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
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

func session() error {
	home := os.Getenv("SUIMYAKU_ACCOUNT_HOME")
	if !filepath.IsAbs(home) {
		return errProtocol
	}
	var err error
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
	return probeSession(ctx, first, home, shared, ops, conn)
}
