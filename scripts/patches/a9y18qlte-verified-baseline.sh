#!/bin/bash
# Intentionally no-op: preserve the verified source and its tracked configuration.
# The shared builder requires a device patch script for every OS config.
cd "$KERNEL_DIR" || exit 1
cd ..
