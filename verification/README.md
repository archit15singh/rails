# PostgreSQL deferred commit checks

Only the two Active Record files in the candidate diff belong in the Rails pull request. This directory is separate review evidence.

- [Original and patched execution](before.log) and [patched trace](after.log) use the same deferred trigger and deferred unique key. In each trace the three entries for a SQL command are the statement, libpq transaction status immediately afterwards (0 is idle), and the Rails exception, if any. The baseline reports SQLSTATE 25P01 and exits 7. The candidate keeps the original error and exits 0 without another command.
- The six control logs cover a successful commit, explicit rollback, immediate constraint failure and a failed callback on each revision. The script checks record state, callbacks and a subsequent write on the same connection.
- [Suite output](suite.log) includes the new test, existing interrupted transaction and query tests, savepoint, deferred constraint callback cases and Ractor connection handling. [Receipt](receipt.json) identifies both revisions, commands, expected results and file hashes.

## Repeat locally

Use two clean Rails checkouts at the base and candidate in [contract.json](contract.json). Apply only the change to `activerecord/test/cases/adapters/postgresql/transaction_test.rb` to the base. The production code must stay at the recorded revision in each checkout.

Use a disposable local PostgreSQL instance with a private Unix socket, no TCP listener, and no existing data. This uses the Active Record test schema and temporary tables. Use the Ruby and PostgreSQL versions in [the candidate setup log](candidate-setup.log). The locked Gemfile is a small bundle for these tests. Each command uses the Active Record, Active Model and Active Support code from the current checkout.

Copy this directory to a new, short path outside either checkout and set `RAILS_TEST_RUN` to its absolute path. For example, with Ruby, Bundler, pg_config and PostgreSQL tools already on PATH, in a fresh shell:

```sh
export RAILS_TEST_RUN="$(mktemp -d /tmp/rails-pg.XXXXXXXX)"
cp -R verification/. "$RAILS_TEST_RUN/"
cd "$RAILS_TEST_RUN"
cat > ruby-env <<'RUBY'
export BUNDLE_GEMFILE="$PWD/Gemfile"
export BUNDLE_PATH="$PWD/gems"
export BUNDLE_FROZEN=true
RUBY
cat > db-env <<'DATABASE'
unset PGHOSTADDR PGDATABASE DATABASE_URL PGSERVICE
export PGHOST="$PWD" PGPORT=54577 PGUSER="$(id -un)"
DATABASE
. ./ruby-env
. ./db-env
bundle install
initdb -D "$PWD/data" --no-locale -E UTF8 -A trust
pg_ctl -D "$PWD/data" -o "-k $PGHOST -p $PGPORT -h ''" -l "$PWD/postgres.log" -w start
createdb activerecord_unittest
createdb activerecord_unittest2
```

From the root of each checkout in the same shell, run these steps. The deferred check fails on the base, and the other checks should pass on both.

```sh
bash "$RAILS_TEST_RUN/check" setup
bash "$RAILS_TEST_RUN/check" deferred
bash "$RAILS_TEST_RUN/check" ordinary
bash "$RAILS_TEST_RUN/check" explicit
bash "$RAILS_TEST_RUN/check" failure
```

On the candidate, also run `bash "$RAILS_TEST_RUN/check" suite`. Stop the isolated instance with `pg_ctl -D "$RAILS_TEST_RUN/data" -m fast -w stop`.
