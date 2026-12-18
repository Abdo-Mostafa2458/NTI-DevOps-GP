
import json
import time
import subprocess
from pathlib import Path
from datetime import datetime, timezone

ACCOUNT = "155980438968"
OLD_NAME = "nti-app-tg"
NEW_NAME = "nti-app-tg-https"
ASG_NAME = "nti-app-asg"

APP_SG = "sg-002cfdf66b055cd7d"
ALB_SG = "sg-0788f67d90bde4701"

def aws(*args):

    result = subprocess.run(
        [
            "aws",
            "--cli-connect-timeout", "10",
            "--cli-read-timeout", "30",
            "--output", "json",
            *args
        ],
        capture_output=True,
        text=True,
        timeout=130
    )

    if result.returncode:
        raise RuntimeError(result.stderr.strip())

    return json.loads(result.stdout) if result.stdout.strip() else {}


print("\n===== 1. AWS AUTHENTICATION =====")

identity = aws("sts", "get-caller-identity")

if identity["Account"] != ACCOUNT:
    raise RuntimeError("Unexpected AWS account")

print("AWS AUTHENTICATION: SUCCESS")


print("\n===== 2. DISCOVER EXISTING INFRASTRUCTURE =====")

old = aws(
    "elbv2", "describe-target-groups",
    "--names", OLD_NAME
)["TargetGroups"][0]

old_arn = old["TargetGroupArn"]

if old["Protocol"] != "HTTP" or old["Port"] != 80:
    raise RuntimeError("Unexpected original target group")

alb_arn = old["LoadBalancerArns"][0]
vpc = old["VpcId"]

alb = aws(
    "elbv2", "describe-load-balancers",
    "--load-balancer-arns", alb_arn
)["LoadBalancers"][0]

if ALB_SG not in alb["SecurityGroups"]:
    raise RuntimeError("Unexpected ALB security group")

print("ALB DNS:", alb["DNSName"])
print("VPC:", vpc)
print("ORIGINAL TARGET GROUP:", OLD_NAME)

asg = aws(
    "autoscaling", "describe-auto-scaling-groups",
    "--auto-scaling-group-names", ASG_NAME
)["AutoScalingGroups"][0]

apps = sorted(
    instance["InstanceId"]
    for instance in asg["Instances"]
    if instance["LifecycleState"] == "InService"
)

if len(apps) < 2:
    raise RuntimeError("Expected at least two application instances")

if old_arn not in asg["TargetGroupARNs"]:
    raise RuntimeError("Original target group not attached to ASG")

print("APPLICATION INSTANCES:", apps)
print("ASG HEALTH CHECK TYPE:", asg["HealthCheckType"])

instances = aws(
    "ec2", "describe-instances",
    "--instance-ids", *apps
)

for reservation in instances["Reservations"]:

    for instance in reservation["Instances"]:

        groups = [
            sg["GroupId"]
            for sg in instance["SecurityGroups"]
        ]

        if APP_SG not in groups or instance["VpcId"] != vpc:
            raise RuntimeError("Unexpected application network")


def target_health(arn):

    result = aws(
        "elbv2", "describe-target-health",
        "--target-group-arn", arn
    )

    return {
        item["Target"]["Id"]: {
            "State": item["TargetHealth"]["State"],
            "Reason": item["TargetHealth"].get("Reason"),
            "Port": item["Target"]["Port"]
        }
        for item in result["TargetHealthDescriptions"]
    }


original_health = target_health(old_arn)

print("ORIGINAL HEALTH:", json.dumps(original_health, indent=4))

if not all(
    original_health.get(i, {}).get("State") == "healthy"
    for i in apps
):
    raise RuntimeError("Original HTTP targets are not healthy")


listeners = aws(
    "elbv2", "describe-listeners",
    "--load-balancer-arn", alb_arn
)["Listeners"]

listener = next(
    item for item in listeners
    if item["Protocol"] == "HTTPS" and item["Port"] == 443
)

listener_arn = listener["ListenerArn"]
original_actions = listener["DefaultActions"]

if len(original_actions) != 1:
    raise RuntimeError("Unexpected HTTPS listener actions")

action = original_actions[0]

if action["Type"] != "forward":
    raise RuntimeError("Unexpected HTTPS listener action")

forward = action.get("ForwardConfig", {})

if forward.get(
    "TargetGroupStickinessConfig", {}
).get("Enabled", False):
    raise RuntimeError("Listener stickiness requires separate handling")


print("\n===== 3. BACKUP LISTENER CONFIGURATION =====")

stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")

backup = Path.home() / "nti-backups" / f"alb-https-{stamp}"

backup.mkdir(parents=True, exist_ok=True)

(backup / "listener.json").write_text(
    json.dumps(listener, indent=4)
)

(backup / "target-group.json").write_text(
    json.dumps(old, indent=4)
)

(backup / "asg.json").write_text(
    json.dumps(asg, indent=4)
)

print("BACKUP DIRECTORY:", backup)


print("\n===== 4. PREPARE HTTPS TARGET GROUP =====")

try:

    new = aws(
        "elbv2", "describe-target-groups",
        "--names", NEW_NAME
    )["TargetGroups"][0]

    print("EXISTING HTTPS TARGET GROUP FOUND")

except RuntimeError as error:

    if "TargetGroupNotFound" not in str(error):
        raise

    new = aws(
        "elbv2", "create-target-group",
        "--name", NEW_NAME,
        "--protocol", "HTTPS",
        "--port", "443",
        "--vpc-id", vpc,
        "--target-type", "instance",
        "--health-check-protocol", "HTTPS",
        "--health-check-port", "traffic-port",
        "--health-check-path", "/healthz",
        "--health-check-interval-seconds", "15",
        "--health-check-timeout-seconds", "5",
        "--healthy-threshold-count", "2",
        "--unhealthy-threshold-count", "3",
        "--matcher", "HttpCode=200",
        "--tags",
        "Key=Project,Value=NTI-DevOps-GP",
        "Key=Environment,Value=dev",
        "Key=Name,Value=nti-app-tg-https"
    )["TargetGroups"][0]

    print("HTTPS TARGET GROUP CREATED")


if (
    new["VpcId"] != vpc
    or new["Protocol"] != "HTTPS"
    or new["Port"] != 443
    or new["TargetType"] != "instance"
    or new["HealthCheckProtocol"] != "HTTPS"
    or new["HealthCheckPath"] != "/healthz"
    or new["HealthCheckPort"] != "traffic-port"
    or new["Matcher"]["HttpCode"] != "200"
):
    raise RuntimeError("Unexpected HTTPS target group configuration")

if any(
    arn != alb_arn
    for arn in new.get("LoadBalancerArns", [])
):
    raise RuntimeError("Target group belongs to another ALB")

new_arn = new["TargetGroupArn"]

print("HTTPS TARGET GROUP:", new_arn)


current_groups = forward.get("TargetGroups", [])

if not current_groups:
    current_groups = [{
        "TargetGroupArn": action.get("TargetGroupArn"),
        "Weight": 1
    }]

weights = {
    item["TargetGroupArn"]: item.get("Weight", 1)
    for item in current_groups
}

if (
    set(weights) - {old_arn, new_arn}
    or weights.get(old_arn, 0) <= 0
    or weights.get(new_arn, 0) != 0
):
    raise RuntimeError("Unexpected traffic routing - stopping safely")


print("\n===== 5. CONFIGURE SECURITY GROUPS =====")

groups = aws(
    "ec2", "describe-security-groups",
    "--group-ids", APP_SG, ALB_SG
)["SecurityGroups"]

security = {item["GroupId"]: item for item in groups}

if any(item["VpcId"] != vpc for item in groups):
    raise RuntimeError("Security group VPC mismatch")


def permits_443(rule):

    if rule["IpProtocol"] == "-1":
        return True

    return (
        rule["IpProtocol"] == "tcp"
        and rule.get("FromPort", 65536) <= 443
        and rule.get("ToPort", -1) >= 443
    )


def authorize(group, source, direction):

    permissions = [{
        "IpProtocol": "tcp",
        "FromPort": 443,
        "ToPort": 443,
        "UserIdGroupPairs": [{
            "GroupId": source,
            "Description": "NTI ALB backend HTTPS"
        }]
    }]

    try:

        aws(
            "ec2",
            f"authorize-security-group-{direction}",
            "--group-id", group,
            "--ip-permissions", json.dumps(permissions)
        )

    except RuntimeError as error:

        if "InvalidPermission.Duplicate" not in str(error):
            raise


ingress = security[APP_SG]["IpPermissions"]

if not any(
    permits_443(rule)
    and any(
        pair["GroupId"] == ALB_SG
        for pair in rule.get("UserIdGroupPairs", [])
    )
    for rule in ingress
):

    authorize(APP_SG, ALB_SG, "ingress")

print("APP INGRESS TCP 443 FROM ALB SG: READY")


egress = security[ALB_SG]["IpPermissionsEgress"]

if not any(
    permits_443(rule)
    and (
        any(
            pair["GroupId"] == APP_SG
            for pair in rule.get("UserIdGroupPairs", [])
        )
        or any(
            item["CidrIp"] == "0.0.0.0/0"
            for item in rule.get("IpRanges", [])
        )
    )
    for rule in egress
):

    authorize(ALB_SG, APP_SG, "egress")

print("ALB EGRESS TO APPLICATION HTTPS: READY")


print("\n===== 6. REGISTER HTTPS TARGETS =====")

existing = target_health(new_arn)

if set(existing) - set(apps):
    raise RuntimeError("Unexpected targets already registered")

if any(item["Port"] != 443 for item in existing.values()):
    raise RuntimeError("Unexpected target port")

targets = [
    {"Id": instance, "Port": 443}
    for instance in apps
]

aws(
    "elbv2", "register-targets",
    "--target-group-arn", new_arn,
    "--targets", json.dumps(targets)
)

print("HTTPS TARGETS REGISTERED")


print("\n===== 7. ENABLE ZERO-WEIGHT HTTPS VALIDATION =====")

planned_actions = [{
    "Type": "forward",
    "Order": 1,
    "ForwardConfig": {
        "TargetGroups": [
            {
                "TargetGroupArn": old_arn,
                "Weight": 100
            },
            {
                "TargetGroupArn": new_arn,
                "Weight": 0
            }
        ],
        "TargetGroupStickinessConfig": {
            "Enabled": False
        }
    }
}]

restore_actions = [{
    "Type": "forward",
    "Order": 1,
    "ForwardConfig": {
        "TargetGroups": current_groups,
        "TargetGroupStickinessConfig": {
            "Enabled": False
        }
    }
}]

(backup / "restore-actions.json").write_text(
    json.dumps(restore_actions, indent=4)
)

changed = False


def listener_actions():

    return aws(
        "elbv2", "describe-listeners",
        "--listener-arns", listener_arn
    )["Listeners"][0]["DefaultActions"]


def staged(actions):

    if len(actions) != 1 or actions[0]["Type"] != "forward":
        return False

    routing = actions[0].get("ForwardConfig", {})

    return {
        item["TargetGroupArn"]: item.get("Weight", 1)
        for item in routing.get("TargetGroups", [])
    } == {old_arn: 100, new_arn: 0}


try:

    if listener_actions() != original_actions:
        raise RuntimeError("Listener changed during deployment")

    if not staged(original_actions):

        changed = True

        aws(
            "elbv2", "modify-listener",
            "--listener-arn", listener_arn,
            "--default-actions", json.dumps(planned_actions)
        )

    print("HTTP TRAFFIC WEIGHT: 100")
    print("HTTPS TRAFFIC WEIGHT: 0")


    print("\n===== 8. VERIFY HTTPS TARGET HEALTH =====")

    deadline = time.monotonic() + 300

    previous = None

    while time.monotonic() < deadline:

        states = target_health(new_arn)

        if states != previous:
            print(json.dumps(states, indent=4))
            previous = states

        if set(states) == set(apps) and all(
            states[instance]["State"] == "healthy"
            and states[instance]["Port"] == 443
            for instance in apps
        ):
            break

        time.sleep(10)

    else:
        raise RuntimeError("HTTPS target health timeout")


    print("\n===== 9. VERIFY ORIGINAL HTTP TARGETS =====")

    current = target_health(old_arn)

    print(json.dumps(current, indent=4))

    if not all(
        current.get(instance, {}).get("State") == "healthy"
        for instance in apps
    ):
        raise RuntimeError("Original HTTP health verification failed")

    if not staged(listener_actions()):
        raise RuntimeError("Unexpected final listener configuration")


except Exception:

    if changed:

        print("Attempting listener rollback...")

        if staged(listener_actions()):

            aws(
                "elbv2", "modify-listener",
                "--listener-arn", listener_arn,
                "--default-actions", json.dumps(restore_actions)
            )

            print("ORIGINAL LISTENER RESTORED")

        else:
            print("Listener differs from staged configuration; inspect manually.")

    raise


print("\n===== 10. DISCOVER AUTO SCALING CONFIGURATION =====")

print(json.dumps({
    "AutoScalingGroup": asg["AutoScalingGroupName"],
    "MinSize": asg["MinSize"],
    "MaxSize": asg["MaxSize"],
    "DesiredCapacity": asg["DesiredCapacity"],
    "HealthCheckType": asg["HealthCheckType"],
    "HealthCheckGracePeriod": asg["HealthCheckGracePeriod"],
    "LaunchTemplate": asg.get("LaunchTemplate"),
    "TargetGroupARNs": asg["TargetGroupARNs"]
}, indent=4))


print("\n===== FINAL HTTPS VALIDATION =====")

print("ORIGINAL HTTP TARGETS: HEALTHY")
print("NEW HTTPS TARGETS: HEALTHY")
print("BACKEND HTTPS VALIDATION: SUCCESS")
print("PRODUCTION TRAFFIC: HTTP TARGET GROUP")
print("HTTPS CUTOVER: PENDING ASG AUTOMATION")
print("BACKUP:", backup)
