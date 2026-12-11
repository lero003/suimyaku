package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"regexp"
	"unicode/utf8"
)

const maxFrame = 4096 // Includes the line feed.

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

func main() {
	if len(os.Args) == 1 && session() == nil {
		return
	}
	if probeCommand(os.Args) {
		return
	}
	os.Exit(1)
}
