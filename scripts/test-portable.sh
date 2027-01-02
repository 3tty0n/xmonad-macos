#!/bin/bash
source "$(dirname "$0")/common.sh"
need swiftc; need python3
cd "$ROOT"
mkdir -p build/tests
swiftc -swift-version 5 -parse-as-library native/Wire.swift native/Recovery.swift native/Border.swift native/Prompt.swift native/Install.swift tests/WireTests.swift -o build/tests/wire-tests
build/tests/wire-tests
swiftc -typecheck -swift-version 5 -parse-as-library native/*.swift
swiftc -typecheck -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx13.0" native/*.swift
swiftc -frontend -parse -swift-version 5 tests/AXFixture.swift
for script in scripts/*.sh; do bash -n "$script"; done
python3 -m py_compile tests/integration.py
python3 tests/static_checks.py
