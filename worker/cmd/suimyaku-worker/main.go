package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"

	"os"
	"path/filepath"
	"regexp"
	"unicode/utf8"
)

const maxFrame = 4096 // Includes the line feed.
const probeContents = "suimyaku staging probe\n"

var jobIDPattern = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
var errProtocol = errors.New("invalid request")

type request struct {
	Version int    `json:"version"`
	Op      string `json:"op"`
	JobID   string `json:"jobID"`
}

type response struct {
	Version int    `json:"version"`
	Result  string `json:"result"`
	JobID   string `json:"jobID"`
}

func readRequest(reader *bufio.Reader) (request, error) {
	var req request
	line, err := reader.ReadSlice('\n')
	if err == io.EOF && len(line) == 0 {
		return req, io.EOF
	}
	if err != nil || !utf8.Valid(line) {
		return req, errProtocol
	}
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&req) != nil || decoder.Decode(new(any)) != io.EOF ||
		req.Version != 1 || !jobIDPattern.MatchString(req.JobID) {
		return req, errProtocol
	}
	return req, nil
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

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--stdio-probe" {
		if run(os.Stdin, os.Stdout, ".") == nil {
			return
		}
	} else if len(os.Args) == 1 && session() == nil {
		return
	}
	os.Exit(1)
}
