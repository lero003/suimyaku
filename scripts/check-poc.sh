#!/bin/sh
set -eu
id=$(uuidgen | tr A-Z a-z)
name=".suimyaku-test-$id"
# Install disposable canaries with regular user permissions for the denial checks.
(umask 077; set -C; echo test > "$HOME/$name")
trap 'rm -f "$HOME/$name"' EXIT
(umask 077; set -C; echo test > "$HOME/Downloads/$name")
trap 'rm -f "$HOME/$name" "$HOME/Downloads/$name"' EXIT
(umask 077; set -C; echo test > "$HOME/Library/Preferences/$name")
trap 'rm -f "$HOME/$name" "$HOME/Downloads/$name" "$HOME/Library/Preferences/$name"' EXIT
"$1" --check-worker "$id"
