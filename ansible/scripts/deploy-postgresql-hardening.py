
import base64
import json
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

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


if aws("sts", "get-caller-identity")["Account"] != "155980438968":
    raise RuntimeError("Unexpected AWS account")


print("\n===== 1. DISCOVER APPLICATION NETWORK =====")

asg = aws(
    "autoscaling", "describe-auto-scaling-groups",
    "--auto-scaling-group-names", "nti-app-asg"
)["AutoScalingGroups"][0]

apps = [
    instance["InstanceId"]
    for instance in asg["Instances"]
    if instance["LifecycleState"] == "InService"
]

if len(apps) < 2:
    raise RuntimeError("Expected at least two application servers")

subnets = aws(
    "ec2", "describe-subnets",
    "--subnet-ids", *asg["VPCZoneIdentifier"].split(",")
)["Subnets"]

cidrs = sorted({subnet["CidrBlock"] for subnet in subnets})

if not cidrs:
    raise RuntimeError("Application subnet discovery failed")

print("APP INSTANCES:", apps)
print("ALLOWED POSTGRESQL NETWORKS:", cidrs)


def run(instance, script, comment):

    response = aws(
        "ssm", "send-command",
        "--instance-ids", instance,
        "--document-name", "AWS-RunShellScript",
        "--comment", comment,
        "--parameters", json.dumps({
            "commands": [script],
            "executionTimeout": ["300"]
        })
    )

    command_id = response["Command"]["CommandId"]

    print(f"INSTANCE: {instance}")
    print(f"COMMAND ID: {command_id}")

    deadline = time.monotonic() + 420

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

        if status in ("Success", "Failed", "Cancelled", "TimedOut"):

            print("STATUS:", status)
            print(result.get("StandardOutputContent", ""))
            print(result.get("StandardErrorContent", ""))

            if status != "Success":
                raise RuntimeError(f"{comment}: {status}")

            return

        time.sleep(5)

    raise RuntimeError("SSM execution timeout")


print("\n===== 2. APPLY POSTGRESQL HARDENING =====")

deployment_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")

playbook = Path(
    "ansible/playbooks/nti-postgresql-hardening.yml"
)

encoded = base64.b64encode(playbook.read_bytes()).decode()

variables = json.dumps({
    "app_cidrs": cidrs,
    "deployment_id": deployment_id
})

remote = (
    "set -eu\n"
    "export ANSIBLE_NOCOLOR=1\n"
    "umask 077\n"
    "mkdir -p /opt/nti/ansible\n"
    f"printf '%s' '{encoded}' | base64 -d > "
    "/opt/nti/ansible/nti-postgresql-hardening.yml\n"
    "cd /opt/nti/ansible\n"
    "ansible-playbook -i localhost, "
    "nti-postgresql-hardening.yml --syntax-check\n"
    "ansible-playbook -i localhost, -c local "
    f"nti-postgresql-hardening.yml -e '{variables}'\n"
)

try:

    run(DB, remote, "NTI PostgreSQL Hardening")

    print("\n===== 3. VERIFY APPLICATION CONNECTIVITY =====")

    for app in apps:

        run(
            app,
            "set -e\n"
            "for endpoint in /healthz /db-check /notes; do\n"
            '  curl -fsS --max-time 15 -o /dev/null "http://127.0.0.1${endpoint}"\n'
            '  echo "$endpoint : HTTP 200"\n'
            "done\n",
            "NTI Verify Database Connectivity"
        )

except Exception:

    print("Restoring original PostgreSQL authentication configuration.")

    backup = f"/var/backups/nti-postgresql/pg_hba-{deployment_id}.conf"

    rollback = (
        "set -e\n"
        f'if [ -f "{backup}" ]; then\n'
        '  HBA=$(runuser -u postgres -- psql -XAt -d appdb -c "SHOW hba_file;")\n'
        f'  install -o postgres -g postgres -m 0640 "{backup}" "$HBA"\n'
        "  systemctl reload postgresql\n"
        "  echo POSTGRESQL_AUTHENTICATION_ROLLED_BACK\n"
        "fi\n"
    )

    run(DB, rollback, "NTI PostgreSQL Authentication Rollback")

    raise


print("\n===== 4. VERIFY LOAD BALANCER =====")

target_group = aws(
    "elbv2", "describe-target-groups",
    "--names", "nti-app-tg"
)["TargetGroups"][0]["TargetGroupArn"]

targets = aws(
    "elbv2", "describe-target-health",
    "--target-group-arn", target_group
)["TargetHealthDescriptions"]

states = {
    item["Target"]["Id"]: item["TargetHealth"]["State"]
    for item in targets
}

print(json.dumps(states, indent=4))

if not all(states.get(app) == "healthy" for app in apps):
    raise RuntimeError("Unexpected ALB target status")

print("\n===== POSTGRESQL NETWORK AND ROLE HARDENING SUCCESSFUL =====")
