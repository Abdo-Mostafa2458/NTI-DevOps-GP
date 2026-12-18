
import json
import time
import uuid
import base64
import subprocess
import shlex
from pathlib import Path

REGION = "eu-north-1"

DB = "i-03bb07e3ac70e5d95"

def aws(*args):

    result = subprocess.run(
        [
            "aws",
            "--cli-connect-timeout", "10",
            "--cli-read-timeout", "25",
            "--output", "json",
            *args
        ],
        capture_output=True,
        text=True,
        timeout=70
    )

    if result.returncode:
        raise RuntimeError(result.stderr.strip())

    return json.loads(result.stdout) if result.stdout.strip() else {}


account = aws("sts", "get-caller-identity")["Account"]

if account != "155980438968":
    raise RuntimeError("Unexpected AWS account")


print("\n===== 1. DISCOVER APPLICATION SERVERS =====")

asg = aws(
    "autoscaling", "describe-auto-scaling-groups",
    "--auto-scaling-group-names", "nti-app-asg"
)["AutoScalingGroups"][0]

apps = [
    i["InstanceId"]
    for i in asg["Instances"]
    if i["LifecycleState"] == "InService"
]

if len(apps) < 2:
    raise RuntimeError("At least two application servers required")

db_host = aws(
    "ec2", "describe-instances",
    "--instance-ids", DB
)["Reservations"][0]["Instances"][0]["PrivateIpAddress"]

digest = aws(
    "ecr", "describe-images",
    "--repository-name", "nti-flask-app",
    "--image-ids", "imageTag=v1"
)["imageDetails"][0]["imageDigest"]

image = (
    f"{account}.dkr.ecr.{REGION}.amazonaws.com/"
    f"nti-flask-app@{digest}"
)

print("APPLICATION SERVERS:", apps)
print("DATABASE HOST:", db_host)
print("IMAGE:", image)

group = aws(
    "elbv2", "describe-target-groups",
    "--names", "nti-app-tg"
)["TargetGroups"][0]

def health():

    targets = aws(
        "elbv2", "describe-target-health",
        "--target-group-arn", group["TargetGroupArn"]
    )["TargetHealthDescriptions"]

    states = {
        item["Target"]["Id"]: item["TargetHealth"]["State"]
        for item in targets
    }

    print("ALB HEALTH:", states)

    if not all(states.get(i) == "healthy" for i in apps):
        raise RuntimeError("Application targets not healthy")


health()


def run(instance, script, comment, timeout=900):

    response = aws(
        "ssm", "send-command",
        "--instance-ids", instance,
        "--document-name", "AWS-RunShellScript",
        "--comment", comment,
        "--parameters", json.dumps({
            "commands": [script],
            "executionTimeout": [str(timeout)]
        })
    )

    command_id = response["Command"]["CommandId"]

    print("INSTANCE:", instance)
    print("COMMAND ID:", command_id)

    deadline = time.monotonic() + timeout + 120
    previous = None

    while time.monotonic() < deadline:

        try:

            result = aws(
                "ssm", "get-command-invocation",
                "--command-id", command_id,
                "--instance-id", instance
            )

        except (RuntimeError, subprocess.TimeoutExpired):

            time.sleep(5)
            continue

        status = result["Status"]

        if status != previous:
            print("STATUS:", status)
            previous = status

        if status in ("Success", "Failed", "Cancelled", "TimedOut"):

            print(result.get("StandardOutputContent", ""))
            print(result.get("StandardErrorContent", ""))

            if status != "Success":

                raise RuntimeError(f"{comment}: {status}")

            return

        time.sleep(5)

    raise RuntimeError("SSM execution timeout")


files = {
    "nti-docker-migration.yml":
        Path("ansible/playbooks/nti-docker-migration.yml"),
    "nti-docker-runtime.py":
        Path("ansible/scripts/nti-docker-runtime.py")
}

print("\n===== 2. ROLLING DOCKER MIGRATION =====")

for instance in apps:

    deployment = uuid.uuid4().hex[:12]

    variables = json.dumps({
        "application_image": image,
        "database_host": db_host,
        "deployment_id": deployment
    })

    script = (
        "set -eu\n"
        "export ANSIBLE_NOCOLOR=1\n"
        "umask 077\n"
        "mkdir -p /opt/nti/ansible\n"
        "cd /opt/nti/ansible\n"
    )

    for name, path in files.items():

        encoded = base64.b64encode(path.read_bytes()).decode()

        script += (
            f"printf '%s' '{encoded}' | base64 -d > {name}\n"
        )

    script += (
        "ansible-playbook -i localhost, "
        "nti-docker-migration.yml --syntax-check\n"
        "ansible-playbook -i localhost, -c local "
        f"nti-docker-migration.yml -e '{variables}'\n"
    )

    def remote_runtime(mode):

        args = [
            "/usr/bin/python3",
            "/usr/local/sbin/nti-docker-runtime.py",
            mode,
            image,
            db_host,
            deployment
        ]

        return " ".join(shlex.quote(arg) for arg in args)


    try:

        run(instance, script, "NTI Stage Docker Application")

        wait = (
            group["HealthCheckIntervalSeconds"]
            * group["UnhealthyThresholdCount"]
            + 5
        )

        print(f"Waiting {wait}s for ALB verification...")

        time.sleep(wait)

        health()

        run(
            instance,
            remote_runtime("commit"),
            "NTI Commit Docker Migration",
            180
        )

        health()

    except Exception:

        print("ERROR: Attempting Docker migration rollback.")

        try:

            run(
                instance,
                remote_runtime("rollback"),
                "NTI Docker Rollback",
                180
            )

        except Exception as error:

            print("ROLLBACK ERROR:", error)

        raise


print("\n===== 3. FINAL ALB HEALTH =====")

health()

print("DOCKER MIGRATION: SUCCESS ON ALL APPLICATION SERVERS")
