# Deployment Guide – NTI DevOps Graduation Project

## 1. Prerequisites

- Linux environment (RHEL 9 recommended).
- Docker Engine.
- Docker Compose Plugin.
- Git.
- Internet connectivity.

## 2. Environment Configuration

Clone the repository:

```bash
git clone https://github.com/Abdo-Mostafa2458/NTI-DevOps-GP.git
cd NTI-DevOps-GP
```

Create the environment file:

```bash
cp .env.example .env
```

Edit `.env` and configure:

- PORT=3000
- DB_HOST=db
- DB_PORT=5432
- DB_USER=appuser
- DB_PASSWORD=<your-strong-password>
- DB_NAME=appdb

Protect the environment file:

```bash
chmod 600 .env
```

Never commit `.env` or expose database credentials.

## 3. Build and Run the Full Stack

Validate the Compose configuration:

```bash
sudo docker compose config --quiet
```

Build and start the application and PostgreSQL:

```bash
sudo docker compose up -d --build
```

Check service status:

```bash
sudo docker compose ps
```

Both containers should become healthy.

## 4. Application Endpoints

| Method | Endpoint | Purpose |
|--------|----------|---------|
| GET | / | Application welcome page |
| GET | /healthz | Application health check |
| GET | /db-check | Database connectivity check |
| POST | /notes | Create a database note |
| GET | /notes | Retrieve database notes |

The application is available at:

http://localhost:3000

## 5. Health Check Verification

Application health:

```bash
curl -i http://localhost:3000/healthz
```

Expected: HTTP 200.

Database connectivity:

```bash
curl -i http://localhost:3000/db-check
```

Expected: HTTP 200 when PostgreSQL is available.

### Health Check Strategy

- Load Balancer: /healthz
- Container Health Check: /healthz
- Database Monitoring: /db-check

The application health endpoint is independent of database availability.
This prevents a temporary database outage from making every application
instance appear unhealthy to the Load Balancer.

## 6. Database Failure and Recovery Test

Stop PostgreSQL:

```bash
sudo docker compose stop db
```

Check application health:

```bash
curl -i http://localhost:3000/healthz
```

Expected: HTTP 200.

Check database connectivity:

```bash
curl -i http://localhost:3000/db-check
```

Expected: HTTP 500.

Restart PostgreSQL:

```bash
sudo docker compose start db
```

Wait until the database becomes healthy:

```bash
sudo docker compose ps
```

Test database connectivity again:

```bash
curl -i http://localhost:3000/db-check
```

Expected: HTTP 200 without restarting the application container.

## 7. Database Persistence Verification

Create a test note:

```bash
curl -i -X POST http://localhost:3000/notes \
-H "Content-Type: application/json" \
-d '{"message":"NTI DevOps Persistence Test"}'
```

Read the stored notes:

```bash
curl -i http://localhost:3000/notes
```

Remove containers while preserving the named volume:

```bash
sudo docker compose down
```

Recreate the stack:

```bash
sudo docker compose up -d
```

Read the notes again:

```bash
curl -i http://localhost:3000/notes
```

The previously stored note should still exist.

**Important:** Do not use `docker compose down -v` during this test.
The `-v` option removes named volumes and deletes the persisted database data.

## 8. Stop the Application

To stop and remove containers while preserving database data:

```bash
sudo docker compose down
```

To start the stack again:

```bash
sudo docker compose up -d
```

## 9. Security Notes

- Never commit `.env`.
- Never store passwords inside Dockerfile.
- Use environment variables for configuration.
- Run the application as a non-root user.
- PostgreSQL is not published on a host port.
- The notes endpoints are intended for local project testing.
  Add authentication and authorization before public production exposure.
