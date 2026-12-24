#!/bin/bash -p
# Removes the service and the program. The configuration, passwords, send ledger, audit log and user stay.
#
#   scripts/macos/remove.sh --plan         shows what it would do; needs no sudo
#   sudo scripts/macos/remove.sh           shows it, asks, and does it
#
# --delete-data      removes everything else too
case $0 in */*) folder=${0%/*} ;; *) folder=. ;; esac
# shellcheck source=service.sh
. "$folder/service.sh" || exit 1
main remove "$folder" "$@"; exit
