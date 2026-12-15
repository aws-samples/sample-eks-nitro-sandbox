#!/bin/bash
# Readiness: the Rex server answers, and sshd accepts connections on 2222.
rex --autostart=false --timeout 3s ls >/dev/null 2>&1 || exit 1
ssh-keyscan -T 3 -p 2222 127.0.0.1 >/dev/null 2>&1
