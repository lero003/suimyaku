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

const (
	maxFrame   = 4096 // Includes the line feed.
	maxPlan    = 4 << 20
	maxTorrent = 32 << 20
)

var jobIDPattern = regexp.MustCompile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
var errProtocol = errors.New("invalid request")

type bandwidth struct {
	Down int `json:"down"`
	Up   int `json:"up"`
}

func (b bandwidth) valid() bool {
	const max = 1_000_000 * 1024
	return b.Down >= 0 && b.Down <= max && b.Up >= 0 && b.Up <= max
}

type request struct {
	PeerSession  uint64     `json:"peerSession,omitempty"`
	IncludePeers bool       `json:"includePeers,omitempty"`
	Limits       *bandwidth `json:"limits,omitempty"`
	Version      int        `json:"version"`
	Op           string     `json:"op"`
	JobID        string     `json:"jobID"`
	PlanBytes    int        `json:"planBytes,omitempty"`
	TorrentBytes int        `json:"torrentBytes,omitempty"`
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
	if err != nil || len(line) > maxFrame || !utf8.Valid(line) {
		return req, errProtocol
	}
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&req) != nil || decoder.Decode(new(any)) != io.EOF ||
		req.Version != 1 || !jobIDPattern.MatchString(req.JobID) {
		return req, errProtocol
	}
	if (req.PeerSession != 0 && !req.IncludePeers) || (req.IncludePeers && req.Op != "status") || (req.Limits != nil && (req.Op != "status" || !req.Limits.valid())) {
		return request{}, errProtocol
	}
	if req.Op == "download" || req.Op == "rehash" || req.Op == "seed" {
		if req.PlanBytes < 1 || req.PlanBytes > maxPlan || req.TorrentBytes < 0 ||
			req.TorrentBytes > maxTorrent || (req.Op != "download" && req.TorrentBytes == 0) {
			return request{}, errProtocol
		}
	} else if req.Op == "checkProxy" {
		if req.PlanBytes < 1 || req.PlanBytes > 256 || req.TorrentBytes != 0 {
			return request{}, errProtocol
		}
	} else if req.PlanBytes != 0 || req.TorrentBytes != 0 {
		return request{}, errProtocol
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
