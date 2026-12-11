//go:build suimyaku_probe

package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestPeerTransfer(t *testing.T) {
	dir := t.TempDir()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	n, err := transfer(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(dir, "received", fixtureName))
	if err != nil || int64(len(data)) != n || !bytes.Equal(data, bytes.Repeat([]byte("Suimyaku PoC\n"), 8192)) {
		t.Fatal("received fixture mismatch", err)
	}
}
