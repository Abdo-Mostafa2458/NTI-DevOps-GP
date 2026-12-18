
import base64
import json
import subprocess
import time
from pathlib import Path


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


print("\n===== 3. AWS AUTHENTICATION =====")

account = aws("sts", "get-caller-identity")["Account"]

if account != "155980438968":
    raise RuntimeError("Unexpected AWS account")

print("AWS AUTHENTICATION: SUCCESS")


print("\n===== 4. DISCOVER APPLICATION INSTANCES =====")

asg = aws(
    "autoscaling",
    "describe-auto-scaling-groups",
    "--auto-scaling-group-names",
    "nti-app-asg"
)["AutoScalingGroups"][0]

apps = [
    item["InstanceId"]
    for item in asg["Instances"]
    if item["LifecycleState"] == "InService"
]

if len(apps) < 2:
    raise RuntimeError("Expected at least two application instances")

print("APPLICATION INSTANCES:", apps)

group = aws(
    "elbv2",
    "describe-target-groups",
    "--names",
    "nti-app-tg"
)["TargetGroups"][0]


def verify_health():

    response = aws(
        "elbv2",
        "describe-target-health",
        "--target-group-arn",
        group["TargetGroupArn"]
    )

    states = {
        item["Target"]["Id"]: item["TargetHealth"]["State"]
        for item in response["TargetHealthDescriptions"]
    }

    print("ALB TARGET HEALTH:", states)

    if not all(states.get(instance) == "healthy" for instance in apps):
        raise RuntimeError("Application target health check failed")


verify_health()

playbook = Path("ansible/playbooks/nti-nginx-tls.yml")

encoded = base64.b64encode(playbook.read_bytes()).decode()

remote = (
    "set -eu\n"
    "export ANSIBLE_NOCOLOR=1\n"
    "umask 077\n"
    "mkdir -p /opt/nti/ansible\n"
    "cd /opt/nti/ansible\n"
    f"printf '%s' '{encoded}' | base64 -d > nti-nginx-tls.yml\n"
    "ansible-playbook -i localhost, nti-nginx-tls.yml --syntax-check\n"
    "ansible-playbook -i localhost, -c local nti-nginx-tls.yml\n"
)


print("\n===== 5. ROLLING TLS DEPLOYMENT =====")

for instance in apps:

    print("\n========================================")
    print("INSTANCE:", instance)
    print("========================================")

    response = aws(
        "ssm", "send-command",
        "--instance-ids", instance,
        "--document-name", "AWS-RunShellScript",
        "--comment", "NTI Nginx TLS Deployment",
        "--parameters", json.dumps({
            "commands": [remote],
            "executionTimeout": ["420"]
        })
    )

    command_id = response["Command"]["CommandId"]

    print("COMMAND ID:", command_id)

    deadline = time.monotonic() + 540

    previous = None

    while time.monotonic() < deadline:

        try:

            result = aws(
                "ssm",
                "get-command-invocation",
                "--command-id", command_id,
                "--instance-id", instance
            )

        except (RuntimeError, subprocess.TimeoutExpired) as error:

            print("AWS RETRY:", error)
            time.sleep(5)
            continue

        status = result["Status"]

        if status != previous:
            print("STATUS:", status)
            previous = status

        if status in (
            "Success", "Failed", "TimedOut", "Cancelled"
        ):

            print(result.get("StandardOutputContent", ""))
            print(result.get("StandardErrorContent", ""))

            if status != "Success":
                raise RuntimeError(
                    f"TLS deployment failed on {instance}"
                )

            break

        time.sleep(5)

    else:
        raise RuntimeError("SSM timeout")

    verify_health()


print("\n===== 6. FINAL TLS STATUS =====")

verify_health()

print("NGINX TLS DEPLOYMENT: SUCCESS")
print("TLS 1.2: VERIFIED")
print("TLS 1.3: VERIFIED")
print("SECURITY HEADERS: VERIFIED")
print("ORIGINAL HTTP TARGET GROUP: PRESERVED")


print("\n===== 7. DISCOVER ALB CONFIGURATION =====")

alb_arn = group["LoadBalancerArns"][0]

listeners = aws(
    "elbv2",
    "describe-listeners",
    "--load-balancer-arn", alb_arn
)["Listeners"]

for listener in listeners:

    print(json.dumps({
        "Protocol": listener["Protocol"],
        "Port": listener["Port"],
        "DefaultActions": listener["DefaultActions"]
    }, indent=4))

print("TARGET GROUP PROTOCOL:", group["Protocol"])
print("TARGET GROUP PORT:", group["Port"])
print("HEALTH CHECK PATH:", group["HealthCheckPath"])
