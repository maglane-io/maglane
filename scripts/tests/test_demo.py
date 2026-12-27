"""Checks for the local demo (docker-compose.demo.yml and install --demo).

The Compose and installer tests run anywhere. The Docker smoke test starts the
real demo; enable it with MAGLANE_TEST_DOCKER_INTEGRATION=1. It needs the
loopback ports 5150 and 21000 and refuses to run while another maglane-demo
project exists.
"""

import contextlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[2]
DOCKER = shutil.which("docker")
PWSH = os.environ.get("MAGLANE_TEST_PWSH") or shutil.which("pwsh")
DOCKER_INTEGRATION = DOCKER and os.environ.get("MAGLANE_TEST_DOCKER_INTEGRATION") == "1"
DEMO_SERVICES = ("demo-upstream-a", "demo-upstream-b", "demo-target", "demo-seed")
DEMO_PROJECT = "maglane-demo"
DEMO_ARGS = ["--env-file", ".env", "-p", DEMO_PROJECT, "-f", "docker-compose.yml", "-f", "docker-compose.demo.yml"]
# Exported Compose and instance ID settings of another installation. Demo commands must ignore them.
CONFLICTING_COMPOSE = {
    "COMPOSE_PROJECT_NAME": "maglane-production",
    "COMPOSE_FILE": "/srv/maglane/docker-compose.yml",
    "COMPOSE_ENV_FILES": "/srv/maglane/.env",
    "COMPOSE_PROFILES": "seed",
    "MAGLANE_INSTANCE_ID": "production-node",
    "MAGPIE_INSTANCE_ID_FILE": "/srv/maglane/instance_id",
}
# Exported database settings of another installation. The demo must not use them.
CONFLICTING_DB = {
    "DB_USERNAME": "production-db-user",
    "DB_PASSWORD": "production-db-password",
    "DB_NAME": "production-db-name",
}
# The demo database settings the installer writes to the demo .env.
DEMO_DB = {
    "MAGLANE_DEMO_DB_USERNAME": "maglane_demo_test",
    "MAGLANE_DEMO_DB_PASSWORD": "demo-test-password",
    "MAGLANE_DEMO_DB_NAME": "maglane",
}
# Exported secrets of another installation. The demo must not use them.
CONFLICTING_SECRETS = {
    "PROXY_ENCRYPTION_KEY": "production-proxy-encryption-key-0123456789abcdef",
    "JWT_SECRET": "production-jwt-secret-0123456789abcdef0123456789",
}
# The demo secrets the installer writes to the demo .env.
DEMO_SECRETS = {
    "MAGLANE_DEMO_PROXY_ENCRYPTION_KEY": "d" * 64,
    "MAGLANE_DEMO_JWT_SECRET": "e" * 64,
}


def assert_demo_database(test, services, username, password, name):
    """Both the backend and PostgreSQL use the given demo database settings."""
    backend = services["backend"]["environment"]
    postgres = services["postgres"]["environment"]
    test.assertEqual((backend["DB_USERNAME"], backend["DB_PASSWORD"], backend["DB_NAME"]), (username, password, name))
    test.assertEqual((postgres["POSTGRES_USER"], postgres["POSTGRES_PASSWORD"], postgres["POSTGRES_DB"]),
                     (username, password, name))


def assert_demo_secrets(test, services, key, jwt_secret):
    """The backend and the seed use the given demo key and JWT secret."""
    backend = services["backend"]["environment"]
    test.assertEqual((backend["PROXY_ENCRYPTION_KEY"], backend["JWT_SECRET"]), (key, jwt_secret))
    test.assertEqual(services["demo-seed"]["environment"]["DEMO_SECRET"], key)


def clean_environment():
    environment = {name: value for name, value in os.environ.items()
                   if not name.startswith(("MAGLANE_", "MAGPIE_", "COMPOSE_", "DB_", "REDIS_", "MOCK_", "SMTP_", "MAIL_"))
                   and name not in ("JWT_SECRET", "PROXY_ENCRYPTION_KEY", "PUBLIC_APP_URL",
                                    "ALLOW_PRIVATE_NETWORK_EGRESS")}
    return environment


ANSI_ESCAPE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def flat_output(result):
    """stdout and stderr with PowerShell's colors and error line wrapping undone."""
    text = ANSI_ESCAPE.sub("", result.stdout + result.stderr).replace("|", " ")
    return " ".join(text.split())


def compose_config(*files, project=None, env_file=None, cwd=None, extra_env=None):
    command = [DOCKER, "compose"]
    if env_file:
        command += ["--env-file", str(env_file)]
    if project:
        command += ["-p", project]
    for file in files:
        command += ["-f", str(file)]
    command += ["--profile", "seed", "config", "--format", "json"]
    result = subprocess.run(command, cwd=cwd or ROOT, env=clean_environment() | (extra_env or {}),
                            capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return json.loads(result.stdout)


def published(configuration):
    ports = []
    for name, service in configuration["services"].items():
        for port in service.get("ports") or []:
            ports.append((name, port.get("host_ip", ""), str(port.get("published")), port.get("protocol", "tcp")))
    return ports


def host_ports(configuration):
    result = set()
    for _, _, value, protocol in published(configuration):
        start, _, end = value.partition("-")
        for port in range(int(start), int(end or start) + 1):
            result.add((port, protocol))
    return result


@unittest.skipUnless(DOCKER, "Docker Compose is required to render the demo configuration")
class DemoComposeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.demo = compose_config(ROOT / "docker-compose.yml", ROOT / "docker-compose.demo.yml",
                                  env_file=ROOT / ".env.example", extra_env=DEMO_SECRETS)
        cls.normal = compose_config(ROOT / "docker-compose.yml", project="maglane",
                                    env_file=ROOT / ".env.example")

    def test_demo_publishes_only_three_loopback_tcp_ports(self):
        self.assertEqual(self.demo["name"], DEMO_PROJECT)
        self.assertEqual(sorted(published(self.demo)), [
            ("backend", "127.0.0.1", "21000", "tcp"),
            ("frontend", "127.0.0.1", "5150", "tcp"),
        ])

    def test_demo_does_not_collide_with_a_normal_install(self):
        self.assertNotEqual(self.demo["name"], self.normal["name"])
        self.assertFalse(host_ports(self.demo) & host_ports(self.normal))
        demo_names = {service.get("container_name") for service in self.demo["services"].values()} - {None}
        normal_names = {service.get("container_name") for service in self.normal["services"].values()} - {None}
        self.assertFalse(demo_names & normal_names)
        for name in demo_names:
            self.assertTrue(name.startswith("maglane_demo_"), name)
        for volume in self.demo.get("volumes", {}).values():
            self.assertTrue(volume["name"].startswith(DEMO_PROJECT + "_"), volume)

    def test_explicit_demo_arguments_beat_exported_compose_variables(self):
        # The installer's flags against another installation's exported settings.
        with tempfile.TemporaryDirectory() as folder:
            shutil.copyfile(ROOT / "docker-compose.yml", Path(folder) / "docker-compose.yml")
            shutil.copyfile(ROOT / "docker-compose.demo.yml", Path(folder) / "docker-compose.demo.yml")
            demo_lines = [name + "=" + value for name, value in DEMO_SECRETS.items()]
            (Path(folder) / ".env").write_text((ROOT / ".env.example").read_text() + "\n".join(demo_lines) + "\n")
            configuration = compose_config("docker-compose.yml", "docker-compose.demo.yml", project=DEMO_PROJECT,
                                           env_file=".env", cwd=folder,
                                           extra_env=CONFLICTING_COMPOSE | {"COMPOSE_FILE": "docker-compose.yml"})
        self.assertEqual(configuration["name"], DEMO_PROJECT)
        self.assertEqual(sorted(published(configuration)), sorted(published(self.demo)))
        for volume in configuration.get("volumes", {}).values():
            self.assertTrue(volume["name"].startswith(DEMO_PROJECT + "_"), volume)

    def test_demo_uses_its_own_services_despite_exported_settings(self):
        # Another installation's queue, database, mail and egress settings,
        # exported in the shell (installer and clone users) and written to the
        # env file (clones).
        conflicting = {
            "REDIS_URL": "rediss://:production-secret@redis.prod.example:6380/0",
            "REDIS_MODE": "sentinel",
            "REDIS_MASTER_NAME": "production-master",
            "REDIS_SENTINEL_ADDRS": "sentinel-1.prod.example:26379,sentinel-2.prod.example:26379",
            "REDIS_PASSWORD": "production-redis-password",
            "REDIS_SENTINEL_PASSWORD": "production-sentinel-password",
            "DB_HOST": "db.prod.example",
            "DB_PORT": "6543",
            "DB_SSLMODE": "verify-full",
            "MAIL_FROM_ADDRESS": "alerts@mail.prod.example",
            "MAIL_FROM_NAME": "production-sender",
            "PUBLIC_APP_URL": "https://maglane.prod.example",
            "SMTP_HOST": "smtp.prod.example",
            "SMTP_PORT": "465",
            "SMTP_USERNAME": "production-smtp-user",
            "SMTP_PASSWORD": "production-smtp-password",
            "ALLOW_PRIVATE_NETWORK_EGRESS": "true",
        } | CONFLICTING_DB | CONFLICTING_SECRETS
        expected_backend = {
            "REDIS_URL": "redis://redis:6379",
            "redisUrl": "redis://redis:6379",
            "REDIS_MODE": "single",
            "REDIS_MASTER_NAME": "",
            "REDIS_SENTINEL_ADDRS": "",
            "REDIS_PASSWORD": "",
            "REDIS_SENTINEL_PASSWORD": "",
            "DB_HOST": "postgres",
            "DB_PORT": "5432",
            "DB_SSLMODE": "disable",
            # Empty mail settings turn email delivery off in the backend.
            "MAIL_FROM_ADDRESS": "",
            "MAIL_FROM_NAME": "",
            "PUBLIC_APP_URL": "",
            "SMTP_HOST": "",
            "SMTP_PORT": "",
            "SMTP_USERNAME": "",
            "SMTP_PASSWORD": "",
            "ALLOW_PRIVATE_NETWORK_EGRESS": "false",
        }
        # Without the overlay the same settings reach the backend, so the
        # assertions below test the overlay and not the environment.
        normal = compose_config(ROOT / "docker-compose.yml", project="maglane", env_file=ROOT / ".env.example",
                                extra_env=conflicting)["services"]["backend"]["environment"]
        self.assertEqual(normal["redisUrl"], conflicting["REDIS_URL"])
        self.assertEqual(normal["REDIS_MODE"], "sentinel")
        self.assertEqual(normal["REDIS_SENTINEL_ADDRS"], conflicting["REDIS_SENTINEL_ADDRS"])
        self.assertEqual(normal["SMTP_HOST"], conflicting["SMTP_HOST"])
        self.assertEqual(normal["SMTP_PASSWORD"], conflicting["SMTP_PASSWORD"])
        self.assertEqual(normal["ALLOW_PRIVATE_NETWORK_EGRESS"], "true")
        self.assertEqual(normal["DB_PASSWORD"], conflicting["DB_PASSWORD"])
        self.assertEqual(normal["PROXY_ENCRYPTION_KEY"], conflicting["PROXY_ENCRYPTION_KEY"])
        self.assertEqual(normal["JWT_SECRET"], conflicting["JWT_SECRET"])

        with tempfile.TemporaryDirectory() as folder:
            shutil.copyfile(ROOT / "docker-compose.yml", Path(folder) / "docker-compose.yml")
            shutil.copyfile(ROOT / "docker-compose.demo.yml", Path(folder) / "docker-compose.demo.yml")
            demo_lines = (ROOT / ".env.example").read_text().splitlines()
            demo_lines += [name + "=" + value for name, value in (DEMO_DB | DEMO_SECRETS).items()]
            env_lines = demo_lines + [name + "=" + value for name, value in conflicting.items()]
            (Path(folder) / ".env").write_text("\n".join(env_lines) + "\n")
            (Path(folder) / ".env.plain").write_text("\n".join(demo_lines) + "\n")
            renders = {
                "exported": compose_config("docker-compose.yml", "docker-compose.demo.yml", project=DEMO_PROJECT,
                                           env_file=".env.plain", cwd=folder, extra_env=conflicting),
                "env file": compose_config("docker-compose.yml", "docker-compose.demo.yml", project=DEMO_PROJECT,
                                           env_file=".env", cwd=folder),
            }
        for source, configuration in renders.items():
            with self.subTest(source=source):
                services = configuration["services"]
                backend = services["backend"]["environment"]
                for name, value in expected_backend.items():
                    self.assertEqual(backend.get(name), value, name)
                self.assertEqual(services["redis"]["environment"]["REDIS_PASSWORD"], "")
                assert_demo_database(self, services, DEMO_DB["MAGLANE_DEMO_DB_USERNAME"],
                                     DEMO_DB["MAGLANE_DEMO_DB_PASSWORD"], DEMO_DB["MAGLANE_DEMO_DB_NAME"])
                assert_demo_secrets(self, services, DEMO_SECRETS["MAGLANE_DEMO_PROXY_ENCRYPTION_KEY"],
                                    DEMO_SECRETS["MAGLANE_DEMO_JWT_SECRET"])
                rendered = json.dumps(configuration)
                self.assertNotIn("prod.example", rendered)
                self.assertNotIn("production-", rendered)

    def test_clone_env_file_ignores_exported_settings(self):
        # A clone's .env.demo holds only the key, under both names; the demo
        # then uses the base file's default database credentials and an empty
        # JWT secret, never the exported values.
        with tempfile.TemporaryDirectory() as folder:
            key = "0" * 64
            (Path(folder) / ".env.demo").write_text(f"PROXY_ENCRYPTION_KEY={key}\n"
                                                     f"MAGLANE_DEMO_PROXY_ENCRYPTION_KEY={key}\n")
            configuration = compose_config(ROOT / "docker-compose.yml", ROOT / "docker-compose.demo.yml",
                                           project=DEMO_PROJECT, env_file=Path(folder) / ".env.demo",
                                           extra_env=CONFLICTING_DB | CONFLICTING_SECRETS)
        assert_demo_database(self, configuration["services"], "maglane_user", "ChangeMeToAStrongDbPassword", "maglane")
        assert_demo_secrets(self, configuration["services"], key, "")

    def test_demo_key_never_comes_from_the_shell(self):
        # An older .env.demo with only PROXY_ENCRYPTION_KEY stops with a clear
        # message, even while another installation's key is exported.
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / ".env.demo").write_text("PROXY_ENCRYPTION_KEY=" + "0" * 64 + "\n")
            with self.assertRaisesRegex(AssertionError, "Set MAGLANE_DEMO_PROXY_ENCRYPTION_KEY in the demo .env"):
                compose_config(ROOT / "docker-compose.yml", ROOT / "docker-compose.demo.yml", project=DEMO_PROJECT,
                               env_file=Path(folder) / ".env.demo", extra_env=CONFLICTING_SECRETS)

    def test_private_egress_and_fixtures_stay_off(self):
        backend = self.demo["services"]["backend"]["environment"]
        self.assertEqual(backend["ALLOW_PRIVATE_NETWORK_EGRESS"], "false")
        self.assertEqual(backend["DEVELOPMENT_FIXTURES"], "false")
        self.assertEqual(self.normal["services"]["backend"]["environment"]["ALLOW_PRIVATE_NETWORK_EGRESS"], "false")
        for file in ("docker-compose.yml", ".env.example", "docker-compose.demo.yml"):
            self.assertNotRegex((ROOT / file).read_text(), r"(?m)^[^#]*ALLOW_PRIVATE_NETWORK_EGRESS\s*[=:]\s*\"?true")

    def test_demo_images_are_pinned_by_digest(self):
        for name in DEMO_SERVICES:
            self.assertRegex(self.demo["services"][name]["image"], r"^[^@]+:[^@]+@sha256:[0-9a-f]{64}$", name)

    def test_seed_runs_only_on_request(self):
        self.assertEqual(self.demo["services"]["demo-seed"].get("profiles"), ["seed"])
        # Compose interpolates inline config content; the scripts must not use "$".
        scripts = (ROOT / "docker-compose.demo.yml").read_text().split("\nconfigs:\n", 1)[1]
        self.assertNotIn("$", scripts)


def load_seed():
    """Runs the seed script from docker-compose.demo.yml as a module without starting it."""
    text = (ROOT / "docker-compose.demo.yml").read_text()
    block = text.split("\n  demo_seed:\n    content: |\n", 1)[1]
    lines = []
    for line in block.splitlines():
        if line and not line.startswith("      "):
            break
        lines.append(line[6:])
    namespace = {"__name__": "demo_seed"}
    exec(compile("\n".join(lines), "demo_seed", "exec"), namespace)
    return namespace


class FakeClock:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class FakeDemoAPI:
    """Just enough of the Maglane API for the seed's check steps."""

    PUBLIC_JUDGES = [{"url": "https://pool.proxyspace.pro/judge.php", "regex": "default"},
                     {"url": "http://azenv.net", "regex": "default"}]

    def __init__(self, seed):
        self.judges = []
        self.listener_polls = 0
        self.requeued = []
        self.bulk_requeues = 0
        self.requeue_status = 200
        # Called on every listener poll with the poll number; returns the alive count.
        self.alive = lambda poll: 0
        self.target = seed["TARGET"]

    def __call__(self, method, path, token=None, body=None, raw=None, content_type=None):
        if (method, path) == ("GET", "/workspace/settings"):
            return 200, {"judges": [dict(judge) for judge in self.judges]}
        if (method, path) == ("POST", "/workspace/settings"):
            self.judges = [dict(judge) for judge in body["judges"]]
            return 200, {}
        if (method, path) == ("PUT", "/workspace/cadence"):
            return 200, {}
        if method == "GET" and path.startswith("/getProxyPage/"):
            return 200, {"proxies": [{"id": 3, "ip": "198.51.100.7", "port": 3128},
                                     {"id": 7, "ip": "demo-upstream-a", "port": 8080},
                                     {"id": 9, "ip": "demo-upstream-b", "port": 8080}]}
        if (method, path) == ("POST", "/global/proxies/requeue"):
            self.bulk_requeues += 1
            return 200, {}
        match = re.fullmatch(r"/global/proxies/(\d+)/requeue", path)
        if method == "POST" and match:
            self.requeued.append(int(match.group(1)))
            return self.requeue_status, {}
        if (method, path) == ("GET", "/rotatingProxies"):
            self.listener_polls += 1
            return 200, {"rotating_proxies": [{"id": 1, "alive_proxy_count": self.alive(self.listener_polls)}]}
        raise AssertionError("unexpected request " + method + " " + path)


class DemoSeedTests(unittest.TestCase):
    def setUp(self):
        self.seed = load_seed()
        self.api = FakeDemoAPI(self.seed)
        self.clock = FakeClock()
        self.seed["call"] = self.api
        self.seed["time"] = self.clock
        self.output = io.StringIO()
        self.enterContext(contextlib.redirect_stdout(self.output))

    def prepare(self):
        self.seed["configure_checks"]("token")
        ids = self.seed["import_upstreams"]("token")
        self.seed["check_upstreams_now"]("token", ids)
        return ids

    def test_seed_checks_only_the_demo_upstreams(self):
        ids = self.prepare()
        self.assertEqual(ids, [7, 9])
        self.api.alive = lambda poll: 2 if poll >= 3 else 0
        self.seed["wait_for_healthy_upstreams"]("token", 1, ids)
        self.assertEqual(self.api.requeued, [7, 9])
        self.assertEqual(self.api.bulk_requeues, 0)
        self.assertEqual(self.api.judges, [{"url": self.api.target, "regex": "default"}])

    def test_seed_restores_the_demo_judge_before_reporting_success(self):
        ids = self.prepare()

        def alive(poll):
            # An older backend adds the public judges after the first save and
            # the upstreams pass a check against them.
            if poll == 1:
                self.api.judges += FakeDemoAPI.PUBLIC_JUDGES
            return 2

        self.api.alive = alive
        self.seed["wait_for_healthy_upstreams"]("token", 1, ids)
        self.assertEqual(self.api.judges, [{"url": self.api.target, "regex": "default"}])
        self.assertEqual(self.api.requeued, [7, 9, 7, 9])
        self.assertGreaterEqual(self.api.listener_polls, 2)
        self.assertIn("restricting the judges to the demo target again", self.output.getvalue())

    def test_seed_restores_a_changed_judge_regex(self):
        ids = self.prepare()
        self.api.judges = [{"url": self.api.target, "regex": "something else"}]
        self.api.alive = lambda poll: 2
        self.seed["wait_for_healthy_upstreams"]("token", 1, ids)
        self.assertEqual(self.api.judges, [{"url": self.api.target, "regex": "default"}])

    def test_seed_requeues_every_30_seconds_until_the_deadline(self):
        ids = self.prepare()
        with self.assertRaisesRegex(self.seed["SeedError"], "within 300 seconds"):
            self.seed["wait_for_healthy_upstreams"]("token", 1, ids)
        rounds = len(self.api.requeued) // 2
        self.assertEqual(self.api.requeued, [7, 9] * rounds)
        self.assertGreaterEqual(rounds, 9)
        self.assertLessEqual(rounds, 11)
        self.assertEqual(self.api.bulk_requeues, 0)

    def test_seed_stops_when_a_check_cannot_be_queued(self):
        self.seed["configure_checks"]("token")
        ids = self.seed["import_upstreams"]("token")
        self.api.requeue_status = 503
        with self.assertRaisesRegex(self.seed["SeedError"], "Queueing a check of proxy 7 failed with HTTP 503"):
            self.seed["check_upstreams_now"]("token", ids)

    def test_seed_replaces_only_a_listener_whose_instance_is_gone(self):
        listener = {"id": 1, "name": "Demo listener", "auth_required": True, "auth_username": "demo",
                    "instance_id": "old", "listen_port": 21000}
        state = {"listener_username": "demo", "listener_password": "password"}
        # The API lists only running instances with a free port, so the demo's
        # own instance is missing while its listener uses the single port.
        for instances, expected in [([], ["GET"]), ([{"id": "new", "free_ports": 1}], ["GET", "DELETE", "POST"])]:
            calls = []

            def call(method, path, token=None, body=None):
                if path == "/rotatingProxies/instances":
                    return 200, {"instances": instances}
                calls.append(method)
                if method == "GET":
                    return 200, {"rotating_proxies": [listener]}
                return (204, None) if method == "DELETE" else (201, body | {"id": 2})

            self.seed["call"] = call
            result = self.seed["ensure_listener"]("token", state)
            self.assertEqual(calls, expected)
            self.assertEqual(result["instance_id"], "new" if instances else "old")

    def test_seed_never_requeues_every_proxy(self):
        self.assertNotIn('"/global/proxies/requeue"', (ROOT / "docker-compose.demo.yml").read_text())


class DemoInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.calls = self.directory / "docker.jsonl"
        self.executable("docker", '''
import json, os, sys
args = sys.argv[1:]
compose_env = {k: v for k, v in os.environ.items() if k.startswith(("COMPOSE_", "MAGLANE_INSTANCE_ID", "MAGPIE_INSTANCE_ID"))}
with open(os.environ["MOCK_CALLS"], "a") as handle:
    handle.write(json.dumps({"args": args, "env": compose_env, "cwd": os.getcwd()}) + "\\n")
if args[:3] == ["compose", "version", "--short"]:
    print(os.environ.get("MOCK_COMPOSE_VERSION", "2.30.0"))
elif args[:1] == ["compose"] and "run" in args and "demo-seed" in args:
    print("Maglane demo is ready.")
''')
        self.executable("curl", '''
import shutil, sys
from urllib.parse import urlparse, unquote
args = sys.argv[1:]
url = next(a for a in args if a.startswith("file://"))
shutil.copyfile(unquote(urlparse(url).path), args[args.index("-o") + 1])
''')
        self.environment = clean_environment() | {
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "MOCK_CALLS": str(self.calls),
            "MAGLANE_COMPOSE_URL": (ROOT / "docker-compose.yml").as_uri(),
            "MAGLANE_DEMO_COMPOSE_URL": (ROOT / "docker-compose.demo.yml").as_uri(),
            "MAGLANE_PRODUCTION_COMPOSE_URL": (ROOT / "docker-compose.production.yml").as_uri(),
            "MAGLANE_ENV_EXAMPLE_URL": (ROOT / ".env.example").as_uri(),
        }
        self.install_dir = self.directory / "maglane-demo"

    def executable(self, name, contents):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + contents)
        path.chmod(0o755)

    def run_bash(self, *args, **overrides):
        return subprocess.run(["bash", str(ROOT / "scripts/install.sh"), *args], cwd=self.directory,
                              env=self.environment | overrides, capture_output=True, text=True, timeout=30)

    def run_powershell(self, **overrides):
        driver = self.directory / "demo-driver.ps1"
        driver.write_text('''
function Invoke-WebRequest {
  param([uri]$Uri, [string]$OutFile, [switch]$UseBasicParsing)
  Copy-Item -LiteralPath $Uri.LocalPath -Destination $OutFile -Force
}
& $env:MAGLANE_TEST_INSTALL_SCRIPT -Demo
Write-Host "COMPOSE_PROJECT_NAME after install: [$env:COMPOSE_PROJECT_NAME]"
''')
        environment = self.environment | {"MAGLANE_TEST_INSTALL_SCRIPT": str(ROOT / "scripts/install.ps1")} | overrides
        return subprocess.run([PWSH, "-NoProfile", "-File", str(driver)], cwd=self.directory,
                              env=environment, capture_output=True, text=True, timeout=60)

    def raw_compose_calls(self):
        if not self.calls.exists():
            return []
        calls = [json.loads(line) for line in self.calls.read_text().splitlines()]
        return [call for call in calls if call["args"][:1] == ["compose"]
                and call["args"][1:2] != ["version"]]

    def compose_calls(self):
        """Demo Compose calls without the explicit demo arguments every call must carry."""
        result = []
        for call in self.raw_compose_calls():
            args = call["args"][1:]
            self.assertEqual(args[:len(DEMO_ARGS)], DEMO_ARGS, args)
            self.assertEqual(call["env"], {}, "Compose saw inherited COMPOSE_* or instance ID variables")
            self.assertEqual(Path(call["cwd"]).resolve(), self.install_dir.resolve())
            result.append(args[len(DEMO_ARGS):])
        return result

    def make_checkout_like_folder(self):
        """A normal checkout: configured .env and docker-compose.demo.yml, but no installer marker."""
        self.install_dir.mkdir()
        files = {
            ".env": "PROXY_ENCRYPTION_KEY=production-key-never-touch\n",
            "docker-compose.yml": "services: {}\n",
            "docker-compose.demo.yml": "name: maglane-demo\n",
            "keep.txt": "user data",
        }
        for name, text in files.items():
            (self.install_dir / name).write_text(text)
        return files

    def assert_folder_untouched(self, files):
        self.assertEqual({path.name: path.read_text() for path in self.install_dir.iterdir()}, files)
        self.assertEqual(self.compose_calls(), [])

    def assert_demo_install(self, result, separator=":"):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Maglane demo is ready.", result.stdout)
        self.assertTrue((self.install_dir / "docker-compose.demo.yml").is_file())
        self.assertFalse((self.install_dir / "docker-compose.production.yml").exists())
        contents = (self.install_dir / ".env").read_text()
        self.assertIn("COMPOSE_PROJECT_NAME=maglane-demo\n", contents)
        self.assertIn(f"COMPOSE_FILE=docker-compose.yml{separator}docker-compose.demo.yml\n", contents)
        key = re.search(r"(?m)^PROXY_ENCRYPTION_KEY=([0-9a-f]{64})$", contents)
        self.assertIsNotNone(key, contents)
        self.assertRegex(contents, rf"(?m)^MAGLANE_DEMO_PROXY_ENCRYPTION_KEY={key.group(1)}$")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_JWT_SECRET=[0-9a-f]{64}$")
        self.assertNotRegex(contents, r"(?m)^JWT_SECRET=")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_DB_USERNAME=maglane_demo_[0-9a-f]{8}$")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_DB_PASSWORD=[0-9a-f]{40}$")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_DB_NAME=maglane$")
        self.assertNotRegex(contents, r"(?m)^DB_(USERNAME|PASSWORD|NAME)=")
        self.assertNotIn("ALLOW_PRIVATE_NETWORK_EGRESS", contents)
        self.assertRegex((self.install_dir / ".maglane-demo").read_text(), r"(?m)^version=1$")
        return contents

    def test_bash_demo_creates_separate_folder_and_reruns_idempotently(self):
        result = self.run_bash("--demo")
        contents = self.assert_demo_install(result)
        self.assertEqual((self.install_dir / ".env").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"], ["run", "--rm", "demo-seed"]])

        self.calls.unlink()
        result = self.run_bash("--demo")
        self.assert_demo_install(result)
        self.assertEqual((self.install_dir / ".env").read_text(), contents)
        self.assertIn("reusing its settings", result.stdout)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"],
                                                ["up", "-d", "--no-deps", "--force-recreate", "demo-target"],
                                                ["run", "--rm", "demo-seed"]])

    def make_legacy_demo_folder(self):
        """A demo folder written before the demo-only names.

        DB_PASSWORD appears twice; Compose uses the last one, so the migration must too.
        """
        self.install_dir.mkdir()
        legacy = ("COMPOSE_PROJECT_NAME=maglane-demo\n"
                  "COMPOSE_FILE=docker-compose.yml:docker-compose.demo.yml\n"
                  "DB_PASSWORD=stale-first-password\n"
                  "PROXY_ENCRYPTION_KEY=" + "a" * 64 + "\n"
                  "JWT_SECRET=" + "b" * 64 + "\n"
                  "DB_USERNAME=maglane_demo_0123abcd\n"
                  "DB_PASSWORD=" + "c" * 40)  # no trailing newline on purpose
        (self.install_dir / ".env").write_text(legacy)
        (self.install_dir / ".maglane-demo").write_text("version=1\n")
        return legacy

    def assert_legacy_demo_migrated(self, result, legacy):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("reusing its settings", flat_output(result))
        contents = (self.install_dir / ".env").read_text()
        self.assertTrue(contents.startswith(legacy + "\n"), contents)
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_DB_USERNAME=maglane_demo_0123abcd$")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_DB_PASSWORD=c{40}$")
        self.assertNotIn("MAGLANE_DEMO_DB_PASSWORD=stale-first-password", contents)
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_PROXY_ENCRYPTION_KEY=a{64}$")
        self.assertRegex(contents, r"(?m)^MAGLANE_DEMO_JWT_SECRET=b{64}$")
        # The old folder never set DB_NAME, so the overlay's default applies.
        self.assertNotIn("MAGLANE_DEMO_DB_NAME", contents)
        if DOCKER:  # Rendering needs the real Compose; the file checks above do not.
            with tempfile.TemporaryDirectory() as folder:
                (Path(folder) / ".env").write_text(contents)
                configuration = compose_config(ROOT / "docker-compose.yml", ROOT / "docker-compose.demo.yml",
                                               project=DEMO_PROJECT, env_file=Path(folder) / ".env",
                                               extra_env=CONFLICTING_DB | CONFLICTING_SECRETS)
            assert_demo_database(self, configuration["services"], "maglane_demo_0123abcd", "c" * 40, "maglane")
            assert_demo_secrets(self, configuration["services"], "a" * 64, "b" * 64)
        return contents

    def test_bash_demo_migrates_legacy_database_names(self):
        legacy = self.make_legacy_demo_folder()
        migrated = self.assert_legacy_demo_migrated(self.run_bash("--demo", **CONFLICTING_DB, **CONFLICTING_SECRETS),
                                                    legacy)
        # A second run leaves the migrated file alone.
        self.assertEqual(self.run_bash("--demo").returncode, 0)
        self.assertEqual((self.install_dir / ".env").read_text(), migrated)

    def test_bash_demo_force_removes_only_the_demo_project(self):
        self.assert_demo_install(self.run_bash("--demo"))
        first = (self.install_dir / ".env").read_text()
        self.calls.unlink()
        result = self.run_bash("--demo", MAGLANE_FORCE="1")
        self.assertNotEqual(self.assert_demo_install(result), first)
        self.assertEqual(self.compose_calls()[0], ["down", "-v", "--remove-orphans"])

    def test_bash_demo_ignores_exported_compose_variables_of_another_install(self):
        result = self.run_bash("--demo", **CONFLICTING_COMPOSE)
        self.assert_demo_install(result)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"], ["run", "--rm", "demo-seed"]])
        self.calls.unlink()
        result = self.run_bash("--demo", MAGLANE_FORCE="1", **CONFLICTING_COMPOSE)
        self.assert_demo_install(result)
        self.assertEqual(self.compose_calls()[0], ["down", "-v", "--remove-orphans"])
        self.assertNotIn("maglane-production", json.dumps(self.raw_compose_calls()))

    def test_bash_demo_survives_exported_compose_url(self):
        # The COMPOSE_* scrub must not unset the installer's own URL variables.
        result = self.run_bash("--demo", COMPOSE_URL="https://example.invalid/docker-compose.yml")
        self.assert_demo_install(result)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"], ["run", "--rm", "demo-seed"]])
        self.assertNotIn("example.invalid", flat_output(result))
        self.assertEqual((self.install_dir / "docker-compose.yml").read_text(), (ROOT / "docker-compose.yml").read_text())

    def test_bash_demo_refuses_checkout_like_folder_even_with_force(self):
        files = self.make_checkout_like_folder()
        for overrides in ({}, {"MAGLANE_FORCE": "1"}):
            result = self.run_bash("--demo", **overrides)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("was not created by the Maglane demo installer", result.stderr)
            self.assert_folder_untouched(files)

    def test_bash_demo_refuses_marker_whose_env_names_another_project(self):
        files = self.make_checkout_like_folder()
        files[".maglane-demo"] = "version=1\n"
        files[".env"] = "COMPOSE_PROJECT_NAME=maglane-production\n"
        for name in (".maglane-demo", ".env"):
            (self.install_dir / name).write_text(files[name])
        for overrides in ({}, {"MAGLANE_FORCE": "1"}):
            result = self.run_bash("--demo", **overrides)
            self.assertNotEqual(result.returncode, 0)
            self.assert_folder_untouched(files)

    def test_bash_demo_requires_compose_2_24_4(self):
        for version in ("2.24.3", "v2.23.9", "2.24", "1.29.2", "unknown"):
            target = self.directory / ("old-" + version)
            result = self.run_bash("--demo", MOCK_COMPOSE_VERSION=version, MAGLANE_DEMO_INSTALL_DIR=str(target))
            self.assertNotEqual(result.returncode, 0, version)
            self.assertIn("Docker Compose 2.24.4 or newer", result.stderr)
            self.assertFalse(target.exists(), version)
        for version in ("2.24.4", "v2.24.4", "2.24.6-desktop.1", "2.30.0", "5.8.1"):
            self.install_dir = self.directory / ("new-" + version)
            result = self.run_bash("--demo", MOCK_COMPOSE_VERSION=version, MAGLANE_DEMO_INSTALL_DIR=str(self.install_dir))
            self.assert_demo_install(result)

    def test_bash_demo_refuses_foreign_folder_and_unknown_flags(self):
        self.install_dir.mkdir()
        (self.install_dir / "keep.txt").write_text("user data")
        result = self.run_bash("--demo")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("was not created by the Maglane demo installer", result.stderr)
        self.assertEqual((self.install_dir / "keep.txt").read_text(), "user data")

        result = self.run_bash("--demi")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unknown option", result.stderr)

    def test_bash_normal_install_is_unchanged_by_demo_support(self):
        result = self.run_bash(PROXY_ENCRYPTION_KEY="existing-proxy-key-must-never-change-0123456789")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.install_dir.exists())
        contents = (self.directory / "maglane" / ".env").read_text()
        self.assertNotIn("COMPOSE_PROJECT_NAME", contents)
        self.assertFalse((self.directory / "maglane" / "docker-compose.demo.yml").exists())

    @unittest.skipUnless(PWSH, "pwsh is required to exercise the PowerShell installer")
    def test_powershell_demo_creates_separate_folder_and_reruns_idempotently(self):
        result = self.run_powershell()
        contents = self.assert_demo_install(result, separator=os.pathsep)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"], ["run", "--rm", "demo-seed"]])
        self.calls.unlink()
        result = self.run_powershell()
        self.assert_demo_install(result, separator=os.pathsep)
        self.assertEqual((self.install_dir / ".env").read_text(), contents)
        self.assertEqual(self.compose_calls()[2], ["up", "-d", "--no-deps", "--force-recreate", "demo-target"])

    @unittest.skipUnless(PWSH, "pwsh is required to exercise the PowerShell installer")
    def test_powershell_demo_ignores_exported_compose_variables_and_restores_them(self):
        result = self.run_powershell(**CONFLICTING_COMPOSE)
        self.assert_demo_install(result, separator=os.pathsep)
        self.assertEqual(self.compose_calls(), [["pull"], ["up", "-d"], ["run", "--rm", "demo-seed"]])
        self.assertIn("COMPOSE_PROJECT_NAME after install: [maglane-production]", result.stdout)
        self.calls.unlink()
        result = self.run_powershell(MAGLANE_FORCE="1", **CONFLICTING_COMPOSE)
        self.assert_demo_install(result, separator=os.pathsep)
        self.assertEqual(self.compose_calls()[0], ["down", "-v", "--remove-orphans"])
        self.assertNotIn("maglane-production", json.dumps(self.raw_compose_calls()))

    @unittest.skipUnless(PWSH, "pwsh is required to exercise the PowerShell installer")
    def test_powershell_demo_refuses_folders_it_did_not_create(self):
        files = self.make_checkout_like_folder()
        for overrides in ({}, {"MAGLANE_FORCE": "1"}):
            result = self.run_powershell(**overrides)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("was not created by the Maglane demo installer", flat_output(result))
            self.assert_folder_untouched(files)
        files[".maglane-demo"] = "version=1\n"
        files[".env"] = "COMPOSE_PROJECT_NAME=maglane-production\n"
        for name in (".maglane-demo", ".env"):
            (self.install_dir / name).write_text(files[name])
        result = self.run_powershell(MAGLANE_FORCE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assert_folder_untouched(files)

    @unittest.skipUnless(PWSH, "pwsh is required to exercise the PowerShell installer")
    def test_powershell_demo_migrates_legacy_database_names(self):
        legacy = self.make_legacy_demo_folder()
        migrated = self.assert_legacy_demo_migrated(self.run_powershell(**CONFLICTING_DB, **CONFLICTING_SECRETS),
                                                    legacy)
        self.assertEqual(self.run_powershell().returncode, 0)
        self.assertEqual((self.install_dir / ".env").read_text(), migrated)

    @unittest.skipUnless(PWSH, "pwsh is required to exercise the PowerShell installer")
    def test_powershell_demo_requires_compose_2_24_4(self):
        for version in ("2.24.3", "v2.20.0", "1.29.2"):
            target = self.directory / ("old-" + version)
            result = self.run_powershell(MOCK_COMPOSE_VERSION=version, MAGLANE_DEMO_INSTALL_DIR=str(target))
            self.assertNotEqual(result.returncode, 0, version)
            self.assertIn("Docker Compose 2.24.4 or newer", flat_output(result))
            self.assertFalse(target.exists(), version)
        for version in ("2.24.4", "2.24.6-desktop.1", "5.8.1"):
            self.install_dir = self.directory / ("new-" + version)
            result = self.run_powershell(MOCK_COMPOSE_VERSION=version, MAGLANE_DEMO_INSTALL_DIR=str(self.install_dir))
            self.assert_demo_install(result, separator=os.pathsep)


def docker_lines(*args):
    result = subprocess.run([DOCKER, *args], capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return sorted(line for line in result.stdout.splitlines() if line)


def demo_resources():
    label = "label=com.docker.compose.project=" + DEMO_PROJECT
    return (docker_lines("ps", "-aq", "--filter", label) + docker_lines("volume", "ls", "-q", "--filter", label)
            + docker_lines("network", "ls", "-q", "--filter", label))


def other_resources():
    """Everything Docker manages that does not belong to the demo project."""
    def outside(kind, fmt):
        rows = docker_lines(*kind, "--format", fmt)
        return [row for row in rows if row.split("|", 1)[1] != DEMO_PROJECT]
    return (outside(["ps", "-a"], "{{.ID}}|{{.Label \"com.docker.compose.project\"}}")
            + outside(["volume", "ls"], "{{.Name}}|{{.Label \"com.docker.compose.project\"}}")
            + outside(["network", "ls"], "{{.ID}}|{{.Label \"com.docker.compose.project\"}}"))


@unittest.skipUnless(DOCKER_INTEGRATION, "MAGLANE_TEST_DOCKER_INTEGRATION=1 starts the real demo")
class DemoDockerSmokeTest(unittest.TestCase):
    def setUp(self):
        if demo_resources():
            self.skipTest("a maglane-demo project already exists; remove it with docker compose -p maglane-demo down -v")
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.install_dir = self.directory / "maglane-demo"
        self.before = other_resources()
        self.addCleanup(self.teardown_demo)
        # Run the installer with another project's Compose, Redis, database,
        # secret and mail settings exported. The demo must still start on its own
        # containers and without email delivery.
        self.environment = clean_environment() | {
            "MAGLANE_COMPOSE_URL": (ROOT / "docker-compose.yml").as_uri(),
            "MAGLANE_DEMO_COMPOSE_URL": (ROOT / "docker-compose.demo.yml").as_uri(),
            "COMPOSE_PROJECT_NAME": "maglane-smoke-conflict",
            "REDIS_URL": "redis://redis.invalid:6379/0",
            "REDIS_MODE": "sentinel",
            "REDIS_SENTINEL_ADDRS": "sentinel.invalid:26379",
            "REDIS_PASSWORD": "not-the-demo-password",
            "DB_SSLMODE": "verify-full",
            # Incomplete on purpose: the backend refuses to start with this
            # mail configuration, so the smoke test fails if it leaks through.
            "SMTP_HOST": "smtp.invalid",
            "SMTP_USERNAME": "not-the-demo-user",
            "MAIL_FROM_ADDRESS": "alerts@mail.invalid",
            "ALLOW_PRIVATE_NETWORK_EGRESS": "true",
        } | CONFLICTING_DB | CONFLICTING_SECRETS

    def teardown_demo(self):
        if self.install_dir.exists():
            subprocess.run([DOCKER, "compose", *DEMO_ARGS, "down", "-v", "--remove-orphans"], cwd=self.install_dir,
                           env=clean_environment(), capture_output=True, timeout=180)

    def demo_logs(self):
        """The backend image and recent backend, target and upstream logs, for failure messages."""
        if not self.install_dir.exists():
            return "\n(no demo folder, so no demo logs)"
        parts = []
        commands = (
            ("backend image", [DOCKER, "inspect", "--format", "{{.Image}} {{.Config.Image}}", "maglane_demo_backend"],
             None),
            ("logs", [DOCKER, "compose", *DEMO_ARGS, "logs", "--no-color", "--timestamps", "--tail", "150",
                      "backend", "demo-target", "demo-upstream-a", "demo-upstream-b"], self.install_dir),
        )
        for title, command, cwd in commands:
            try:
                result = subprocess.run(command, cwd=cwd, env=clean_environment(), capture_output=True, text=True,
                                        timeout=120)
                text = (result.stdout + result.stderr).strip()
            except (OSError, subprocess.SubprocessError) as error:
                text = "could not collect: " + str(error)
            parts.append(title + ":\n" + text[-12000:])
        return "\n\n--- demo diagnostics ---\n" + "\n\n".join(parts)

    def install(self, environment=None):
        result = subprocess.run(["bash", str(ROOT / "scripts/install.sh"), "--demo"], cwd=self.directory,
                                env=environment or self.environment, capture_output=True, text=True, timeout=900)
        if result.returncode != 0 or "Maglane demo is ready." not in result.stdout:
            self.fail("the demo install failed with exit code " + str(result.returncode) + ":\n"
                      + result.stdout[-4000:] + result.stderr[-4000:] + self.demo_logs())
        match = re.search(r"curl -x (http://\S+) (http://\S+)", result.stdout)
        self.assertIsNotNone(match, result.stdout)
        return result.stdout, match.group(1), match.group(2)

    def compose(self, *args):
        result = subprocess.run([DOCKER, "compose", *DEMO_ARGS, *args], cwd=self.install_dir,
                                env=clean_environment(), capture_output=True, text=True, timeout=180)
        self.assertEqual(result.returncode, 0, result.stderr)

    @staticmethod
    def served_through(proxy, target):
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy}))
        try:
            with opener.open(target, timeout=15) as response:
                body = response.read().decode()
        except (urllib.error.URLError, OSError) as error:
            return "error: " + str(error)
        match = re.search(r"^Served through: (\S+)$", body, re.M)
        return match.group(1) if match else "unexpected: " + body[:100]

    def wait_for(self, proxy, target, expected, streak, timeout):
        seen, run, deadline = [], 0, time.monotonic() + timeout
        while time.monotonic() < deadline:
            served = self.served_through(proxy, target)
            seen.append(served)
            run = run + 1 if served == expected else 0
            if run >= streak:
                return seen
            time.sleep(2)
        self.fail(f"fresh requests did not settle on {expected}: {seen}" + self.demo_logs())

    def test_demo_routes_fails_over_reruns_and_tears_down_alone(self):
        output, proxy, target = self.install()
        self.assertTrue(proxy.endswith("@127.0.0.1:21000"), proxy)
        backend_env = docker_lines("inspect", "--format", "{{range .Config.Env}}{{println .}}{{end}}",
                                   "maglane_demo_backend")
        for name in ("SMTP_HOST", "SMTP_USERNAME", "MAIL_FROM_ADDRESS"):
            self.assertIn(name + "=", backend_env)
        self.assertIn("ALLOW_PRIVATE_NETWORK_EGRESS=false", backend_env)
        demo_env = dict(line.split("=", 1) for line in (self.install_dir / ".env").read_text().splitlines()
                        if line and not line.startswith("#"))
        postgres_env = docker_lines("inspect", "--format", "{{range .Config.Env}}{{println .}}{{end}}",
                                    "maglane_demo_db")
        for name, demo_name in (("USERNAME", "USER"), ("PASSWORD", "PASSWORD"), ("NAME", "DB")):
            value = demo_env["MAGLANE_DEMO_DB_" + name]
            self.assertNotEqual(value, CONFLICTING_DB["DB_" + name])
            self.assertIn("DB_" + name + "=" + value, backend_env)
            self.assertIn("POSTGRES_" + demo_name + "=" + value, postgres_env)
        for name in CONFLICTING_SECRETS:
            value = demo_env["MAGLANE_DEMO_" + name]
            self.assertNotEqual(value, CONFLICTING_SECRETS[name])
            self.assertIn(name + "=" + value, backend_env)
        served = {self.served_through(proxy, target) for _ in range(4)}
        self.assertEqual(served, {"demo-upstream-a", "demo-upstream-b"})

        unauthenticated = urllib.request.build_opener(urllib.request.ProxyHandler({"http": "http://127.0.0.1:21000"}))
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            unauthenticated.open(target, timeout=15)
        self.assertEqual(rejected.exception.code, 407)

        with urllib.request.urlopen("http://127.0.0.1:5150/", timeout=15) as response:
            self.assertEqual(response.status, 200)

        # Fresh requests settle on the healthy upstream once the stopped
        # one fails its check (the check interval is one minute).
        self.compose("stop", "demo-upstream-a")
        self.wait_for(proxy, target, "demo-upstream-b", streak=6, timeout=180)
        self.compose("start", "demo-upstream-a")
        self.wait_for(proxy, target, "demo-upstream-a", streak=1, timeout=180)

        # Rerun in a shell without the DB_*, key and JWT exports: the demo
        # database must still accept its credentials and the seed must derive
        # the same passwords, because the first run never used the exported
        # values.
        clean_shell = {name: value for name, value in self.environment.items()
                       if name not in CONFLICTING_DB | CONFLICTING_SECRETS}
        rerun, rerun_proxy, _ = self.install(clean_shell)
        self.assertIn("reusing its settings", rerun)
        self.assertIn("Signed in as", rerun)
        self.assertIn("Reusing the rotating listener", rerun)
        self.assertEqual(rerun_proxy, proxy)

        self.assertEqual(docker_lines("ps", "-aq", "--filter", "label=com.docker.compose.project=maglane-smoke-conflict"), [])
        self.compose("down", "-v")
        self.assertEqual(demo_resources(), [])
        remaining = set(other_resources())
        self.assertEqual([item for item in self.before if item not in remaining], [])


if __name__ == "__main__":
    unittest.main()
