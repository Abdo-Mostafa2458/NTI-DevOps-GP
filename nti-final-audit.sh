#!/usr/bin/env bash
# NTI read-only final audit. Run from repository root.
# Output: ~/nti-result.txt. No apply, deploy, restart, terminate, or delete actions.
set -uo pipefail
REGION="${AWS_REGION:-eu-north-1}"
OUT="$HOME/nti-result.txt"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
exec > >(tee "$OUT") 2>&1
sec(){ printf '\n\n===== %s =====\n' "$1"; }
run(){ local n="$1"; shift; echo "--- $n ---"; "$@" 2>&1 || echo "[FAILED exit=$?]"; }
awsx(){ aws --region "$REGION" "$@"; }
echo "NTI FINAL AUDIT | $(date -Is) | $(hostname) | $PWD | $REGION"
sec "0 TOOLING AND REPOSITORY"
for x in aws terraform git docker ansible-playbook ansible-lint jq curl python3; do command -v "$x" || echo "$x MISSING"; done
run "Git status" git status --short --branch
run "Recent commits" git log -5 --oneline --decorate
run "Tags" git tag --list
run "Tracked files" git ls-files
for f in Dockerfile docker-compose.yml compose.yml DEPLOYMENT_GUIDE.md README.md .github/workflows terraform/environments/dev/main.tf ansible playbooks roles; do [[ -e "$f" ]] && echo "PRESENT $f" || echo "MISSING $f"; done
echo "--- Potential secret file paths only ---"
git ls-files | grep -Ei '(^|/)(\.env$|.*secret.*|.*credential.*|id_rsa|.*\.pem$)' || true
sec "1 TASK 1 DOCKER APP DATABASE CI"
if command -v docker >/dev/null; then
  run "Docker version" docker version
  if docker compose version >/dev/null 2>&1; then
    run "Compose validation" docker compose config --quiet
    run "Compose status" docker compose ps -a
  fi
  run "Local healthz :3000" curl --noproxy '*' -sS -i --max-time 8 http://127.0.0.1:3000/healthz
  run "Local db-check :3000" curl --noproxy '*' -sS -i --max-time 8 http://127.0.0.1:3000/db-check
  run "Docker containers" docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
else echo "Docker missing"; fi
find .github/workflows -maxdepth 1 -type f -print 2>/dev/null || echo "No GitHub workflows"
sec "2 TASK 2 AWS INFRASTRUCTURE"
if command -v aws >/dev/null; then
  run "Caller identity" awsx sts get-caller-identity
  run "VPCs" awsx ec2 describe-vpcs --filters Name=tag:Name,Values='nti*' --query 'Vpcs[].{Id:VpcId,CIDR:CidrBlock,State:State,Tags:Tags}' --output json
  run "Subnets" awsx ec2 describe-subnets --filters Name=tag:Name,Values='nti*' --query 'Subnets[].{Id:SubnetId,AZ:AvailabilityZone,CIDR:CidrBlock,Public:MapPublicIpOnLaunch}' --output table
  run "Security groups" awsx ec2 describe-security-groups --filters Name=tag:Name,Values='nti*' --query 'SecurityGroups[].{Id:GroupId,Name:GroupName,Ingress:IpPermissions[].{Protocol:IpProtocol,From:FromPort,To:ToPort,CIDRs:IpRanges[].CidrIp}}' --output json
  run "ALBs" awsx elbv2 describe-load-balancers --query 'LoadBalancers[].{Name:LoadBalancerName,DNS:DNSName,Scheme:Scheme,State:State.Code,AZs:AvailabilityZones[].ZoneName}' --output json
  awsx elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text > "$TMP/albs"
  while read -r a; do [[ -z "$a" || "$a" == None ]] && continue; run "Listeners $a" awsx elbv2 describe-listeners --load-balancer-arn "$a" --query 'Listeners[].{Port:Port,Protocol:Protocol,SSLPolicy:SslPolicy,Certs:Certificates[].CertificateArn,Actions:DefaultActions}' --output json; done < "$TMP/albs"
  run "Target groups" awsx elbv2 describe-target-groups --query 'TargetGroups[].{Name:TargetGroupName,Port:Port,Protocol:Protocol,HealthPort:HealthCheckPort,Path:HealthCheckPath,ARN:TargetGroupArn}' --output json
  awsx elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupArn' --output text > "$TMP/tgs"
  while read -r t; do [[ -z "$t" || "$t" == None ]] && continue; run "Target health $t" awsx elbv2 describe-target-health --target-group-arn "$t" --query 'TargetHealthDescriptions[].{Id:Target.Id,Port:Target.Port,State:TargetHealth.State,Reason:TargetHealth.Reason}' --output table; done < "$TMP/tgs"
  run "ASG" awsx autoscaling describe-auto-scaling-groups --auto-scaling-group-names nti-app-asg --query 'AutoScalingGroups[].{Name:AutoScalingGroupName,Min:MinSize,Desired:DesiredCapacity,Max:MaxSize,AZs:AvailabilityZones[].ZoneName,TGs:TargetGroupARNs,Instances:Instances[].{Id:InstanceId,State:LifecycleState,Health:HealthStatus}}' --output json
  run "Scaling policies" awsx autoscaling describe-policies --auto-scaling-group-name nti-app-asg --output json
  run "Launch template versions" awsx ec2 describe-launch-template-versions --launch-template-name nti-app-lt --query 'LaunchTemplateVersions[].{Version:VersionNumber,Default:DefaultVersion,Image:LaunchTemplateData.ImageId,Type:LaunchTemplateData.InstanceType}' --output table
  run "EC2 instances" awsx ec2 describe-instances --filters Name=tag:Name,Values='nti*' Name=instance-state-name,Values=running --query 'Reservations[].Instances[].{Id:InstanceId,AZ:Placement.AvailabilityZone,PrivateIP:PrivateIpAddress,PublicIP:PublicIpAddress,Profile:IamInstanceProfile.Arn}' --output table
  run "SSM managed instances" awsx ssm describe-instance-information --query 'InstanceInformationList[].{Id:InstanceId,Ping:PingStatus,Platform:PlatformName}' --output table
  run "Secret metadata only" awsx secretsmanager describe-secret --secret-id nti/dev/database --query '{Name:Name,RotationEnabled:RotationEnabled,LastChanged:LastChangedDate}' --output json
  run "ECR repository" awsx ecr describe-repositories --repository-names nti-flask-app --query 'repositories[].{Name:repositoryName,URI:repositoryUri,Scan:imageScanningConfiguration.scanOnPush}' --output json
  run "RDS inventory if applicable" awsx rds describe-db-instances --query 'DBInstances[].{Id:DBInstanceIdentifier,Status:DBInstanceStatus,Public:PubliclyAccessible,MultiAZ:MultiAZ,Encrypted:StorageEncrypted}' --output table
else echo "AWS CLI missing"; fi
sec "3 TERRAFORM STATE VALIDATION AND PLAN"
if [[ -d terraform/environments/dev ]] && command -v terraform >/dev/null; then
  ( cd terraform/environments/dev || exit
    run "Terraform version" terraform version
    run "Terraform fmt" terraform fmt -check -recursive ../..
    run "Terraform validate" terraform validate -no-color
    run "Workspace" terraform workspace show
    run "State list" terraform state list
    echo "--- Read-only Terraform plan (no apply) ---"
    terraform plan -no-color -detailed-exitcode
    plan_rc=$?
    echo "PLAN_EXIT=$plan_rc (0 no changes, 1 error, 2 proposed changes)"
  )
else echo "Terraform folder or binary missing"; fi
sec "4 TASK 3 SSM REMOTE AUDIT"
if command -v aws >/dev/null; then
  awsx autoscaling describe-auto-scaling-groups --auto-scaling-group-names nti-app-asg --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text > "$TMP/ids" 2>/dev/null || true
  while read -r id; do
    [[ -z "$id" || "$id" == None ]] && continue
    echo "--- INSTANCE $id ---"
    cat > "$TMP/remote.sh" <<'REMOTE'
set +e
echo "HOST=$(hostname)"
echo "READY=$(test -f /var/lib/nti-ready && echo yes || echo no) FAILED=$(test -f /var/lib/nti-failed && echo yes || echo no)"
for s in nginx docker ssh; do echo "$s=$(systemctl is-active $s 2>&1)"; done
echo "DOCKER"; docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>&1
echo "NGINX"; nginx -t 2>&1
nginx -T 2>&1 | grep -E 'listen |server_name|proxy_pass|return 30[1278]|ssl_protocols|ssl_certificate|Strict-Transport-Security|X-Content-Type-Options|X-Frame-Options|Referrer-Policy|Permissions-Policy' | head -90
for scheme in http https; do for p in / /healthz /db-check /notes; do printf "$scheme $p "; curl --noproxy '*' -k -sS -o /dev/null -w '%{http_code}\n' --max-time 8 "$scheme://127.0.0.1$p" 2>&1; done; done
echo "CERT"; if test -f /etc/nginx/nti-ssl/nti.crt; then openssl x509 -in /etc/nginx/nti-ssl/nti.crt -noout -subject -dates -fingerprint -sha256; stat -c '%n mode=%a owner=%U:%G' /etc/nginx/nti-ssl/nti.crt /etc/nginx/nti-ssl/nti.key; else echo CERT_MISSING; fi
echo "SSH"; sshd -T 2>/dev/null | grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) ' || true
echo "FIREWALL"; nft list table inet nti_host_filter 2>&1
echo "TIME"; timedatectl status 2>&1 | head -15
echo "BACKUP_TIMER"; systemctl is-active nti-db-backup.timer 2>&1
echo "BOOT LOG"; tail -20 /var/log/cloud-init-output.log 2>/dev/null
REMOTE
    PARAMS="$(python3 -c 'import json,sys;print(json.dumps({"commands":[sys.stdin.read()]}))' < "$TMP/remote.sh")"
    cid="$(awsx ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript --parameters "$PARAMS" --timeout-seconds 60 --comment 'NTI read-only audit' --query Command.CommandId --output text 2>&1)"
    echo "SSM_COMMAND=$cid"
    if [[ "$cid" == *An\ error* || "$cid" == None ]]; then continue; fi
    for n in $(seq 1 18); do
      st="$(awsx ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query Status --output text 2>/dev/null || true)"
      case "$st" in Success|Failed|TimedOut|Cancelled) break;; esac
      sleep 5
    done
    awsx ssm get-command-invocation --command-id "$cid" --instance-id "$id" --query '{Status:Status,Code:ResponseCode,Stdout:StandardOutputContent,Stderr:StandardErrorContent}' --output json 2>&1 |
      sed -E 's/(DB_PASSWORD|PASSWORD|SECRET_ACCESS_KEY)[=:][^ ,"}]+/\1=[REDACTED]/Ig'
  done < "$TMP/ids"
fi
sec "5 ANSIBLE SOURCE REVIEW"
find . -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.j2' \) -not -path './.git/*' -not -path './.terraform/*' -print 2>/dev/null | sort | head -250
if command -v ansible-playbook >/dev/null; then
  while IFS= read -r f; do echo "--- syntax: $f"; ansible-playbook --syntax-check "$f" 2>&1 || true; done < <(find . -type f \( -name '*.yml' -o -name '*.yaml' \) -not -path './.git/*' -not -path './.terraform/*' -print 2>/dev/null)
fi
command -v ansible-lint >/dev/null && run "Ansible lint" ansible-lint || echo "ansible-lint missing"
grep -RInE 'template:|notify:|handlers:|no_log:|secretsmanager|nftables|PermitRootLogin|PasswordAuthentication|ssl_protocols|Strict-Transport-Security|backup|restore|serial:|docker_container|restart_policy|log_options|return 30[1278]' ansible playbooks roles terraform 2>/dev/null | head -300 || true
sec "6 SECURITY AND SUBMISSION EVIDENCE"
if command -v aws >/dev/null; then
  run "Public IPs on running NTI instances" awsx ec2 describe-instances --filters Name=tag:Name,Values='nti*' Name=instance-state-name,Values=running --query 'Reservations[].Instances[?PublicIpAddress!=`null`].{Id:InstanceId,PublicIP:PublicIpAddress}' --output table
  run "NTI S3 bucket names" awsx s3api list-buckets --query 'Buckets[?contains(Name, `nti`)].Name' --output table
fi
for f in .env .env.prod terraform.tfstate terraform.tfstate.backup; do [[ -e "$f" ]] && stat -c "$f exists mode=%a size=%s" "$f"; done
sec "7 COMPLETED"
echo "Read-only audit completed: $(date -Is)"
echo "Full report saved to: $OUT"
echo "No AWS resources or application services were modified."
