#!/bin/sh
# Restart the pet in the background. Extra args go to herdr-pet (e.g. --scale 0.8).
cd "$(dirname "$0")"
pkill -f "herdr-pet( --.*)?$" 2>/dev/null
mkdir -p ~/.herdr-pet
nohup ./build/herdr-pet "$@" > /dev/null 2>&1 &   # logs to ~/.herdr-pet/pet.log itself
echo "herdr-pet started (pid $!)"
