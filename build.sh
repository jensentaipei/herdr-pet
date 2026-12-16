#!/bin/sh
# Build herdr-pet into ./build/herdr-pet
set -e
cd "$(dirname "$0")"
mkdir -p build
swiftc -O Sources/*.swift -o build/herdr-pet
echo "built: $(pwd)/build/herdr-pet"
