
import base64
import json
import subprocess
import time
from pathlib import Path

REGION = "eu-north-1"
INSTANCE = "i-03bb07e3ac70e5d95"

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

    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip())

    return json.loads(result.stdout) if result.stdout.strip() else {}


identity = aws("sts", "get-caller-identity")
account = identity["Account"]

if account != "155980438968":
    raise RuntimeError("Unexpected AWS account")

bucket = f"nti-devops-gp-db-backup-{account}-{REGION}"

print("\n===== 3. CREATE PRIVATE S3 BUCKET =====")

try:

    aws(
        "s3api", "head-bucket",
        "--bucket", bucket,
        "--expected-bucket-owner", account
    )

    print("Existing backup bucket found.")

except RuntimeError as error:

    if not any(x in str(error) for x in ("404", "Not Found", "NoSuchBucket")):
        raise

    aws(
        "s3api", "create-bucket",
        "--bucket", bucket,
        "--region", REGION,
        "--create-bucket-configuration",
        f"LocationConstraint={REGION}"
    )

    print("Backup bucket created.")


def configure_bucket(operation, *args):
    return aws(
        "s3api", operation,
        "--bucket", bucket,
        "--expected-bucket-owner", account,
        *args
    )


configure_bucket(
    "put-public-access-block",
    "--public-access-block-configuration",
    json.dumps({
        "BlockPublicAcls": True,
        "IgnorePublicAcls": True,
        "BlockPublicPolicy": True,
        "RestrictPublicBuckets": True
    })
)

configure_bucket(
    "put-bucket-encryption",
    "--server-side-encryption-configuration",
    json.dumps({
        "Rules": [{
            "ApplyServerSideEncryptionByDefault": {
                "SSEAlgorithm": "AES256"
            }
        }]
    })
)

configure_bucket(
    "put-bucket-lifecycle-configuration",
    "--lifecycle-configuration",
    json.dumps({
        "Rules": [{
            "ID": "NTI-Backup-Retention",
            "Status": "Enabled",
            "Filter": {"Prefix": "backups/postgresql/"},
            "Expiration": {"Days": 30},
            "AbortIncompleteMultipartUpload": {
                "DaysAfterInitiation": 1
            }
        }]
    })
)

print(f"BUCKET: {bucket}")
print("PUBLIC ACCESS: BLOCKED")
print("ENCRYPTION: AES256")
print("RETENTION: 30 DAYS")

print("\n===== 4. CONFIGURE DATABASE IAM PERMISSIONS =====")

instances = aws(
    "ec2", "describe-instances",
    "--instance-ids", INSTANCE
)

instance = instances["Reservations"][0]["Instances"][0]

profile = instance["IamInstanceProfile"]["Arn"].split("/")[-1]

role = aws(
    "iam", "get-instance-profile",
    "--instance-profile-name", profile
)["InstanceProfile"]["Roles"][0]["RoleName"]

policy = {
    "Version": "2012-10-17",
    "Statement": [{
        "Effect": "Allow",
        "Action": [
            "s3:PutObject",
            "s3:GetObject",
            "s3:AbortMultipartUpload",
            "s3:ListMultipartUploadParts"
        ],
        "Resource": f"arn:aws:s3:::{bucket}/backups/postgresql/*",
        "Condition": {
            "ArnEquals": {
                "ec2:SourceInstanceArn":
                    f"arn:aws:ec2:{REGION}:{account}:instance/{INSTANCE}"
            }
        }
    }]
}

aws(
    "iam", "put-role-policy",
    "--role-name", role,
    "--policy-name", "NTI-PostgreSQL-S3-Backup",
    "--policy-document", json.dumps(policy)
)

print(f"DATABASE IAM ROLE: {role}")
print("BACKUP PERMISSIONS: CONFIGURED")

print("\n===== 5. DEPLOY BACKUP USING ANSIBLE =====")

playbook = Path("ansible/playbooks/nti-db-backup.yml")

encoded = base64.b64encode(playbook.read_bytes()).decode()

variables = json.dumps({
    "backup_bucket": bucket,
    "backup_account": account
})

remote = (
    "set -eu\n"
    "export ANSIBLE_NOCOLOR=1\n"
    "umask 077\n"
    "mkdir -p /opt/nti/ansible\n"
    f"printf '%s' '{encoded}' | base64 -d > "
    "/opt/nti/ansible/nti-db-backup.yml\n"
    "cd /opt/nti/ansible\n"
    "ansible-playbook -i localhost, nti-db-backup.yml --syntax-check\n"
    "ansible-playbook -i localhost, -c local "
    f"nti-db-backup.yml -e '{variables}'\n"
)

response = aws(
    "ssm", "send-command",
    "--instance-ids", INSTANCE,
    "--document-name", "AWS-RunShellScript",
    "--comment", "NTI Automated PostgreSQL Backup",
    "--timeout-seconds", "120",
    "--parameters", json.dumps({
        "commands": [remote],
        "executionTimeout": ["900"]
    })
)

command_id = response["Command"]["CommandId"]

print(f"COMMAND ID: {command_id}")

deadline = time.monotonic() + 1000
previous = None

while time.monotonic() < deadline:

    try:

        result = aws(
            "ssm", "get-command-invocation",
            "--command-id", command_id,
            "--instance-id", INSTANCE
        )

    except (RuntimeError, subprocess.TimeoutExpired) as error:

        print(f"Waiting for AWS: {error}")
        time.sleep(10)
        continue

    status = result["Status"]

    if status != previous:
        print(f"SSM STATUS: {status}")
        previous = status

    if status in ("Success", "Failed", "Cancelled", "TimedOut"):

        print(result.get("StandardOutputContent", ""))
        print(result.get("StandardErrorContent", ""))

        if status != "Success":
            raise RuntimeError("Backup deployment failed")

        break

    time.sleep(10)

else:

    raise RuntimeError("SSM execution timeout")


print("\n===== 6. VERIFY S3 BACKUP OBJECT =====")

objects = configure_bucket(
    "list-objects-v2",
    "--prefix", "backups/postgresql/"
).get("Contents", [])

if not objects:
    raise RuntimeError("No backup objects found")

latest = max(objects, key=lambda item: item["LastModified"])

metadata = configure_bucket(
    "head-object",
    "--key", latest["Key"]
)

print(json.dumps({
    "Bucket": bucket,
    "Backup": latest["Key"],
    "Size": metadata["ContentLength"],
    "Encryption": metadata.get("ServerSideEncryption"),
    "LastModified": metadata["LastModified"],
    "SHA256": metadata["Metadata"].get("sha256")
}, indent=4))

print("\n===== DATABASE BACKUP DEPLOYMENT SUCCESSFUL =====")
