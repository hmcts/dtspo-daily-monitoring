import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]


class AdoPipelineMonitorTests(unittest.TestCase):
    def test_backup_check_is_compile_time_opt_in(self):
        pipeline = (REPOSITORY / "azure-pipelines.yaml").read_text()
        template = (REPOSITORY / "jobs/ado-pipeline-checks.yaml").read_text()
        self.assertRegex(
            pipeline,
            r"- name: enable_immutable_postgres_backup\n    type: boolean\n    default: false",
        )
        self.assertIn(
            "enable_immutable_postgres_backup: ${{ parameters.enable_immutable_postgres_backup }}",
            pipeline,
        )
        self.assertRegex(
            template,
            r"- name: enable_immutable_postgres_backup\n    type: boolean\n    default: false",
        )
        guarded = re.search(
            r"      - \$\{\{ if eq\(parameters\.enable_immutable_postgres_backup, true\) \}\}:\n"
            r"(?P<steps>(?:        [^\n]*\n)+)",
            template,
        )
        self.assertIsNotNone(guarded)
        self.assertIn("filePath: scripts/ado-backup-pipeline-monitor.sh", guarded["steps"])
        self.assertEqual(template.count("scripts/ado-backup-pipeline-monitor.sh"), 1)
        self.assertNotIn("definitionId: '833'", pipeline)
        self.assertIn("filePath: scripts/ado-pipeline-monitor.sh", template)

    def run_monitor(self, responses, *, latest_check=True, organization="hmcts-cpp"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "scripts"
            scripts.mkdir()
            for name in ("ado-backup-pipeline-monitor.sh", "common-functions.sh"):
                shutil.copyfile(REPOSITORY / "scripts" / name, scripts / name)

            def executable(name, content):
                path = root / name
                path.write_text(content)
                path.chmod(0o755)

            executable("uname", "#!/bin/sh\necho Linux\n")
            executable("date", "#!/bin/sh\necho 2026-12-17T00:00:00Z\n")
            executable("getopt", f"""#!{sys.executable}
import getopt, shlex, sys
args = sys.argv[sys.argv.index("--") + 1:]
options, rest = getopt.getopt(args, "t:p:n:i:b:a:r:w:h", [
    "adoToken=", "adoProject=", "adoPipelineName=", "adoPipelineDefinitionId=",
    "adoPipelineBranch=", "adoOrganization=", "alertOnFailure=",
    "adoTimeForAmber=", "adoTimeForRed=", "weekdayOnly=", "help"])
result = []
for option, value in options:
    result.append(option)
    if option not in ("-h", "--help"):
        result.append(value)
print(" ".join(shlex.quote(x) for x in result + ["--"] + rest))
""")
            executable("curl", f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
calls = Path(os.environ["CALLS"])
previous = calls.read_text().splitlines() if calls.exists() else []
with calls.open("a") as output:
    output.write(json.dumps(sys.argv[1:]) + "\\n")
response = json.loads(os.environ["RESPONSES"])[len(previous)]
if response == "http-error":
    print("mock HTTP error", file=sys.stderr)
    sys.exit(22)
if isinstance(response, dict) and "builds" in response:
    builds = response["builds"]
    if "statusFilter=completed" in sys.argv:
        builds = [build for build in builds if build["status"] == "completed"]
    response = {{"count": min(len(builds), 1), "value": builds[:1]}}
print(json.dumps(response))
""")
            args = [
                "bash", "scripts/ado-backup-pipeline-monitor.sh",
                "--adoToken", "test-token", "--adoProject", "cpp-apps",
                "--adoPipelineName", "Immutable_PostgreSQL_backup",
                "--adoPipelineDefinitionId", "833", "--adoPipelineBranch", "refs/heads/main",
                "--adoTimeForAmber", "1", "--adoTimeForRed", "3",
            ]
            if organization is not None:
                args += ["--adoOrganization", organization]
            if latest_check:
                args += ["--alertOnFailure", "true"]
            calls_file = root / "calls"
            result = subprocess.run(
                args, cwd=root, capture_output=True, text=True, timeout=10,
                env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                     "CALLS": str(calls_file), "RESPONSES": json.dumps(responses)},
            )
            status_file = root / "ado-pipeline-status.txt"
            status = status_file.read_text() if status_file.exists() else ""
            calls = [json.loads(line) for line in calls_file.read_text().splitlines()] if calls_file.exists() else []
            return result, status, calls

    def test_latest_failure_and_cancellation_override_recent_success(self):
        for outcome in ("failed", "canceled"):
            with self.subTest(outcome=outcome):
                result, status, calls = self.run_monitor([
                    {"count": 1}, {"count": 1},
                    {"count": 1, "value": [{"status": "completed", "result": outcome}]},
                ])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f":red_circle: <https://dev.azure.com/hmcts-cpp/cpp-apps/_build?definitionId=833", status)
                self.assertIn(f"latest completed run was {outcome}", status)
                self.assertIn("ran successfully in the last 1 days", status)
                self.assertIn("statusFilter=completed", calls[2])
                self.assertIn("queryOrder=finishTimeDescending", calls[2])
                self.assertIn("branchName=refs/heads/main", calls[2])
                self.assertIn("https://dev.azure.com/hmcts-cpp/cpp-apps/_apis/build/builds", calls[2])

    def test_in_progress_does_not_replace_latest_completed_result(self):
        result, status, _ = self.run_monitor([
            {"count": 1}, {"count": 1},
            {"builds": [
                {"status": "inProgress"},
                {"status": "completed", "result": "succeeded"},
            ]},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(status.startswith(":green_circle:"))
        self.assertNotIn("failed", status)

    def test_stale_success_and_missing_runs_are_preserved(self):
        for counts, expected in (((0, 1), ":yellow_circle:"), ((0, 0), ":red_circle:")):
            with self.subTest(counts=counts):
                result, status, _ = self.run_monitor([
                    {"count": counts[0]}, {"count": counts[1]},
                    {"count": 0, "value": []},
                ])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(status.startswith(expected))
                self.assertIn("hasn't run successfully", status)

    def test_failed_latest_run_keeps_stale_success_message(self):
        result, status, _ = self.run_monitor([
            {"count": 0}, {"count": 0},
            {"count": 1, "value": [{"status": "completed", "result": "failed"}]},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("latest completed run was failed", status)
        self.assertIn("hasn't run successfully in 3 days", status)

    def test_existing_defaults_keep_old_organization_and_no_latest_check(self):
        result, status, calls = self.run_monitor(
            [{"count": 1}, {"count": 1}], latest_check=False, organization=None,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(status.startswith(":green_circle:"))
        self.assertIn("https://dev.azure.com/hmcts/cpp-apps/", status)
        self.assertEqual(len(calls), 2)

    def test_api_errors_and_invalid_responses_are_reported(self):
        for responses in (
            ["http-error"],
            [{"message": "access denied"}],
            [{"count": 1}, {"count": 1}, {"count": 1, "value": [{"status": "inProgress"}]}],
        ):
            with self.subTest(responses=responses):
                result, status, _ = self.run_monitor(responses)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(":red_circle:", status)
                self.assertIn("could not be checked", status)
                self.assertIn("pipeline check failed", result.stderr)


if __name__ == "__main__":
    unittest.main()
