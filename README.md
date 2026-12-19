# NTI DevOps Graduation Project

A complete DevOps project demonstrating application containerization, AWS infrastructure provisioning, and configuration automation using Docker, Terraform, and Ansible.

**Repository:** [NTI-DevOps-GP](https://github.com/Abdo-Mostafa2458/NTI-DevOps-GP)

**Branch:** feat/terraform-iac

**AWS Region:** eu-north-1

**Live Application:** http://nti-alb-812618985.eu-north-1.elb.amazonaws.com

---

## Project Overview

| Task | Description | Technologies |
|---|---|---|
| Task 1 | Flask application, PostgreSQL integration, Docker containerization and CI | Python, Flask, PostgreSQL, Docker |
| Task 2 | AWS infrastructure provisioning | Terraform, AWS, EC2, ALB, ASG, IAM |
| Task 3 | Server configuration and automation | Ansible, NGINX, PostgreSQL, SSM |

## Architecture

See the complete architecture diagram and AWS resource justification:

[Architecture Documentation](docs/architecture.md)

![Application Screenshot](docs/screenshots/application-running.png)

### Additional Project Screenshot

![Additional Project Screenshot](docs/screenshots/additional-project-screenshot.png)

---

## TASK 1 – Application and Docker

### Prerequisites
- Git
- Docker Engine
- Docker Compose

### Clone the repository

```bash
git clone https://github.com/Abdo-Mostafa2458/NTI-DevOps-GP.git
cd NTI-DevOps-GP
```

### Configure environment

```bash
cp .env.example .env
```

Edit `.env` with your local PostgreSQL settings. Use the variable names provided in `.env.example`. Never commit this file.

### Build and run

```bash
docker compose config
docker compose up -d --build
docker compose ps
```

### Test application endpoints

```bash
curl -i http://localhost:3000/
curl -i http://localhost:3000/healthz
curl -i http://localhost:3000/db-check
```

Use the port configured in Docker Compose if it differs from 3000.

Expected results:
- Application responds successfully.
- `/healthz` returns HTTP 200.
- `/db-check` returns HTTP 200 when PostgreSQL is available.

### Test Notes API

```bash
curl -i -X POST http://localhost:3000/notes \
-H "Content-Type: application/json" \
-d '{"message":"NTI test"}'

curl -i http://localhost:3000/notes
```

### Test database recovery and persistence

```bash
docker compose stop db
curl -i http://localhost:3000/db-check

docker compose start db
docker compose ps
curl -i http://localhost:3000/db-check
```

For persistence, create a note, then run:

```bash
docker compose down
docker compose up -d
curl -i http://localhost:3000/notes
```

Do not use `docker compose down -v`, because it removes named volumes.

---

## TASK 2 – AWS Infrastructure with Terraform

Terraform project structure:

```text
terraform/
├── bootstrap/
├── environments/
│   └── dev/
└── modules/
    ├── networking/
    ├── security/
    ├── alb/
    ├── compute/
    └── iam/
```

### Verify AWS authentication

```bash
aws sts get-caller-identity
aws configure get region
```

Expected AWS region: `eu-north-1`.

### Initialize and validate Terraform

```bash
terraform -chdir=terraform/environments/dev init

terraform -chdir=terraform/environments/dev fmt -check -recursive

terraform -chdir=terraform/environments/dev validate

terraform -chdir=terraform/environments/dev plan
```

Always review the plan before applying changes.

### Inspect deployed resources

```bash
terraform -chdir=terraform/environments/dev state list

aws autoscaling describe-auto-scaling-groups \
--auto-scaling-group-names nti-app-asg

aws elbv2 describe-load-balancers \
--names nti-alb
```

To inspect target health:

```bash
aws elbv2 describe-target-health \
--target-group-arn YOUR_TARGET_GROUP_ARN
```

### Implemented infrastructure

| Resource | Purpose |
|---|---|
| VPC | Isolated AWS network |
| Public Subnets | Host the load balancer |
| Private Subnets | Host application and database infrastructure |
| Internet Gateway | Public network connectivity |
| Application Load Balancer | Distributes incoming traffic |
| EC2 | Runs the application |
| Auto Scaling Group | Maintains application capacity |
| Launch Template | Defines EC2 configuration |
| Security Groups | Controls network access |
| IAM | Provides controlled AWS permissions |
| Secrets Manager | Stores database credentials |
| Systems Manager | Remote instance management |
| S3 VPC Endpoint | Private S3 connectivity |

### Network configuration

- VPC: `10.20.0.0/16`
- Public subnet A: `10.20.1.0/24`
- Public subnet B: `10.20.3.0/24`
- Private subnet A: `10.20.2.0/24`
- Private subnet B: `10.20.4.0/24`

Recorded Auto Scaling configuration:
- Minimum: 2 instances
- Desired: 2 instances
- Maximum: 4 instances

The database is hosted on EC2 using PostgreSQL.

Recorded final Terraform verification reported no infrastructure changes and two healthy InService application instances. These are historical verification results, not a guarantee of current AWS status.

**Safety:** `terraform plan` is read-only. `terraform apply` modifies AWS resources, and `terraform destroy` removes resources. Never execute either without reviewing and approving the plan.

---

## TASK 3 – Ansible Automation

### Install Ansible requirements

```bash
ansible-playbook --version

ansible-galaxy collection install \
-r ansible/requirements.yml
```

### Validate all playbooks

```bash
for p in ansible/playbooks/*.yml; do
    echo "Checking $p"
    ansible-playbook --syntax-check "$p" || exit 1
done
```

Syntax checking validates playbook structure but does not deploy changes.

### Verify AWS inventory

```bash
ansible-inventory \
-i ansible/inventories/aws_ec2.yml --graph
```

This requires valid AWS credentials and the required Ansible collections.

### Available automation

| Playbook | Purpose |
|---|---|
| configure_database.yml | Database configuration |
| nti-db-backup.yml | PostgreSQL backup |
| nti-docker-migration.yml | Docker migration |
| nti-nginx-tls.yml | NGINX TLS configuration |
| nti-postgresql-hardening.yml | PostgreSQL security |
| nti-security-hardening.yml | Host security hardening |
| nti-ssm-local-bootstrap.yml | Systems Manager bootstrap |

### Inspect authorized application servers

```bash
systemctl status docker
systemctl status nginx
docker ps
nginx -t
```

Review each playbook before execution. Run only against authorized targets.

Database backup and restore should be verified through an actual backup/restore run; playbook availability alone does not prove successful restoration.

---

## Live Application Testing

**Public Application URL:**

http://nti-alb-812618985.eu-north-1.elb.amazonaws.com

| Endpoint | Purpose |
|---|---|
| `/` | Application home |
| `/healthz` | Application health |
| `/db-check` | Database connectivity |
| `/notes` | Notes API |

Test using:

```bash
curl -i http://nti-alb-812618985.eu-north-1.elb.amazonaws.com/

curl -i http://nti-alb-812618985.eu-north-1.elb.amazonaws.com/healthz

curl -i http://nti-alb-812618985.eu-north-1.elb.amazonaws.com/db-check
```

HTTP is temporarily enabled because a custom domain and publicly trusted certificate are not configured. HTTPS listener infrastructure remains provisioned.

Do not send sensitive information over the HTTP demonstration endpoint.

---

## Repository Structure

```text
NTI-DevOps-GP/
├── ansible/
│   ├── inventories/
│   ├── playbooks/
│   ├── roles/
│   └── scripts/
├── terraform/
│   ├── bootstrap/
│   ├── environments/
│   └── modules/
├── docs/
│   ├── architecture.md
│   └── screenshots/
├── app.py
├── db.py
├── Dockerfile
├── compose.yaml
├── requirements.txt
├── .env.example
├── DEPLOYMENT_GUIDE.md
└── README.md
```

## Security and Cost Considerations

- Never commit `.env`, credentials, private keys, Terraform state or plan files.
- Use IAM roles and AWS Secrets Manager.
- AWS EC2, ALB, EBS and networking resources may generate charges.
- Review AWS billing and clean up resources through an approved Terraform plan.

## Documentation and Evidence

- [AWS Architecture Diagram](docs/architecture.md)
- [Application Screenshot](docs/screenshots/application-running.png)
- [Deployment Guide](DEPLOYMENT_GUIDE.md)
- [GitHub Repository](https://github.com/Abdo-Mostafa2458/NTI-DevOps-GP)

---

**NTI DevOps Graduation Project**

**Branch:** `feat/terraform-iac`
