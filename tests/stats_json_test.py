# SPDX-FileCopyrightText: 2026 Unto Labs
# SPDX-License-Identifier: Apache-2.0
"""Exercise the CLI against empty and populated stats files."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def show(directory, flag):
    return json.loads(subprocess.check_output(
        [sys.argv[1], flag, "--json"], env=dict(os.environ, VCACHE_DIR=directory)))


with tempfile.TemporaryDirectory() as cache:
    empty = show(cache, "--show-stats")
    assert empty["hit_rate_percent"] is None
    assert empty["reasons"] == {}
    assert empty["cache_bytes"] == 0
    assert isinstance(empty["max_bytes"], int)
    assert not any(empty["counters"].values())

    Path(cache, "stats").write_text(
        "2\n1\n9\n3\n4\n5\n6\n7\n8\n2\n1\n"
        "reason\tlink\t3\nreason\tno temp dir\t4\nreason\tcapture failed\t2\n")
    stats = show(cache, "-s")
    assert stats["hit_rate_percent"] == 25
    assert stats["counters"] == {
        "hit_disk": 2, "hit_s3": 1, "miss": 9, "uncacheable": 3,
        "compile_failed": 4, "entries_stored": 5, "store_failed": 6,
        "preprocess_failed": 7, "cache_media_errors": 8, "manifest_hits": 2,
        "pp_hits_recorded": 1, "passthrough": 6,
    }
    assert stats["reasons"] == {"link": 3, "no temp dir": 4, "capture failed": 2}
