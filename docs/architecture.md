# NTI DevOps Graduation Project
## AWS Infrastructure Architecture

### Architecture Diagram

```mermaid
flowchart TB
    U["Internet Users"]
    ALB["AWS Application Load Balancer"]
    HTTP["HTTP Listener :80"]
    HTTPS["HTTPS Listener :443"]
    TG["HTTP Target Group :80"]
    TGH["HTTPS Target Group :443"]

    subgraph VPC["AWS VPC - 10.20.0.0/16"]
        subgraph PUBLIC["Public Subnets"]
            ALB
        end

        subgraph PRIVATE["Private Subnets"]
            ASG["EC2 Auto Scaling Group"]
            APP1["Application EC2 - AZ A"]
            APP2["Application EC2 - AZ B"]
            DB["PostgreSQL Database EC2"]
        end

        SG["Security Groups"]
        IAM["IAM Role and Instance Profile"]
        SM["AWS Secrets Manager"]
        SSM["AWS Systems Manager"]
        S3["S3 VPC Endpoint"]
    end

    U --> ALB
    ALB --> HTTP
    ALB --> HTTPS
    HTTP --> TG
    HTTPS --> TGH
    TG --> ASG
    TGH --> ASG
    ASG --> APP1
    ASG --> APP2
    APP1 --> DB
    APP2 --> DB
    APP1 --> SM
    APP2 --> SM
    APP1 --> SSM
    APP2 --> SSM
    IAM --> APP1
    IAM --> APP2
    SG -.-> ALB
    SG -.-> ASG
    SG -.-> DB
    APP1 -.-> S3
    APP2 -.-> S3
```

### AWS Resource Justification

| AWS Resource | Purpose |
|---|---|
| VPC | Isolated network environment |
| Public Subnets | Host the internet-facing load balancer |
| Private Subnets | Host application and database infrastructure |
| Internet Gateway | Internet connectivity for public subnets |
| Application Load Balancer | Distributes incoming application traffic |
| HTTP Listener | Temporary HTTP delivery endpoint |
| HTTPS Listener | Retained TLS-enabled endpoint |
| Target Groups | Route traffic to application instances |
| EC2 Instances | Run the Flask application |
| Auto Scaling Group | Maintains application instance capacity |
| Launch Template | Defines EC2 launch configuration |
| PostgreSQL on EC2 | Persistent relational database |
| Security Groups | Restrict network traffic between tiers |
| IAM Role | Provides application instances with AWS permissions |
| Secrets Manager | Stores database credentials |
| Systems Manager | Supports remote instance management |
| S3 VPC Endpoint | Provides private S3 connectivity |

### Network Design

- VPC CIDR: 10.20.0.0/16
- Public subnet A: 10.20.1.0/24
- Public subnet B: 10.20.3.0/24
- Private subnet A: 10.20.2.0/24
- Private subnet B: 10.20.4.0/24
- Application instances run in private subnets.
- The load balancer is deployed in public subnets.

### Application Delivery

Public DNS:
http://nti-alb-812618985.eu-north-1.elb.amazonaws.com

HTTP is used temporarily for project demonstration.
HTTPS infrastructure remains provisioned.

### Security

- Database credentials are retrieved from AWS Secrets Manager.
- EC2 instances use an IAM instance profile.
- Application and database access is controlled through Security Groups.
- EC2 instances are deployed in private subnets.
