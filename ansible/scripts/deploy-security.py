
import base64
import json
import subprocess
import time
import uuid
import ipaddress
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
        text=True,
        capture_output=True,
        timeout=70
    )

    if result.returncode:
        raise RuntimeError(result.stderr.strip())

    return json.loads(result.stdout) if result.stdout.strip() else {}


account = aws("sts", "get-caller-identity")["Account"]

if account != "155980438968":
    raise RuntimeError("Unexpected AWS account")


print("\n===== 3. DISCOVER AWS NETWORK =====")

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
    raise RuntimeError("Two active application servers required")

target_group = aws(
    "elbv2", "describe-target-groups",
    "--names", "nti-app-tg"
)["TargetGroups"][0]

tg_arn = target_group["TargetGroupArn"]

if target_group.get("IpAddressType", "ipv4") != "ipv4":
    raise RuntimeError("Unexpected target group IP type")

alb = aws(
    "elbv2", "describe-load-balancers",
    "--load-balancer-arns",
    target_group["LoadBalancerArns"][0]
)["LoadBalancers"][0]

app_subnets = asg["VPCZoneIdentifier"].split(",")

alb_subnets = [
    az["SubnetId"]
    for az in alb["AvailabilityZones"]
]

def cidrs(subnet_ids):

    result = aws(
        "ec2", "describe-subnets",
        "--subnet-ids", *subnet_ids
    )

    values = sorted({
        str(ipaddress.IPv4Network(s["CidrBlock"]))
        for s in result["Subnets"]
    })

    if not values:
        raise RuntimeError("No subnet CIDRs found")

    return values


app_cidrs = cidrs(app_subnets)
alb_cidrs = cidrs(alb_subnets)

print("APPLICATION INSTANCES:", apps)
print("APPLICATION SUBNETS:", app_cidrs)
print("ALB SUBNETS:", alb_cidrs)


def verify_health():

    targets = aws(
        "elbv2", "describe-target-health",
        "--target-group-arn", tg_arn
    )["TargetHealthDescriptions"]

    states = {
        item["Target"]["Id"]: item["TargetHealth"]["State"]
        for item in targets
    }

    print("ALB TARGET HEALTH:", states)

    if not all(states.get(i) == "healthy" for i in apps):
        raise RuntimeError("Application targets are not all healthy")


verify_health()

wait_seconds = (
    target_group["HealthCheckIntervalSeconds"]
    * target_group["UnhealthyThresholdCount"]
    + 5
)

if wait_seconds > 480:
    raise RuntimeError("Health check duration exceeds rollback window")


def run(instance, script, description, execution_timeout=900):

    response = aws(
        "ssm", "send-command",
        "--instance-ids", instance,
        "--document-name", "AWS-RunShellScript",
        "--comment", description,
        "--timeout-seconds", "120",
        "--parameters", json.dumps({
            "commands": [script],
            "executionTimeout": [str(execution_timeout)]
        })
    )

    command_id = response["Command"]["CommandId"]

    print(f"INSTANCE: {instance}")
    print(f"COMMAND ID: {command_id}")

    deadline = time.monotonic() + execution_timeout + 120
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
            print(f"STATUS: {status}")
            previous = status

        if status in (
            "Success", "Failed", "Cancelled", "TimedOut"
        ):

            print(result.get("StandardOutputContent", ""))
            print(result.get("StandardErrorContent", ""))

            if status != "Success":
                raise RuntimeError(f"{instance}: {description} failed")

            return

        time.sleep(5)

    raise RuntimeError(f"{instance}: execution timeout")


playbook = Path("ansible/playbooks/nti-security-hardening.yml")
encoded = base64.b64encode(playbook.read_bytes()).decode()


def harden(instance, role, allowed_cidrs, ports):

    unit = "nti-fw-rollback-" + uuid.uuid4().hex[:10]

    variables = json.dumps({
        "nti_role": role,
        "allowed_cidrs": allowed_cidrs,
        "allowed_ports": ports,
        "rollback_unit": unit
    })

    script = (
        "set -eu\n"
        "export ANSIBLE_NOCOLOR=1\n"
        "umask 077\n"
        "mkdir -p /opt/nti/ansible\n"
        f"printf '%s' '{encoded}' | base64 -d > "
        "/opt/nti/ansible/nti-security-hardening.yml\n"
        "cd /opt/nti/ansible\n"
        "ansible-playbook -i localhost, "
        "nti-security-hardening.yml --syntax-check\n"
        "ansible-playbook -i localhost, -c local "
        f"nti-security-hardening.yml -e '{variables}'\n"
    )

    try:

        run(instance, script, "NTI Security Hardening")

        if role == "app":

            print(f"Waiting {wait_seconds}s for ALB health checks...")
            time.sleep(wait_seconds)

            verify_health()

        else:

            for app in apps:

                run(
                    app,
                    "set -e\n"
                    "curl -fsS --max-time 15 -o /dev/null "
                    "http://127.0.0.1/db-check\n"
                    "echo DATABASE_CONNECTION_OK",
                    "Verify database connectivity",
                    60
                )

        run(
            instance,
            "set -e\n"
            f"systemctl is-active {unit}.timer\n"
            "nft list table inet nti_host_filter >/dev/null\n"
            "systemctl daemon-reload\n"
            "systemctl enable --now nti-host-firewall.service\n"
            f"systemctl stop {unit}.timer\n"
            "echo FIREWALL_COMMITTED",
            "Commit verified firewall",
            60
        )

    except Exception:

        print("ERROR: Rolling back NTI firewall rules")

        try:

            run(
                instance,
                "systemctl disable --now nti-host-firewall.service || true\n"
                "nft delete table inet nti_host_filter || true\n"
                f"systemctl stop {unit}.timer || true\n"
                "echo FIREWALL_ROLLED_BACK",
                "Rollback NTI Firewall",
                60
            )

        except Exception:
            print("Emergency rollback timer may still be pending.")

        raise


print("\n===== 4. HARDEN APPLICATION SERVERS =====")

for app in apps:
    harden(app, "app", alb_cidrs, [80, 443])


print("\n===== 5. HARDEN DATABASE SERVER =====")

harden(DB, "db", app_cidrs, [5432])


print("\n===== 6. FINAL HEALTH CHECK =====")

verify_health()

print("SECURITY HARDENING: SUCCESS")
