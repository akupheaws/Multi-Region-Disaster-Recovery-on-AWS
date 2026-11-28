#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export CHECKOUT_DB_HOST=127.0.0.1 CHECKOUT_DB_TLS=0 CHECKOUT_DB_NAME=checkout
export CHECKOUT_RUNTIME_PASSWORD=northlineRuntimeTestCredentialABC123456789
if [[ -z ${CHECKOUT_DB_PORT:-} ]]; then
  pg_bin=$(pg_config --bindir)
  scratch=$(mktemp -d)
  cleanup() {
    if [[ -f "$scratch/pg/postmaster.pid" ]]; then
      "$pg_bin/pg_ctl" -D "$scratch/pg" -m immediate -w stop >/dev/null || return
    fi
    rm -rf -- "$scratch"
  }
  trap cleanup EXIT
  CHECKOUT_DB_PORT=$(node --input-type=module -e 'import {createServer} from "node:net";const s=createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
  CHECKOUT_DB_USER=$(id -un)
  CHECKOUT_DB_PASSWORD=local-deliberately-unused
  "$pg_bin/initdb" -D "$scratch/pg" --username="$CHECKOUT_DB_USER" --auth=trust --no-locale >/dev/null
  "$pg_bin/pg_ctl" -D "$scratch/pg" -l "$scratch/postgres.log" \
    -o "-h 127.0.0.1 -p $CHECKOUT_DB_PORT -k $scratch" -w start >/dev/null
  "$pg_bin/createdb" -h "$CHECKOUT_DB_HOST" -p "$CHECKOUT_DB_PORT" -U "$CHECKOUT_DB_USER" checkout
fi
export CHECKOUT_DB_PORT CHECKOUT_DB_USER CHECKOUT_DB_PASSWORD LAB_TEST_POSTGRES=1
node app/checkout-api/bootstrap.mjs
node --test test/*.test.mjs
python3 -m unittest discover -s test -p '*_test.py'
