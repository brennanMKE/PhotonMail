#!/bin/bash -p
# Installs PhotonMail as a service with a system user of its own, or changes what is different from that.
# docs/INSTALL-MACOS.md explains it.
#
#   scripts/macos/install.sh --plan        shows what it would do; needs no sudo
#   sudo scripts/macos/install.sh          shows it, asks, and does it
#
# --program <path>   the program to install (default: .build/release/photonmail of this checkout)
case $0 in */*) folder=${0%/*} ;; *) folder=. ;; esac
# shellcheck source=service.sh
. "$folder/service.sh" || exit 1
main install "$folder" "$@"; exit
