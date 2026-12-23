#!/usr/bin/env python3
"""Run the actual timing and anchoring contracts. Hosted XCTest owns the full tracker."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
services = root / 'Sources/Fluid/Services'
with tempfile.TemporaryDirectory(prefix='pichi-correction-timing-') as tmp:
    binary = Path(tmp) / 'checks'
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-D', 'DICTIONARY_TIMING_STANDALONE',
                    services / 'DictionaryCorrectionEditPolicy.swift',
                    services / 'AutomaticDictionaryCorrectionDetector.swift',
                    services / 'AutomaticDictionaryCorrectionTracker+Pichi.swift',
                    root / 'Tests/Standalone/DictionaryCorrectionTimingTests.swift', '-o', binary], check=True)
    subprocess.run([binary], check=True)
