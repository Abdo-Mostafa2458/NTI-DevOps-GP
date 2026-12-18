
import os
import sys
import json
import time
import base64
import shutil
import tempfile
import subprocess
from pathlib import Path

import boto3

os.umask(0o077)

MODE, IMAGE, DB_HOST, DEPLOYMENT = sys.argv[1:5]

SITE = Path("/etc/nginx/sites-available/nti-health")

BACKUP = Path("/var/backups/nti-docker-migration") / DEPLOYMENT

NAME = "nti-app"

def run(*args, capture=False, input=None, check=True):

    return subprocess.run(
        list(args),
        text=True,
        capture_output=capture,
        input=input,
        check=check
    )


def docker(*args, **kwargs):

    return run(
        "/usr/bin/docker",
        "--host", "unix:///var/run/docker.sock",
        *args,
        **kwargs
    )


def verify(base):

    for endpoint in ("/healthz", "/db-check", "/notes"):

        for attempt in range(6):

            result = run(
                "curl",
                "--noproxy", "*",
                "-sS",
                "--max-time", "10",
                "-o", "/dev/null",
                "-w", "%{http_code}",
                base + endpoint,
                capture=True,
                check=False
            )

            if result.returncode == 0 and result.stdout == "200":
                print(f"{base}{endpoint}: HTTP 200")
                break

            if attempt == 5:
                raise RuntimeError(
                    f"Application verification failed: {endpoint}"
                )

            time.sleep(3)


def exists():

    return docker(
        "container", "inspect",
        NAME,
        capture=True,
        check=False
    ).returncode == 0


def prepare():

    if run(
        "systemctl", "is-active", "--quiet", "docker",
        check=False
    ).returncode == 0:
        return

    help_text = run(
        "dockerd", "--help",
        capture=True
    ).stdout

    if "--ip-forward-no-drop" in help_text:

        config = Path("/etc/docker/daemon.json")

        config.parent.mkdir(parents=True, exist_ok=True)

        settings = (
            json.loads(config.read_text())
            if config.exists()
            else {}
        )

        settings.setdefault("ip-forward-no-drop", True)

        with tempfile.NamedTemporaryFile(
            mode="w",
            dir=config.parent,
            delete=False
        ) as f:

            json.dump(settings, f, indent=2)
            temporary = f.name

        try:

            run(
                "dockerd", "--validate",
                "--config-file", temporary
            )

            os.replace(temporary, config)

        finally:

            if os.path.exists(temporary):
                os.unlink(temporary)

    print("Docker daemon preparation completed.")


def stage():

    print("===== VERIFY EXISTING APPLICATION =====")

    verify("http://127.0.0.1")

    original = SITE.read_text()

    if "http://127.0.0.1:3000" in original:

        BACKUP.mkdir(parents=True, exist_ok=True)

        shutil.copy2(SITE, BACKUP / "nginx.conf")

        policy = run(
            "podman", "inspect",
            "--format", "{{.HostConfig.RestartPolicy.Name}}",
            NAME,
            capture=True
        ).stdout.strip()

        (BACKUP / "podman-restart-policy").write_text(
            policy or "no"
        )

    elif "http://127.0.0.1:3001" not in original:

        raise RuntimeError("Unexpected Nginx upstream configuration")


    print("===== VERIFY DOCKER ENGINE =====")

    docker("version", "--format", "{{.Server.Version}}")


    if not exists():

        free_mb = shutil.disk_usage("/var").free // 1048576

        print(f"Available disk space: {free_mb} MB")

        if free_mb < 512:
            raise RuntimeError("Insufficient free disk space for Docker image")

        for variable in (
            "AWS_PROFILE",
            "AWS_DEFAULT_PROFILE",
            "AWS_ACCESS_KEY_ID",
            "AWS_SECRET_ACCESS_KEY",
            "AWS_SESSION_TOKEN"
        ):
            os.environ.pop(variable, None)

        os.environ["AWS_CONFIG_FILE"] = "/dev/null"
        os.environ["AWS_SHARED_CREDENTIALS_FILE"] = "/dev/null"

        session = boto3.Session(region_name="eu-north-1")

        credentials = session.get_credentials()

        if credentials is None or credentials.method != "iam-role":

            raise RuntimeError("EC2 IAM role credentials unavailable")


        print("===== FETCH DATABASE SECRET =====")

        secret = json.loads(
            session.client("secretsmanager").get_secret_value(
                SecretId="nti/dev/database"
            )["SecretString"]
        )

        environment = {
            "DB_HOST": DB_HOST,
            "DB_PORT": str(secret["port"]),
            "DB_NAME": secret["dbname"],
            "DB_USER": secret["username"],
            "DB_PASSWORD": secret["password"],
            "PORT": "3000"
        }

        if environment["DB_NAME"] != "appdb":
            raise RuntimeError("Unexpected database name")

        if environment["DB_USER"] != "appuser":
            raise RuntimeError("Unexpected database user")


        print("Database credentials loaded securely.")


        print("===== AUTHENTICATE WITH AMAZON ECR =====")

        auth = session.client("ecr").get_authorization_token()[
            "authorizationData"
        ][0]

        username, password = base64.b64decode(
            auth["authorizationToken"]
        ).decode().split(":", 1)

        registry = IMAGE.split("/")[0]

        with tempfile.TemporaryDirectory(
            prefix="nti-docker-"
        ) as directory:

            docker_config = Path(directory) / "docker-config"

            docker_config.mkdir(mode=0o700)

            envfile = Path(directory) / "app.env"

            for value in environment.values():

                if any(char in value for char in ("\n", "\r", "\x00")):
                    raise RuntimeError("Unsupported environment value")

            envfile.write_text(
                "".join(
                    f"{key}={value}\n"
                    for key, value in environment.items()
                )
            )

            docker(
                "--config", str(docker_config),
                "login",
                "--username", username,
                "--password-stdin",
                registry,
                input=password,
                capture=True
            )

            print("ECR authentication successful.")

            print("===== PULL APPLICATION IMAGE =====")

            docker(
                "--config", str(docker_config),
                "pull", IMAGE
            )

            print("===== START DOCKER CONTAINER =====")

            docker(
                "run", "-d",
                "--name", NAME,
                "--label", "nti.managed=true",
                "--label", f"nti.deployment={DEPLOYMENT}",
                "--restart", "unless-stopped",
                "--log-driver", "json-file",
                "--log-opt", "max-size=10m",
                "--log-opt", "max-file=3",
                "--security-opt", "no-new-privileges=true",
                "-p", "127.0.0.1:3001:3000",
                "--env-file", str(envfile),
                IMAGE
            )

    else:

        managed = docker(
            "inspect", "--format",
            '{{index .Config.Labels "nti.managed"}}',
            NAME,
            capture=True
        ).stdout.strip()

        current_image = docker(
            "inspect", "--format",
            "{{.Config.Image}}",
            NAME,
            capture=True
        ).stdout.strip()

        if managed != "true" or current_image != IMAGE:

            raise RuntimeError("Unexpected existing Docker container")

        docker("start", NAME)


    print("===== TEST NEW DOCKER CONTAINER =====")

    verify("http://127.0.0.1:3001")


    print("===== SWITCH NGINX TO DOCKER =====")

    updated = original.replace(
        "http://127.0.0.1:3000",
        "http://127.0.0.1:3001"
    )

    if updated != original:

        SITE.write_text(updated)

        run("nginx", "-t")

        run("systemctl", "reload", "nginx")


    verify("http://127.0.0.1")

    print("DOCKER STAGING SUCCESSFUL")


def commit():

    print("===== VERIFY DOCKER CONFIGURATION =====")

    verify("http://127.0.0.1:3001")

    docker("inspect", "--format",
        "Running={{.State.Running}} "
        "Restart={{.HostConfig.RestartPolicy.Name}} "
        "LogDriver={{.HostConfig.LogConfig.Type}} "
        "LogOptions={{json .HostConfig.LogConfig.Config}}",
        NAME
    )

    docker("port", NAME)

    if run(
        "podman", "container", "exists", NAME,
        check=False
    ).returncode == 0:

        run("podman", "update", "--restart=no", NAME)

        running = run(
            "podman", "inspect", "--format",
            "{{.State.Running}}",
            NAME,
            capture=True
        ).stdout.strip()

        if running == "true":

            run("podman", "stop", NAME)

    verify("http://127.0.0.1")

    print("PODMAN STOPPED - ROLLBACK CONTAINER RETAINED")

    print("DOCKER MIGRATION COMMITTED")


def rollback():

    original = BACKUP / "nginx.conf"

    if not original.exists():

        print("No Nginx changes from this deployment to roll back.")
        return

    print("===== RESTORE PODMAN APPLICATION =====")

    policy = (BACKUP / "podman-restart-policy").read_text().strip()

    run(
        "podman", "update",
        f"--restart={policy}", NAME,
        check=False
    )

    run("podman", "start", NAME)

    verify("http://127.0.0.1:3000")

    shutil.copyfile(original, SITE)

    run("nginx", "-t")

    run("systemctl", "reload", "nginx")

    verify("http://127.0.0.1")

    if exists():

        label = docker(
            "inspect", "--format",
            '{{index .Config.Labels "nti.deployment"}}',
            NAME,
            capture=True
        ).stdout.strip()

        if label == DEPLOYMENT:

            docker("rm", "-f", NAME)

    print("ROLLBACK SUCCESSFUL")


if MODE == "prepare":
    prepare()

elif MODE == "stage":
    stage()

elif MODE == "commit":
    commit()

elif MODE == "rollback":
    rollback()

else:
    raise RuntimeError("Invalid deployment mode")
