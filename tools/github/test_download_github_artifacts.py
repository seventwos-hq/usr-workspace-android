#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Tests for the artifact URL origin check."""

import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("download_github_artifacts.py")
WRAPPER_PROPERTIES = (
    Path(__file__).parents[2] / "gradle" / "wrapper" / "gradle-wrapper.properties"
)
MIN_NETWORK_TIMEOUT_MS = 120_000
MIN_RETRIES = 2


def parse_properties(text):
    properties = {}
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith(("#", "!")) and "=" in line:
            key, value = line.split("=", 1)
            properties[key.strip()] = value.strip()
    return properties


def wrapper_policy_errors(properties):
    errors = []
    try:
        timeout = int(properties.get("networkTimeout", "0"))
    except ValueError:
        timeout = 0
    if timeout < MIN_NETWORK_TIMEOUT_MS:
        errors.append("networkTimeout must be at least 120000ms")

    try:
        retries = int(properties.get("retries", "0"))
    except ValueError:
        retries = 0
    if retries < MIN_RETRIES:
        errors.append("retries must be at least 2")
    return errors


class ArtifactUrlOriginTests(unittest.TestCase):
    def run_script(self, url):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "-t", "test-token", "-a", url, "-s"],
            text=True,
            capture_output=True,
            timeout=10,
            check=False,
        )

    def test_rejects_github_web_url_prefix_confusion(self):
        result = self.run_script(
            "https://github.com.evil.example/owner/repo/actions/runs/1/artifacts/2"
        )

        self.assertEqual(result.returncode, 1)
        self.assertIn("Invalid parameter --artifactUrl", result.stdout)
        self.assertNotIn("Getting artifacts data", result.stdout)

    def test_rejects_non_https_github_web_url(self):
        result = self.run_script(
            "http://github.com/owner/repo/actions/runs/1/artifacts/2"
        )

        self.assertEqual(result.returncode, 1)
        self.assertIn("Invalid parameter --artifactUrl", result.stdout)
        self.assertNotIn("Getting artifacts data", result.stdout)


class GradleWrapperDownloadPolicyTests(unittest.TestCase):
    def test_repository_wrapper_has_durable_download_policy(self):
        properties = parse_properties(WRAPPER_PROPERTIES.read_text(encoding="utf-8"))
        self.assertEqual([], wrapper_policy_errors(properties))

    def test_weak_timeout_fails_policy(self):
        errors = wrapper_policy_errors({"networkTimeout": "10000", "retries": "2"})
        self.assertIn("networkTimeout must be at least 120000ms", errors)

    def test_no_retries_fails_policy(self):
        errors = wrapper_policy_errors({"networkTimeout": "120000", "retries": "0"})
        self.assertIn("retries must be at least 2", errors)


if __name__ == "__main__":
    unittest.main()
