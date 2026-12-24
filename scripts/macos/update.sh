#!/bin/bash -p
# Replaces the program of an installed PhotonMail and starts its service again.
#
#   scripts/macos/update.sh --plan         shows what it would do; needs no sudo
#   sudo scripts/macos/update.sh           shows it, asks, and does it
#
# --program <path>   the program to install (default: .build/release/photonmail of this checkout)
case $0 in */*) folder=${0%/*} ;; *) folder=. ;; esac
# shellcheck source=service.sh
. "$folder/service.sh" || exit 1
main update "$folder" "$@"; exit
