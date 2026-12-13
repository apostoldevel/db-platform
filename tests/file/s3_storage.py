"""Run on a disposable initialized database and a disposable path-style S3 bucket.

PG* selects the superuser test connection. S3_TEST_ENDPOINT is the bucket URL
and S3_TEST_ACCESS_KEY/S3_TEST_SECRET_KEY are its credentials. Changes to the
database roll back. The bucket receives two objects under a unique prefix.
"""

import hashlib
import os
import uuid
from urllib.request import Request, urlopen

import psycopg


def run(db):
    endpoint = os.environ["S3_TEST_ENDPOINT"]
    payload = bytes(range(256))
    digest = hashlib.sha256(payload).hexdigest()
    path = f"/{uuid.uuid4().hex}/"

    def scalar(query, *args):
        return db.execute(query, args).fetchone()[0]

    def identity(role):
        db.execute("RESET SESSION AUTHORIZATION")
        db.execute(psycopg.sql.SQL("SET LOCAL SESSION AUTHORIZATION {}").format(
            psycopg.sql.Identifier(role)
        ))

    identity("kernel")
    for key, value in {
        "Endpoint": endpoint, "Region": "us-east-1",
        "AccessKey": os.environ["S3_TEST_ACCESS_KEY"], "SecretKey": os.environ["S3_TEST_SECRET_KEY"],
    }.items():
        scalar("SELECT RegSetValueString('CURRENT_CONFIG', %s, %s, %s)", r"CONFIG\S3", key, value)

    scalar("SELECT RegSetValueString('CURRENT_CONFIG', %s, 'PGFileRoot', '/files')", r"CONFIG\File")

    owner, reader = [
        scalar("SELECT CreateUser(%s, %s, %s)", uuid.uuid4().hex, uuid.uuid4().hex, label)
        for label in ("Storage owner", "Storage reader")
    ]
    for kind, name in [("-", "inline.bin"), ("l", "hé +%#.bin")]:
        identity("kernel")
        file_id = scalar(
            "INSERT INTO db.file(owner,type,level,path,name,data,hash,mask) "
            "VALUES (%s,%s,1,%s,%s,%s,%s,B'110000000') RETURNING id",
            owner, kind, path, name, payload if kind == "-" else b"https://source.invalid/file", digest,
        )
        def as_user(user):
            identity("kernel")
            scalar("SELECT SetCurrentUserId(%s)", user)
            identity("admin")

        as_user(reader)
        assert scalar("SELECT PutFileToS3(%s)", file_id) is None
        assert scalar("SELECT api.get_file_s3_url(%s)", file_id) is None
        as_user(owner)
        assert scalar("SELECT api.get_file_s3_url(%s)", file_id) is None
        if kind == "l":
            assert scalar("SELECT PutFileToS3(%s)", file_id) is None
            assert not scalar("SELECT has_function_privilege(current_user, "
                              "'api.confirm_file_prepared(uuid,text,bigint,text,text)', 'execute')")
            identity("apibot")
            try:
                with db.transaction():
                    scalar("SELECT api.confirm_file_prepared(%s,%s,%s,%s,%s)",
                           file_id, "/other" + path + name, len(payload), digest, "application/octet-stream")
            except psycopg.errors.RaiseException:
                pass
            else:
                raise AssertionError("Unexpected preparation root accepted")
            scalar("SELECT api.confirm_file_prepared(%s,%s,%s,%s,%s)",
                   file_id, "/files" + path + name, len(payload), digest, "application/octet-stream")
            as_user(owner)

        job = scalar("SELECT PutFileToS3(%s, pDone => 'api.file_s3_done')", file_id)
        assert job
        identity("kernel")
        resource, headers, body = db.execute(
            "SELECT resource, headers, content FROM http.request WHERE id=%s", (job,)
        ).fetchone()
        if kind == "l":
            assert "x-attache-file" in headers and body is None
            other = scalar("SELECT http.fetch(%s, 'PUT', %s::jsonb, NULL::bytea)",
                           resource, psycopg.types.json.Jsonb(headers))
            identity("apibot")
            lookup = "SELECT relative_path,resource,headers,sha256 FROM http.get_s3_attachment(%s)"
            assert db.execute(lookup, (other,)).fetchone() is None
            attachment = db.execute(lookup, (job,)).fetchone()
            assert db.execute(lookup, (job,)).fetchone() == attachment
            relative_path, resource, headers, stored_hash = attachment
            assert relative_path == path[1:] + name and stored_hash == digest
            assert "x-attache-file" not in headers
            body = payload
        with urlopen(Request(resource, data=body, headers=headers, method="PUT"), timeout=10) as response:
            assert response.status == 200
        def stored_file():
            identity("kernel")
            return db.execute("SELECT type, data FROM db.file WHERE id=%s", (file_id,)).fetchone()

        original = stored_file()
        identity("apibot")
        scalar("SELECT api.file_s3_done(%s)", job)
        assert stored_file() == original
        with db.transaction(force_rollback=True):
            identity("admin")
            scalar("SELECT http.create_response(%s,200,'OK','{}'::jsonb)", job)
            identity("apibot")
            scalar("SELECT api.file_s3_done(%s)", job)
            assert stored_file() == original
        with db.transaction(force_rollback=True):
            identity("apibot")
            scalar("SELECT http.create_response(%s,403,'Forbidden','{}'::jsonb)", job)
            scalar("SELECT api.file_s3_done(%s)", job)
            assert stored_file() == original
        with db.transaction(force_rollback=True):
            identity("kernel")
            new_data = b"changed" if kind == "-" else b"https://source.invalid/new"
            db.execute("UPDATE db.file SET data=%s WHERE id=%s", (new_data, file_id))
            identity("apibot")
            scalar("SELECT http.create_response(%s,200,'OK','{}'::jsonb)", job)
            scalar("SELECT api.file_s3_done(%s)", job)
            assert stored_file() == (kind, new_data)
        identity("apibot")
        if kind == "-":
            scalar("SELECT http.create_response(%s,200,'OK','{}'::jsonb)", job)
            scalar("SELECT api.file_s3_done(%s)", job)
        else:
            scalar("SELECT api.file_s3_done(%s) FROM "
                   "http.try_create_response(%s,200,'OK','{}'::jsonb) AS t(ok) WHERE t.ok", job, job)
        assert stored_file() == ("s", endpoint.encode())
        identity("apibot")
        scalar("SELECT api.file_s3_done(%s)", job)
        assert stored_file() == ("s", endpoint.encode())
        assert not db.execute("SELECT * FROM http.get_s3_attachment(%s)", (job,)).fetchall()
        identity("kernel")
        db.execute("DELETE FROM http.request WHERE id=%s", (job,))
        as_user(reader)
        assert scalar("SELECT api.get_file_s3_url(%s)", file_id) is None
        as_user(owner)
        assert scalar("SELECT api.get_file_s3_url(%s)", uuid.uuid4()) is None
        for lifetime in (0, 604801, None):
            try:
                with db.transaction():
                    scalar("SELECT api.get_file_s3_url(%s,%s)", file_id, lifetime)
            except psycopg.errors.InvalidParameterValue:
                pass
            else:
                raise AssertionError("Invalid lifetime accepted")
        url = scalar("SELECT api.get_file_s3_url(%s,604800)", file_id)
        with urlopen(url, timeout=10) as response:
            assert response.status == 200 and response.read() == payload
        identity("kernel")
        db.execute("UPDATE db.file SET data='different'::bytea WHERE id=%s", (file_id,))
        assert scalar("SELECT api.get_file_s3_url(%s)", file_id) is None
        db.execute("UPDATE db.file SET name=%s WHERE id=%s", (uuid.uuid4().hex, file_id))
        replacement = scalar(
            "INSERT INTO db.file(owner,type,level,path,name,data,mask) "
            "VALUES (%s,'s',1,%s,%s,%s,B'110000000') RETURNING id",
            owner, path, name, endpoint.encode(),
        )
        as_user(owner)
        assert scalar("SELECT api.get_file_s3_url(%s)", replacement) is None
        print(f"{kind} path-style PUT 200, owner GET 200, bytes match, reader declined")


if __name__ == "__main__":
    with psycopg.connect("") as db, db.transaction(force_rollback=True):
        run(db)
