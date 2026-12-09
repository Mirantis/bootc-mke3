#!/bin/bash
# Test only. It models a stolen token: it prints the worker token of the bootstrap node to the console.
# Never use it outside a test cluster that you delete after the test.
for _ in $(seq 1 900); do [ -s /run/mke3/join-api/token ] && break; sleep 2; done
echo "mke3-leak: TOKEN $(cat /run/mke3/join-api/token)"
