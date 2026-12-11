//go:build !suimyaku_probe

package main

import (
	"context"
	"net"
)

func probeCommand([]string) bool { return false }
func probeSession(context.Context, request, string, string, <-chan request, net.Conn) error {
	return errProtocol
}
