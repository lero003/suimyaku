package main

import (
	"bufio"
	"context"
	"net"
	"os"
	"path/filepath"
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
	shared := filepath.Join(home, "Library", "SuimyakuStaging")
	path := filepath.Join(shared, "ipc-0")
	conn, err := net.DialTimeout("unix", path, time.Second)
	if err != nil {
		return err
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
