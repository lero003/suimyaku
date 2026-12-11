//go:build !suimyaku_probe

package main

import (
	"context"
	"net"

	"github.com/anacrolix/torrent/storage"
)

func probeCommand([]string) bool { return false }
func probeSession(context.Context, request, string, string, <-chan request, net.Conn) error {
	return errProtocol
}

const probeBuild = false

func fixtureStorage(job string) (string, storage.ClientImplCloser, error) {
	return "", nil, errProtocol
}
