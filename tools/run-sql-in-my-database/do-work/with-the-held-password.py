#!/usr/bin/env python3
# tools/run-sql-in-my-database/do-work/with-the-held-password.py
"""Run one program with a held Postgres connection's password in PGPASSWORD, for that one process.

    sh read-a-held-value.sh read NAME-connection | python3 -I with-the-held-password.py psql service=NAME -c 'select 1'

Purpose
    psql (and any libpq program) opens a held database directly: host, port, database, user and sslmode come from the
    service entry write-the-postgres-service-file.py writes for NAME, and the password comes from the vault through this
    program. The vault reader's answer (the connection string) arrives on standard input, the first stage of the pipe; its
    password is put in the environment of the program named after it, which this process becomes. Nothing is printed,
    written to a file or put on a command line.

Non-negotiable invariants
    1. The value is read only from standard input, and only its password is passed on, only as PGPASSWORD.
    2. Nothing of the value is printed: a value with no password, or one that is not a postgres connection string, is refused
       by name of the fault only, exit 2.
    3. The program after the password runs with standard input closed to the value (/dev/null): psql never reads it as SQL.
"""

import os
import sys
import urllib.parse


def main(argv: list[str]) -> int:
    if not argv:
        sys.stderr.write("with-the-held-password: name the program to run, such as psql service=NAME -c 'select 1'\n")
        return 2
    value = sys.stdin.read().strip()
    parts = urllib.parse.urlsplit(value)
    if parts.scheme not in ("postgres", "postgresql") or parts.password is None:
        sys.stderr.write("with-the-held-password: standard input held no postgres connection string with a password\n")
        return 2
    env = {**os.environ, "PGPASSWORD": urllib.parse.unquote(parts.password)}
    null = os.open(os.devnull, os.O_RDONLY)
    os.dup2(null, 0)
    os.close(null)
    try:
        os.execvpe(argv[0], argv, env)
    except OSError as error:
        sys.stderr.write(f"with-the-held-password: {argv[0]} could not start: {error.strerror}\n")
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
