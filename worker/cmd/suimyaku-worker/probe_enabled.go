//go:build suimyaku_probe

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"

	"strings"

	g "github.com/anacrolix/generics"
	"github.com/anacrolix/torrent/storage"
	"golang.org/x/sys/unix"
)

const probeContents = "suimyaku staging probe\n"

func probeCommand(args []string) bool {
	return len(args) == 2 && args[1] == "--stdio-probe" && run(os.Stdin, os.Stdout, ".") == nil
}
func run(stdin io.Reader, stdout io.Writer, staging string) error {
	reader := bufio.NewReaderSize(stdin, maxFrame)
	for {
		req, err := readRequest(reader)
		if err == io.EOF {
			return nil
		}
		if err != nil || req.Op != "probe" {
			return errProtocol
		}
		// Mkdir must succeed exclusively. Never reopen an existing job directory.
		job := filepath.Join(staging, req.JobID)
		if err := os.Mkdir(job, 0700); err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(job, "probe.txt"), []byte(probeContents), 0600); err != nil {
			return err
		}
		if err := json.NewEncoder(stdout).Encode(response{1, "staged", req.JobID}); err != nil {
			return err
		}
	}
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

func probeSession(ctx context.Context, first request, home, shared string, ops <-chan request, conn net.Conn) error {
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
	container := filepath.Join(home, "Library", "Containers", "dev.suimyaku.probe", "Data", "Library", "Application Support", "Suimyaku", id)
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

const probeBuild = true

func fixtureStorage(job string) (string, storage.ClientImplCloser, error) {
	root := filepath.Join(job, "payload")
	if err := os.Mkdir(root, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return "", nil, errProtocol
	}
	if st, err := os.Lstat(root); err != nil || !st.IsDir() {
		return "", nil, errProtocol
	}
	store := storage.NewFileOpts(storage.NewFileClientOpts{ClientBaseDir: root, PieceCompletion: storage.NewMapPieceCompletion(), UsePartFiles: g.Some(false), DisableMmap: true, KeepFileModes: true,
		FilePathMaker: func(o storage.FilePathMakerOpts) string {
			return keyedPath(strings.Join(o.File.PathComponents(o.Info), "/"))
		}})
	return root, store, nil

}
