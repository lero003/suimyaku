package main

import (
	"bufio"
	"context"
	"io"
	"net"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// Read once, before starting the status loop. Keep the same buffered reader
// across the header, both bodies and subsequent polls.
type transferInput struct {
	plan, torrent []byte
	broker        *net.UnixConn
}

func readInput(r io.Reader, req request) (transferInput, error) {
	read := func(n int) ([]byte, error) {
		body := make([]byte, n)
		if _, err := io.ReadFull(r, body); err != nil {
			return nil, errProtocol
		}
		return body, nil
	}
	plan, err := read(req.PlanBytes)
	if err != nil {
		return transferInput{}, err
	}
	torrent, err := read(req.TorrentBytes)
	return transferInput{plan: plan, torrent: torrent}, err
}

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
	endpoint := shared
	if group := os.Getenv("SUIMYAKU_GROUP"); filepath.IsAbs(group) {
		endpoint = group
	}
	path := filepath.Join(endpoint, "ipc-0")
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
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	var broker *net.UnixConn
	if !probeBuild {
		broker, err = openBroker(conn.(*net.UnixConn))
		if err != nil {
			return err
		}
		defer broker.Close()
	}
	if broker != nil {
		// The session owns the endpoint across tracker rotations. Interrupt
		// pending descriptor reads immediately on controller disconnect.
		stop := context.AfterFunc(ctx, func() { broker.Close() })
		defer stop()
	}
	r := bufio.NewReaderSize(conn, maxFrame)
	first, err := readRequest(r)
	if err != nil {
		return err
	}
	var input transferInput
	transfer := first.Op == "download" || first.Op == "rehash"
	if transfer {
		conn.SetDeadline(time.Now().Add(35 * time.Second))
		input, err = readInput(r, first)
		input.broker = broker
		if err != nil {
			return err
		}
		conn.SetDeadline(time.Time{})
	} else {
		conn.SetDeadline(time.Now().Add(60 * time.Second))
	}
	// One poll may arrive while the engine is busy. Keep reading so that
	// controller EOF still reaches the shutdown watchdog in that case.
	ops := make(chan request, 1)
	go func() {
		defer func() {
			// This process owns a single connection and job. Allow the final
			// tracker event, then exit even if the engine is stuck in teardown.
			cancel()
			time.AfterFunc(4*time.Second, func() { os.Exit(1) })
		}()
		for {
			req, err := readRequest(r)
			if err != nil || req.PlanBytes != 0 || req.JobID != first.JobID || (transfer && req.Op != "status") {
				return
			}
			select {
			case ops <- req:
			case <-ctx.Done():
				return
			default:
				// A second outstanding command violates request/reply order.
				return
			}
		}
	}()
	if transfer {
		return downloadSession(ctx, first.JobID, filepath.Join(shared, first.JobID), ops, conn, first.Op == "rehash", input)
	}
	return probeSession(ctx, first, home, shared, ops, conn)
}
