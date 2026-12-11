package main

import (
	"bufio"
	"bytes"
	"fmt"
	"strings"
	"testing"
)

const ipcID = "2eea7ca8-f48f-4f66-9db3-668248f972b8"

func ipcHeader(op string, plan, torrent int) string {
	return fmt.Sprintf(`{"version":1,"op":%q,"jobID":%q,"planBytes":%d,"torrentBytes":%d}`+"\n", op, ipcID, plan, torrent)
}

func TestTransferFrames(t *testing.T) {
	for _, invalid := range []string{
		ipcHeader("download", 0, 1), ipcHeader("download", -1, 1),
		ipcHeader("download", 1, -1), ipcHeader("download", maxPlan+1, 0),
		ipcHeader("download", 1, maxTorrent+1), ipcHeader("rehash", 1, 0),
		ipcHeader("status", 0, 1), ipcHeader("status", 4, 0),
		strings.Repeat(" ", maxFrame) + ipcHeader("status", 0, 0),
	} {
		if _, err := readRequest(bufio.NewReaderSize(strings.NewReader(invalid), maxFrame*2)); err == nil {
			t.Fatal("invalid lengths accepted")
		}
	}
	for _, n := range []int{0, 1, 4096, maxTorrent} {
		var wire bytes.Buffer
		plan := []byte("{\n}\n")
		wire.WriteString(ipcHeader("download", len(plan), n))
		wire.Write(plan)
		wire.Write(bytes.Repeat([]byte{'\n'}, n))
		wire.WriteString(ipcHeader("status", 0, 0))
		r := bufio.NewReaderSize(&wire, maxFrame)
		req, err := readRequest(r)
		if err != nil {
			t.Fatal(err)
		}
		input, err := readInput(r, req)
		if err != nil || !bytes.Equal(input.plan, plan) || len(input.torrent) != n {
			t.Fatal("lost input bytes")
		}
		poll, err := readRequest(r)
		if err != nil || poll.Op != "status" {
			t.Fatal("lost next poll")
		}
	}
	for _, body := range []string{"", "x", "{}short"} {
		if _, err := readInput(strings.NewReader(body), request{PlanBytes: 2, TorrentBytes: 6}); err == nil {
			t.Fatal("accepted truncated input")
		}
	}
}

func FuzzIPC(f *testing.F) {
	f.Add([]byte(ipcHeader("download", 2, 3) + "{}foo"))
	f.Add([]byte(ipcHeader("status", 0, 0)))
	f.Add([]byte(ipcHeader("download", maxPlan, maxTorrent+1)))
	f.Fuzz(func(t *testing.T, data []byte) {
		r := bufio.NewReaderSize(bytes.NewReader(data), maxFrame)
		req, err := readRequest(r)
		if err != nil {
			return
		}
		if req.PlanBytes < 0 || req.PlanBytes > maxPlan || req.TorrentBytes < 0 || req.TorrentBytes > maxTorrent {
			t.Fatal("unbounded body")
		}
		if req.PlanBytes > 0 && req.PlanBytes+req.TorrentBytes <= len(data) {
			_, _ = readInput(r, req)
		}
	})
}
