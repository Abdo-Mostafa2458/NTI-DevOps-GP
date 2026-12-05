import logging
import os

import psycopg
from dotenv import load_dotenv
from flask import Flask, jsonify, request
from psycopg_pool import PoolTimeout

load_dotenv()

from db import get_pool

logging.basicConfig(level=logging.INFO)
log = logging.getLogger(__name__)

app = Flask(__name__)


def ensure_notes_table(conn):
    conn.execute("""
        CREATE TABLE IF NOT EXISTS notes (
            id BIGSERIAL PRIMARY KEY,
            message TEXT NOT NULL,
            created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
        )
    """)


@app.get("/")
def index():
    return "Welcome to the Python App!"


@app.get("/healthz")
def healthz():
    return "OK", 200


@app.get("/db-check")
def db_check():
    try:
        with get_pool().connection(timeout=5) as conn:
            now = conn.execute("SELECT NOW()").fetchone()[0]
        return f"DB connection successful: {now}", 200
    except (psycopg.Error, PoolTimeout) as error:
        log.error("DB connection failed: %s", error)
        return "Database connection failed", 500


@app.post("/notes")
def create_note():
    data = request.get_json(silent=True)

    if not isinstance(data, dict):
        return jsonify(error="Expected JSON object"), 400

    message = data.get("message")

    if not isinstance(message, str) or not message.strip():
        return jsonify(error="Message is required"), 400

    if len(message) > 2000:
        return jsonify(error="Message is too long"), 400

    try:
        with get_pool().connection(timeout=5) as conn:
            ensure_notes_table(conn)

            row = conn.execute(
                """
                INSERT INTO notes (message)
                VALUES (%s)
                RETURNING id, message, created_at
                """,
                (message.strip(),),
            ).fetchone()

        return jsonify({
            "id": row[0],
            "message": row[1],
            "created_at": row[2].isoformat(),
        }), 201

    except (psycopg.Error, PoolTimeout) as error:
        log.error("Note creation failed: %s", error)
        return jsonify(error="Database operation failed"), 500


@app.get("/notes")
def list_notes():
    try:
        with get_pool().connection(timeout=5) as conn:
            ensure_notes_table(conn)

            rows = conn.execute(
                "SELECT id, message, created_at FROM notes ORDER BY id"
            ).fetchall()

        return jsonify([
            {
                "id": row[0],
                "message": row[1],
                "created_at": row[2].isoformat(),
            }
            for row in rows
        ]), 200

    except (psycopg.Error, PoolTimeout) as error:
        log.error("Notes retrieval failed: %s", error)
        return jsonify(error="Database operation failed"), 500


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "3000"))
    log.info("App is running on port %s", port)
    app.run(host="0.0.0.0", port=port)
