import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]
DOCKER = shutil.which("docker")
PWSH = os.environ.get("MAGLANE_TEST_PWSH") or shutil.which("pwsh")
# A docker command that records its calls. MOCK_STATE describes the backend's
# environment, the instance IDs in PostgreSQL ("owners") and Redis ("live"; None
# fails the query), "missing" services and "files" inside the backend container.
DOCKER_MOCK = '''
import json, os, sys
args = sys.argv[1:]
with open(os.environ["MOCK_CALLS"], "a") as f:
    f.write(json.dumps(args) + "\\n")
operation = next((a for a in args if a in ("ps", "inspect", "config", "pull", "stop", "run", "up")), "")
if os.environ.get("MOCK_FAILURE") == operation and operation:
    sys.exit(1)
labels = {
    "com.docker.compose.project.config_files": ",".join(json.loads(os.environ["MOCK_FILES"])),
    "com.docker.compose.project": os.environ["MOCK_PROJECT"],
    "com.docker.compose.project.working_dir": os.environ["MOCK_DIRECTORY"],
    "com.docker.compose.oneoff": "False",
}
state = json.loads(os.environ.get("MOCK_STATE", "{}"))
containers = json.loads(os.environ["MOCK_CONTAINERS"]) if "MOCK_CONTAINERS" in os.environ else {"existing-backend-id": labels}
services = [a.rpartition("=")[2] for a in args if a.startswith("label=com.docker.compose.service=")]
output_format = args[args.index("--format") + 1] if operation == "inspect" else ""
if args[0] == "ps" and services in (["postgres"], ["redis"]):
    assert "label=com.docker.compose.project=" + os.environ["MOCK_PROJECT"] in args, args
    if services[0] not in state.get("missing", []):
        print(services[0] + "-id")
elif ".Config.Env" in output_format:
    print("\\n".join(state.get("env", [])))
elif ".State.Status" in output_format:
    print(state.get("status", "running"))
elif args[0] == "exec":
    tool = "live" if "redis-id" in args else "owners"
    assert ("redis-id" if tool == "live" else "postgres-id") in args, args
    if state[tool] is None:
        print("NOAUTH error with a secret")
        sys.exit("command failed")
    print("\\n".join((["ok"] if tool == "live" else []) + state[tool]))
elif args[0] == "cp":
    path = args[2].partition(":")[2]
    if path not in state.get("files", {}):
        sys.exit("Could not find the file")
    contents = state["files"][path].encode()
    if args[3] == "-":
        import io, tarfile
        with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as archive:
            member = tarfile.TarInfo("instance_id")
            member.size = len(contents)
            archive.addfile(member, io.BytesIO(contents))
    else:
        with open(args[3], "wb") as f:
            f.write(contents)
elif operation == "ps" and not os.environ.get("MOCK_NO_BACKEND"):
    # A lookup inferred from the base file misses an overlay's project name.
    if not (args[0] == "compose" and os.environ.get("MOCK_NAMED_PROJECT")):
        print("\\n".join(containers))
elif operation == "inspect":
    labels = containers[args[-1]]
    if "{{json .Config.Labels}}" in output_format:
        print(json.dumps(labels))
    elif output_format.startswith("{{index") and "println" not in output_format:
        print(labels[output_format.split('"')[1]])
        sys.exit()
    else:
        print("\\n".join(labels.get(key, "") for key in (
            "com.docker.compose.project.config_files", "com.docker.compose.project",
            "com.docker.compose.project.working_dir", "com.docker.compose.oneoff")))
    print(os.environ.get("MOCK_BACKEND_NAME", "/maglane_backend"))
elif operation in ("pull", "stop", "run", "up"):
    print("operation succeeded")
'''

# Passes everything but the update's own changes to the real docker command.
INTERCEPTING_DOCKER = '''
import json, os, subprocess, sys
args = sys.argv[1:]
with open(os.environ["MOCK_CALLS"], "a") as f:
    f.write(json.dumps(args) + "\\n")
if any(action in args for action in ("pull", "stop", "run", "up")):
    print("intercepted update mutation")
else:
    if args[0] == "ps":
        args += ["--filter", "label=com.docker.compose.project=" + os.environ["MOCK_PROJECT"]]
    sys.exit(subprocess.run([os.environ["MOCK_REAL_DOCKER"], *args]).returncode)
'''

# The settings every Compose file so far gave the backend container.
BACKEND_ENV = ["MAGLANE_INSTANCE_ID=", "DB_HOST=postgres", "DB_NAME=maglane", "DB_USERNAME=maglane_user",
               "DB_PASSWORD=database-secret", "REDIS_MODE=single", "redisUrl=redis://redis:6379",
               "REDIS_PASSWORD=redis-secret"]


def instance_state(owners=(), live=(), extra=(), **state):
    # Like docker inspect, a later setting replaces an earlier one.
    environment = dict(line.split("=", 1) for line in BACKEND_ENV + list(extra))
    return json.dumps({"env": [f"{key}={value}" for key, value in environment.items()],
                       "owners": None if owners is None else list(owners),
                       "live": None if live is None else list(live)} | state)


DOCKER_INTEGRATION = DOCKER and os.environ.get("MAGLANE_TEST_DOCKER_INTEGRATION") == "1"


class BashUpdateTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.install = self.directory / "install with spaces"
        self.install.mkdir()
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.calls = self.directory / "docker.jsonl"
        self.project = "magpie-existing"
        self.files = [self.install / "docker-compose.yml",
                      self.install / "docker-compose.production.yml"]
        for file in self.files:
            shutil.copyfile(ROOT / file.name, file)
        self.dotenv = 'PROXY_ENCRYPTION_KEY=existing-stable-proxy-key-0123456789012345\nJWT_SECRET=existing-custom-jwt-secret-01234567890123456789\n'
        (self.install / ".env").write_text(self.dotenv)
        self.environment = {k: v for k, v in os.environ.items()
                            if not k.startswith(("MAGLANE_", "MAGPIE_", "COMPOSE_", "MOCK_", "DB_", "REDIS_"))}
        for key in ("JWT_SECRET", "PROXY_ENCRYPTION_KEY"):
            self.environment.pop(key, None)
        self.environment.update({
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "MAGLANE_INSTALL_DIR": str(self.install),
            "MAGLANE_COMPOSE_URL": (ROOT / "docker-compose.yml").as_uri(),
            "MAGLANE_PRODUCTION_COMPOSE_URL": (ROOT / "docker-compose.production.yml").as_uri(),
            "MAGLANE_ENV_EXAMPLE_URL": (ROOT / ".env.example").as_uri(),
            "MOCK_CALLS": str(self.calls),
            "MOCK_FILES": json.dumps([str(f) for f in self.files]),
            "MOCK_PROJECT": self.project,
            "MOCK_DIRECTORY": str(self.install),
        })
        self.executable("docker", DOCKER_MOCK)
        self.executable("curl", '''
import shutil, sys
from urllib.parse import urlparse, unquote
args = sys.argv[1:]
url = next(a for a in args if a.startswith("file://"))
shutil.copyfile(unquote(urlparse(url).path), args[args.index("-o") + 1])
''')

    def executable(self, name, contents):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + contents)
        path.chmod(0o755)

    def run_update(self, local=False, script=None, **overrides):
        return subprocess.run(["bash", str(script or ROOT / "scripts/update.sh")]
                              + (["--local-config"] if local else []),
                              cwd=self.directory, env=self.environment | overrides,
                              capture_output=True, text=True, timeout=20)

    def mutations(self):
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        return [call for call in calls if any(action in call for action in ("pull", "stop", "run", "up"))]

    def config_flags(self, files):
        identity = ["-p", self.project, "--project-directory", str(self.install)] if files else []
        return identity + [item for file in files for item in ("-f", str(file))]

    def assert_update(self, result, files):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        expected_flags = self.config_flags(files)
        actions = [["pull"], ["stop", "backend"],
                   ["run", "--rm", "backend", "--migrate-only"], ["up", "-d"]]
        actual = self.mutations()
        self.assertEqual(len(actual), len(actions), actual)
        for command, action in zip(actual, actions):
            self.assertEqual(command[:1 + len(expected_flags) + len(action)],
                             ["compose"] + expected_flags + action)
        self.assertEqual((self.install / ".env").read_text(), self.dotenv)

    def assert_policy(self, files, production, **overrides):
        if not DOCKER:
            return
        result = subprocess.run([DOCKER, "compose"]
                                + self.config_flags(files)
                                + ["config", "--format", "json"], cwd=self.install,
                                env=self.environment | overrides, text=True,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        configuration = json.loads(result.stdout)
        if files:
            self.assertEqual(configuration["name"], self.project)
        backend = configuration["services"]["backend"]
        self.assertEqual(backend["environment"]["MAGLANE_ENV"], "production" if production else "development")
        self.assertEqual(backend["environment"]["ALLOW_INSECURE_REGISTRATION_DEFAULTS"], "false" if production else "true")
        if production:
            self.assertEqual(backend["environment"]["DISABLE_PUBLIC_REGISTRATION"], "true")
            self.assertEqual(backend["environment"]["STRICT_SECRET_VALIDATION"], "true")
            self.assertIn("-production", backend["command"])

    def test_overlay_only_production_and_custom_file_order_survive_update(self):
        custom = self.install / "custom settings.yml"
        custom.write_text('services:\n  backend:\n    environment:\n      LOG_LEVEL: warn\n')
        files = self.files + [custom]
        result = self.run_update(MOCK_FILES=json.dumps([str(f) for f in files]))
        self.assert_update(result, files)
        self.assert_policy(files, production=True)
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        self.assertIn(["ps", "-a", "-q", "--filter", "label=com.docker.compose.service=backend"], calls)

    def test_named_project_survives_overlay_refresh(self):
        self.project = "maglane-production"
        self.files[1].write_text("name: maglane-production\n" + self.files[1].read_text())
        result = self.run_update(MOCK_PROJECT=self.project, MOCK_NAMED_PROJECT="1")
        self.assert_update(result, self.files)
        # Downloaded configuration no longer declares the original project name.
        self.assertNotIn("name: maglane-production", self.files[1].read_text())
        self.assert_policy(self.files, production=True)

    def candidate_labels(self, project=None, directory=None, files=None, oneoff="False"):
        return {
            "com.docker.compose.project": project or self.project,
            "com.docker.compose.project.config_files": ",".join(str(f) for f in (files or self.files)),
            "com.docker.compose.project.working_dir": str(directory or self.install),
            "com.docker.compose.oneoff": oneoff,
        }

    def test_unrelated_projects_and_one_off_containers_are_ignored(self):
        other = self.directory / "other installation"
        other.mkdir()
        containers = {
            "unrelated": self.candidate_labels(project="unrelated", directory=other,
                                               files=[other / "docker-compose.yml"]),
            "migration": self.candidate_labels(project="old-migration", oneoff="True"),
            "selected": self.candidate_labels(),
        }
        self.assert_update(self.run_update(MOCK_CONTAINERS=json.dumps(containers)), self.files)

    def test_ambiguous_projects_abort_before_mutations(self):
        containers = {"one": self.candidate_labels(),
                      "two": self.candidate_labels(project="another-project")}
        result = self.run_update(MOCK_CONTAINERS=json.dumps(containers))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.mutations(), [])

    @unittest.skipUnless(DOCKER_INTEGRATION, "MAGLANE_TEST_DOCKER_INTEGRATION=1 enables disposable Docker fixtures")
    def test_real_docker_discovers_project_named_only_in_overlay(self):
        # Create only, never start. All update mutations below are intercepted.
        self.project = "maglane-update-" + self.directory.name.lower()
        self.files[0].write_text('services:\n  backend:\n    image: alpine:3.23\n    command: [sleep, "3600"]\n')
        self.files[1].write_text("name: " + self.project + "\n" + self.files[1].read_text())
        args = [DOCKER, "compose"] + [item for file in self.files for item in ("-f", str(file))]
        self.assertNotIn("COMPOSE_PROJECT_NAME", self.environment)
        created = subprocess.run(args + ["create", "backend"], cwd=self.install,
                                 env=self.environment, capture_output=True, text=True, timeout=30)
        self.assertEqual(created.returncode, 0, created.stdout + created.stderr)
        self.addCleanup(subprocess.run, [DOCKER, "network", "rm", self.project + "_default"], capture_output=True)
        cid = subprocess.run(args + ["ps", "-a", "-q", "backend"], cwd=self.install,
                             env=self.environment, capture_output=True, text=True, timeout=15)
        self.assertEqual(cid.returncode, 0, cid.stderr)
        self.addCleanup(subprocess.run, [DOCKER, "rm", "-f", cid.stdout.strip()], capture_output=True)
        self.environment["MOCK_REAL_DOCKER"] = DOCKER
        self.environment["MOCK_PROJECT"] = self.project
        self.executable("docker", INTERCEPTING_DOCKER)
        self.assert_update(self.run_update(), self.files)
        self.assertNotIn("name: " + self.project, self.files[1].read_text())
        self.assert_policy(self.files, production=True)

    def test_local_update_does_not_enable_production_overlay(self):
        files = self.files[:1]
        self.assert_update(self.run_update(MOCK_FILES=json.dumps([str(f) for f in files])), files)
        self.assert_policy(files, production=False)

    def test_missing_or_unreadable_selection_aborts_before_mutations(self):
        for overrides in [{"MOCK_FILES": "[]"}, {"MOCK_FILES": '["/missing/production.yml"]'},
                          {"MOCK_PROJECT": ""},
                          {"MOCK_FAILURE": "inspect"}, {"MOCK_FAILURE": "ps"},
                          {"MOCK_FAILURE": "config"}]:
            with self.subTest(overrides=overrides):
                self.calls.unlink(missing_ok=True)
                result = self.run_update(**overrides)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(self.mutations(), [])
                self.assertEqual((self.install / ".env").read_text(), self.dotenv)

    def test_without_container_compose_file_setting_is_honored(self):
        selection = os.pathsep.join(str(f) for f in self.files)
        for dotenv in (False, True):
            with self.subTest(dotenv=dotenv):
                self.calls.unlink(missing_ok=True)
                if dotenv:
                    self.dotenv += "COMPOSE_FILE=" + selection + "\n"
                    (self.install / ".env").write_text(self.dotenv)
                overrides = {} if dotenv else {"COMPOSE_FILE": selection}
                self.assert_update(self.run_update(MOCK_NO_BACKEND="1", **overrides), [])
                self.assert_policy([], production=True, **overrides)

    def test_local_configuration_path_preserves_overlay_and_custom_files(self):
        # Used by the checkout updaters after git pull, with no configuration downloads.
        (self.install / "docker-compose.yml.bak").unlink(missing_ok=True)
        self.assert_update(self.run_update(local=True, MAGLANE_COMPOSE_URL="file:///must-not-download"), self.files)
        self.assertFalse((self.install / "docker-compose.yml.bak").exists())

    def test_find_maglane_before_magpie_then_fall_back_to_magpie(self):
        legacy = self.directory / "magpie"
        current = self.directory / "maglane"
        for directory in (legacy, current):
            directory.mkdir()
            (directory / ".env").write_text(self.dotenv)
        overrides = {"MAGLANE_INSTALL_DIR": "", "MOCK_NO_BACKEND": "1"}
        first = self.run_update(**overrides)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertTrue((current / "docker-compose.yml").is_file())
        self.assertFalse((legacy / "docker-compose.yml").exists())
        self.assertEqual((current / ".env").read_text(), self.dotenv)

        shutil.rmtree(current)
        second = self.run_update(**overrides)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertTrue((legacy / "docker-compose.yml").is_file())
        self.assertEqual((legacy / ".env").read_text(), self.dotenv + "DB_NAME=magpie\nDB_USERNAME=magpie_user\n")

    def test_update_prefers_new_install_dir_override_and_accepts_legacy(self):
        legacy_override = self.directory / "missing install"
        both = self.run_update(MAGPIE_INSTALL_DIR=str(legacy_override))
        self.assert_update(both, self.files)
        self.calls.unlink()
        fallback = self.run_update(MAGLANE_INSTALL_DIR="", MAGPIE_INSTALL_DIR=str(self.install))
        self.assert_update(fallback, self.files)

    def test_legacy_backend_pins_only_missing_database_defaults_and_is_idempotent(self):
        original = "\ufeffexport DB_USERNAME = 'custom_user'\n" + self.dotenv + "# DB_NAME=commented"
        (self.install / ".env").write_text(original)
        result = self.run_update(MOCK_BACKEND_NAME="/magpie_backend")
        self.dotenv = original + "\nDB_NAME=magpie\n"
        self.assert_update(result, self.files)
        self.assertIn("Added DB_NAME=magpie", result.stdout)
        self.assertNotIn("Added DB_USERNAME", result.stdout)
        self.calls.unlink()

        retry = self.run_update(MOCK_BACKEND_NAME="/magpie_backend")
        self.assert_update(retry, self.files)
        self.assertNotIn("Added DB_", retry.stdout)

    def test_legacy_base_pins_missing_user_and_sentinel_master_without_a_container(self):
        self.files[0].write_text(self.files[0].read_text().replace("maglane_backend", "magpie_backend"))
        self.dotenv += 'DB_NAME=custom_database\nREDIS_MODE = "sentinel" # monitored Redis\n'
        (self.install / ".env").write_text(self.dotenv)
        result = self.run_update(MOCK_NO_BACKEND="1")
        self.dotenv += "DB_USERNAME=magpie_user\nREDIS_MASTER_NAME=magpie-master\n"
        self.assert_update(result, [])
        self.assertIn("Added REDIS_MASTER_NAME=magpie-master", result.stdout)
        self.assert_policy(self.files, production=True)

    def test_sentinel_master_is_preserved_when_present_and_only_pinned_in_sentinel_mode(self):
        for mode, extras in [("sentinel", "REDIS_MASTER_NAME='custom-master'\n"), ("single", "")]:
            with self.subTest(mode=mode):
                self.calls.unlink(missing_ok=True)
                self.dotenv = ("PROXY_ENCRYPTION_KEY=existing-stable-proxy-key-0123456789012345\n"
                               "DB_USERNAME=custom_user\nDB_NAME=custom_database\n"
                               f"REDIS_MODE=sentinel\nREDIS_MODE='{mode}'\n{extras}")
                (self.install / ".env").write_text(self.dotenv)
                self.assert_update(self.run_update(MOCK_BACKEND_NAME="/magpie_backend"), self.files)

    def test_legacy_image_pins_warn_and_stay_in_dotenv(self):
        self.dotenv += ('MAGPIE_BACKEND_IMAGE="kuuchen/magpie-backend" # pinned\n'
                        'export MAGPIE_FRONTEND_IMAGE = \'kuuchen/magpie-frontend\'\n')
        (self.install / ".env").write_text(self.dotenv)
        result = self.run_update()
        self.assert_update(result, self.files)
        for component in ("backend", "frontend"):
            self.assertIn(f"MAGLANE_{component.upper()}_IMAGE=maglane/{component}", result.stdout + result.stderr)

        self.calls.unlink()
        self.dotenv += "MAGLANE_BACKEND_IMAGE=maglane/backend\n"
        (self.install / ".env").write_text(self.dotenv)
        switched = self.run_update(MAGLANE_FRONTEND_IMAGE="maglane/frontend")
        self.assert_update(switched, self.files)
        self.assertNotIn("To switch images", switched.stdout + switched.stderr)

    def test_failed_migration_leaves_backend_stopped_and_retry_keeps_selection(self):
        failed = self.run_update(MOCK_FAILURE="run")
        self.assertNotEqual(failed.returncode, 0, failed.stdout + failed.stderr)
        expected_flags = self.config_flags(self.files)
        mutations = self.mutations()
        self.assertEqual(len(mutations), 3, mutations)
        self.assertEqual(mutations[-1], ["compose"] + expected_flags + ["run", "--rm", "backend", "--migrate-only"])
        self.calls.unlink()
        self.assert_update(self.run_update(), self.files)

    def docker_calls(self, action):
        return [call for call in map(json.loads, self.calls.read_text().splitlines()) if call[0] == action]

    def assert_pinned(self, instance_id, owners, live, reason, dotenv=None, **options):
        """One update that must save instance_id, then a second one that must leave it alone."""
        overrides = {key: options.pop(key) for key in list(options) if key.isupper()}
        local = options.pop("local", False)
        original = self.dotenv if dotenv is None else dotenv
        (self.install / ".env").write_text(original, newline="")
        self.calls.unlink(missing_ok=True)
        result = self.run_update(local=local, MOCK_STATE=instance_state(owners, live, **options), **overrides)
        kept = original if original.endswith("\n") else original + "\n"
        self.dotenv = kept + f'MAGLANE_INSTANCE_ID="{instance_id}"\n'
        self.assert_update(result, self.files)
        self.assertIn(f"Added MAGLANE_INSTANCE_ID={instance_id} to .env: {reason}.", result.stdout)
        self.assertNotIn("secret", result.stdout + result.stderr)
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        self.assertLess(max(i for i, call in enumerate(calls) if call[0] == "exec"),
                        min(i for i, call in enumerate(calls) if "pull" in call))

        self.calls.unlink()
        retry = self.run_update(local=local, MOCK_STATE=instance_state(owners, live, **options), **overrides)
        self.assert_update(retry, self.files)
        self.assertEqual(self.docker_calls("exec"), [])
        self.assertNotIn("instance", (retry.stdout + retry.stderr).lower())
        return result

    def assert_not_pinned(self, state, *messages, **overrides):
        self.calls.unlink(missing_ok=True)
        result = self.run_update(MOCK_STATE=state, **overrides)
        self.assert_update(result, self.files)
        output = result.stdout + result.stderr
        self.assertNotIn("secret", output)
        for message in messages:
            self.assertIn(message, output)
        if messages:
            self.assertIn("MAGLANE_INSTANCE_ID=<ID>", output)
        else:
            self.assertNotIn("instance ID", output)
        return output

    def test_running_backend_id_is_pinned_before_the_backend_is_replaced(self):
        original = "\ufeff" + self.dotenv + "MAGLANE_INSTANCE_ID=\n# no newline at the end"
        result = self.assert_pinned("live-id", ["live-id"], ["live-id"],
                                    "the running backend uses it for its rotating proxies", dotenv=original,
                                    MAGLANE_INSTANCE_ID="")
        self.assertNotIn("other instance IDs", result.stdout + result.stderr)
        if DOCKER:
            config = subprocess.run([DOCKER, "compose", *self.config_flags(self.files), "config", "--format", "json"],
                                    cwd=self.install, env=self.environment, capture_output=True, text=True, timeout=20)
            self.assertEqual(config.returncode, 0, config.stderr)
            environment = json.loads(config.stdout)["services"]["backend"]["environment"]
            self.assertEqual(environment["MAGLANE_INSTANCE_ID"], "live-id")

    def test_pinning_the_running_id_warns_about_other_owners(self):
        result = self.assert_pinned("live-id", ["old-a", "live-id", "old-b"], ["live-id"],
                                    "the running backend uses it for its rotating proxies")
        output = result.stdout + result.stderr
        self.assertIn("other instance IDs also own rotating proxies", output)
        for other in ("old-a", "old-b"):
            self.assertIn("    " + other, output)

    def test_single_owner_is_pinned_when_no_running_backend_owns_rotators(self):
        reason = "it is the only ID that owns rotating proxies"
        original = self.dotenv
        for name, options in {
            "broken by an earlier update": {"live": ["new-id"]},
            "no heartbeat": {"live": []},
            "retry after a failed migration": {"live": [], "status": "exited"},
            "checkout updater": {"live": [], "local": True},
            "ID file that does not exist": {"live": [], "extra": ["MAGLANE_INSTANCE_ID_FILE=/app/data/instance_id"]},
            "empty ID file": {"live": [], "extra": ["MAGLANE_INSTANCE_ID_FILE=/app/data/instance_id"],
                              "files": {"/app/data/instance_id": "\n"}},
            "new ID file from a Compose file refreshed without this script": {
                "live": ["file-id"], "extra": ["MAGLANE_INSTANCE_ID_FILE=/app/data/instance_id"],
                "files": {"/app/data/instance_id": "file-id\n"}},
        }.items():
            with self.subTest(name):
                self.assert_pinned("Proxy Node 1", ["Proxy Node 1"], reason=reason, dotenv=original, **options)

    def test_failed_migration_keeps_the_pinned_id_for_the_retry(self):
        failed = self.run_update(MOCK_FAILURE="run", MOCK_STATE=instance_state(["live-id"], ["live-id"]))
        self.assertNotEqual(failed.returncode, 0)
        self.dotenv += 'MAGLANE_INSTANCE_ID="live-id"\n'
        self.calls.unlink()
        self.assert_update(self.run_update(MOCK_STATE=instance_state(["live-id"], [], status="exited")), self.files)

    def test_database_settings_come_from_the_existing_backend(self):
        state = instance_state(["id"], ["id"], extra=["DB_NAME=magpie", "DB_USERNAME=magpie_user"])
        self.assertEqual(self.run_update(MOCK_STATE=state).returncode, 0)
        psql = self.docker_calls("exec")[0]
        self.assertEqual(psql[psql.index("-U") + 1], "magpie_user")
        self.assertEqual(psql[psql.index("-d") + 1], "magpie")

    def test_no_rotators_pin_nothing(self):
        self.assert_not_pinned(instance_state([], ["live-id"]))

    def test_ambiguous_ids_are_never_guessed(self):
        for state, message, ids in [
            (instance_state(["one"], ["one", "two"]), "several backends are running", ["one", "two"]),
            (instance_state(["one", "two"], ["new"]), "several IDs own rotating proxies", ["one", "two", "new"]),
            (instance_state(["one", "two"], []), "several IDs own rotating proxies", ["one", "two"]),
            # A heartbeat cannot belong to this backend while it is stopped.
            (instance_state(["other"], ["other"], status="exited"), "this backend is not running", ["other"]),
        ]:
            with self.subTest(message=message, ids=ids):
                self.assert_not_pinned(state, message, *("    " + i for i in ids))

    def test_configured_ids_are_left_alone(self):
        candidates = {"owners": ["owner"], "live": ["owner"]}
        original = self.dotenv
        id_file = "/app/data/custom_id"
        for name in ("MAGLANE_INSTANCE_ID", "MAGPIE_INSTANCE_ID"):
            files = {id_file: "file-id\n"}
            for dotenv, state, overrides in [
                (f"{name}='set'\n", instance_state(**candidates), {}),
                ("", instance_state(**candidates), {name: "set"}),
                ("", instance_state(**candidates, extra=[f"{name}=set"]), {}),
                (f"{name}_FILE={id_file}\n", instance_state(**candidates, files=files), {}),
                ("", instance_state(**candidates, files=files), {f"{name}_FILE": id_file}),
                ("", instance_state(**candidates, files=files, extra=[f"{name}_FILE={id_file}"]), {}),
            ]:
                with self.subTest(name=name, dotenv=dotenv, state=state, overrides=overrides):
                    self.dotenv = original + dotenv
                    (self.install / ".env").write_text(self.dotenv)
                    self.assert_not_pinned(state, **overrides)
                    if not files.keys() & json.loads(state).get("files", {}).keys():
                        self.assertEqual(self.docker_calls("exec"), [])

    def test_id_file_is_kept_unless_it_stranded_all_rotators(self):
        id_file = {"extra": ["MAGLANE_INSTANCE_ID_FILE=/app/data/instance_id"],
                   "files": {"/app/data/instance_id": "file-id\n"}}
        for name, state in {
            "owns rotators": instance_state(["file-id", "old"], ["file-id"], **id_file),
            "owns rotators while stopped": instance_state(["file-id"], [], status="exited", **id_file),
            "no rotators": instance_state([], ["file-id"], **id_file),
            "another backend owns them": instance_state(["old", "other"], ["file-id", "other"], **id_file),
            "PostgreSQL cannot be read": instance_state(None, ["file-id"], **id_file),
            "PostgreSQL is stopped": instance_state(["other"], ["file-id"], missing=["postgres"], **id_file),
            "Redis cannot be read": instance_state(["other"], None, **id_file),
            "Redis is stopped": instance_state(["other"], [], missing=["redis"], **id_file),
        }.items():
            with self.subTest(name):
                self.assert_not_pinned(state)
        self.assert_not_pinned(instance_state(["one", "two"], ["file-id"], **id_file),
                               "several IDs own rotating proxies", "    one", "    two", "    file-id")
        self.assert_not_pinned(instance_state(["one"], ["file-id", "other"], **id_file),
                               "several backends are running", "    one", "    other")

    def test_detection_problems_warn_and_continue(self):
        one = {"owners": ["one"], "live": ["one"]}
        for message, state in [
            ("does not use this project's PostgreSQL", json.dumps({"env": []})),
            ("does not use this project's PostgreSQL", instance_state(**one, extra=["DB_HOST=db.example.com"])),
            ("PostgreSQL container is not running", instance_state(**one, missing=["postgres"])),
            ("in PostgreSQL could not be read", instance_state(None, ["one"])),
            ("does not use this project's Redis", instance_state(**one, extra=["REDIS_MODE=sentinel"])),
            ("does not use this project's Redis", instance_state(**one, extra=["redisUrl=redis://:secret@cache:6379"])),
            ("does not use this project's Redis", instance_state(**one, extra=["REDIS_URL=redis://redis:6379/3"])),
            ("Redis container is not running", instance_state(**one, missing=["redis"])),
            ("in Redis could not be read", instance_state(["one"], None)),
        ]:
            with self.subTest(message=message, state=state):
                self.assert_not_pinned(state, message)
        self.assert_not_pinned_without_backend()

    def assert_not_pinned_without_backend(self):
        self.calls.unlink()
        result = self.run_update(MOCK_NO_BACKEND="1")
        self.assert_update(result, [])
        self.assertIn("no backend container exists", result.stdout + result.stderr)

    def test_unsafe_ids_are_not_written(self):
        for unsafe in ("a$HOME", 'a"b', "a'b", "a\\b", "a`b", "a#b", "a?b", "n\u00f6de", " a", "a ", "a" * 192):
            with self.subTest(unsafe):
                self.assert_not_pinned(instance_state([unsafe], [unsafe]), "not safe to write", unsafe)

    @unittest.skipIf(getattr(os, "geteuid", lambda: 1)() == 0, "root ignores file permissions")
    def test_read_only_dotenv_does_not_stop_the_update(self):
        (self.install / ".env").chmod(0o400)
        result = self.run_update(MOCK_STATE=instance_state(["one"], ["one"]))
        self.assert_update(result, self.files)
        self.assertIn("Add MAGLANE_INSTANCE_ID=one there", result.stdout + result.stderr)

    @unittest.skipUnless(DOCKER_INTEGRATION, "MAGLANE_TEST_DOCKER_INTEGRATION=1 enables disposable Docker fixtures")
    def test_real_postgres_and_redis_answer_the_detection(self):
        self.project = "maglane-instance-" + self.directory.name.lower().replace("_", "-")
        self.files[0].write_text('''services:
  backend:
    image: alpine:3.23
    init: true
    command: [sh, -c, "echo file-id > /instance_id; exec sleep 600"]
    environment: [DB_HOST=postgres, DB_NAME=renamed db, DB_USERNAME=renamed-user, "redisUrl=redis://redis:6379",
                  "FIXTURE=${FIXTURE_ENV:-}", "MAGLANE_INSTANCE_ID_FILE=${FIXTURE_FILE:-/missing}"]
  postgres:
    image: postgres:17-alpine
    environment: [POSTGRES_DB=renamed db, POSTGRES_USER=renamed-user, POSTGRES_PASSWORD=database-secret]
    healthcheck: {test: [CMD, pg_isready, -h, 127.0.0.1, -U, renamed-user], interval: 1s, retries: 60}
  redis:
    image: redis:7-alpine
    environment: ["REDIS_PASSWORD=a redis * secret"]
    command: [sh, -c, 'exec redis-server --requirepass "$$REDIS_PASSWORD"']
''')
        self.files = self.files[:1]
        compose = [DOCKER, "compose", *self.config_flags(self.files)]

        def real(*command, **environment):
            result = subprocess.run(command, cwd=self.install, env=self.environment | environment,
                                    capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result.stdout

        self.addCleanup(subprocess.run, compose + ["down", "-v", "-t", "1"], cwd=self.install, env=self.environment,
                        capture_output=True)
        real(*compose, "up", "-d", "--wait")

        def sql(statement):
            real(*compose, "exec", "-T", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-U", "renamed-user",
                 "-d", "renamed db", "-c", statement)

        def heartbeat(key, instance_id, seconds):
            real(*compose, "exec", "-T", "-e", "REDISCLI_AUTH=a redis * secret", "redis", "redis-cli", "-e", "ZADD",
                 key, str(int((time.time() + seconds) * 1000)), instance_id)

        self.environment["MOCK_REAL_DOCKER"] = DOCKER
        self.environment["MOCK_PROJECT"] = self.project
        self.executable("docker", INTERCEPTING_DOCKER)
        original = self.dotenv

        def update(*messages, pinned=None):
            self.dotenv = original + (f'MAGLANE_INSTANCE_ID="{pinned}"\n' if pinned else "")
            (self.install / ".env").write_text(original)
            self.calls.unlink(missing_ok=True)
            result = self.run_update(local=True)
            self.assert_update(result, self.files)
            for message in messages:
                self.assertIn(message, result.stdout + result.stderr)
            self.assertNotIn("secret", result.stdout + result.stderr)
            return result.stdout + result.stderr

        update("in PostgreSQL could not be read")
        sql("CREATE TABLE rotating_proxies (id int)")
        update("in PostgreSQL could not be read")
        sql("ALTER TABLE rotating_proxies ADD COLUMN instance_id varchar(191)")
        sql("INSERT INTO rotating_proxies VALUES (1, NULL), (2, '')")
        self.assertNotIn("instance ID", update())
        sql("INSERT INTO rotating_proxies VALUES (3, 'old id'), (4, 'old id')")
        heartbeat("maglane:instances:active", "expired", -1)
        update("the only ID", pinned="old id")
        heartbeat("magpie:instances:active", "live", 600)
        update("the only ID", pinned="old id")
        sql("INSERT INTO rotating_proxies VALUES (5, 'live')")
        heartbeat("maglane:instances:active", "live", 600)
        update("the running backend uses it", "    old id", pinned="live")
        sql("DELETE FROM rotating_proxies WHERE instance_id = 'old id'")
        heartbeat("maglane:instances:active", "second", 600)
        update("several backends are running", "    live", "    second")
        real(*compose, "exec", "-T", "-e", "REDISCLI_AUTH=a redis * secret", "redis", "redis-cli", "-e", "DEL",
             "maglane:instances:active", "magpie:instances:active")
        sql(r"UPDATE rotating_proxies SET instance_id = E'two\nlines' WHERE instance_id = 'live'")
        update("not safe to write", "    two?lines")
        # An existing ID file is read even from a stopped container.
        sql("UPDATE rotating_proxies SET instance_id = 'file-id' WHERE instance_id <> ''")
        real(*compose, "up", "-d", "backend", FIXTURE_FILE="/instance_id")
        real(*compose, "stop", "-t", "1", "backend")
        self.assertNotIn("instance ID", update())

    def test_git_checkout_helper_uses_same_selection(self):
        scripts = self.install / "scripts"
        scripts.mkdir()
        for name in ("update-stack.sh", "update.sh"):
            shutil.copyfile(ROOT / "scripts" / name, scripts / name)
        self.executable("git", "import sys\nsys.exit(0)\n")
        self.assert_update(self.run_update(script=scripts / "update-stack.sh"), self.files)

        self.calls.unlink()
        result = self.run_update(script=scripts / "update-stack.sh", MOCK_STATE=instance_state(["one"], ["one"]))
        self.dotenv += 'MAGLANE_INSTANCE_ID="one"\n'
        self.assert_update(result, self.files)


@unittest.skipUnless(PWSH, "pwsh is required to execute PowerShell updater regressions")
class PowerShellUpdateTests(BashUpdateTests):
    def run_update(self, local=False, script=None, **overrides):
        if script is not None:
            self.skipTest("the Windows CMD checkout wrapper requires Windows")
        driver = self.directory / "driver.ps1"
        driver.write_text('''
function Invoke-WebRequest {
  param([uri]$Uri, [string]$OutFile, [switch]$UseBasicParsing)
  Copy-Item -LiteralPath $Uri.LocalPath -Destination $OutFile -Force
}
& $env:MAGLANE_TEST_SCRIPT ''' + ("-LocalConfig" if local else "") + "\n")
        return subprocess.run([PWSH, "-NoLogo", "-NoProfile", "-File", str(driver)],
                              cwd=self.directory,
                              env=self.environment | {"MAGLANE_TEST_SCRIPT": str(ROOT / "scripts/update.ps1")} | overrides,
                              capture_output=True, text=True, timeout=20)


if __name__ == "__main__":
    unittest.main()
