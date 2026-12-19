#!/bin/sh
# BusTap for Linux launcher
PYTHONPATH=/usr/lib/bustap${PYTHONPATH:+:$PYTHONPATH} exec /usr/bin/python3 -m bustap "$@"
