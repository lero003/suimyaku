//go:build suimyaku_probe

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const id = "51a09697-75b7-49e7-bfaf-ca3aef2944ab"
const frame = `{"version":1,"op":"probe","jobID":"` + id + `"}` + "\n"

func TestProbeAndEOF(t *testing.T) {
	staging := t.TempDir()
	var out bytes.Buffer
	if err := run(strings.NewReader(frame), &out, staging); err != nil {
		t.Fatal(err)
	}
	if out.String() != `{"version":1,"result":"staged","jobID":"`+id+`"}`+"\n" {
		t.Fatal("unexpected response")
	}
	path := filepath.Join(staging, id, "probe.txt")
	content, err := os.ReadFile(path)
	if err != nil || string(content) != probeContents {
		t.Fatal("incorrect staging file")
	}
	if err := os.WriteFile(path, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := run(strings.NewReader(frame), &out, staging); err == nil {
		t.Fatal("accepted reused job ID")
	}
	if content, err = os.ReadFile(path); err != nil || string(content) != "keep" {
		t.Fatal("overwrote existing file")
	}
}

func TestInvalidRequests(t *testing.T) {
	for name, input := range map[string]string{
		"bad id":        strings.Replace(frame, id, "../other", 1),
		"version":       strings.Replace(frame, ":1", ":2", 1),
		"operation":     strings.Replace(frame, "probe", "start", 1),
		"unknown field": strings.Replace(frame, "}", `,"path":"/tmp"}`, 1),
		"truncated":     strings.TrimSuffix(frame, "\n"),
		"two values":    strings.TrimSpace(frame) + "{}\n",
		"oversize":      strings.Repeat(" ", maxFrame) + frame,
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			var out bytes.Buffer
			if err := run(strings.NewReader(input), &out, dir); err == nil || out.Len() != 0 {
				t.Fatal("unexpected success")
			}
			entries, err := os.ReadDir(dir)
			if err != nil || len(entries) != 0 {
				t.Fatal("unexpected staging change")
			}
		})
	}
}
