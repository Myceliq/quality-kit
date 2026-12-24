#!/usr/bin/env bash
# What: bin/sql-check.sh -- its fail-closed tool guard, file selection, squawk wiring, the four
#       Supabase rules (each with a bad fixture, a clean one and the waiver), and, when
#       SQUAWK_BIN is the pinned squawk, the real squawk against the shipped config.
# Where: quality-kit/bin.
# Why:  a SQL check that skips when its tool is missing, or that matches a keyword inside a
#       function body, would read as enforcement nobody checked. The wiring and rule tests run
#       against a stand-in squawk (the rules are the script's own and need no real linter); the
#       real-squawk cases SKIP without SQUAWK_BIN, and CI sets it.
set -euo pipefail
DIR="$(CDPATH= cd "$(dirname "$0")" && pwd)"
KIT="$(CDPATH= cd "$DIR/.." && pwd)"
SC="$DIR/sql-check.sh"
PIN="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["squawk-cli"])' "$KIT/sql/pins.json")"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/m"
# Stand-in squawk: reports the pin, records its argv, exits SQ_RC.
cat >"$T/bin/squawk" <<EOF
#!/usr/bin/env bash
[ "\$1" = "--version" ] && { echo "squawk \${SQ_VER:-$PIN}"; exit 0; }
echo "\$*" >> "\$SQ_LOG"
exit "\${SQ_RC:-0}"
EOF
chmod +x "$T/bin/squawk"
export SQ_LOG="$T/sq.log"
run() { rc=0; out="$(SQUAWK_BIN="$T/bin/squawk" bash "$SC" "$@" 2>&1)" || rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }

# --- tool guard -----------------------------------------------------------------------------
rc=0; out="$(PATH=/usr/bin:/bin SQUAWK_BIN= bash "$SC" "$T/m/x.sql" 2>&1)" || rc=$?
{ [ "$rc" = 78 ] && has "refusing"; } && ok "no squawk refuses (78), never passes" || bad "no squawk refuses (78), never passes" "rc=$rc out=$out"
rc=0; out="$(SQ_VER=9.9.9 SQUAWK_BIN="$T/bin/squawk" bash "$SC" "$T/m/x.sql" 2>&1)" || rc=$?
{ [ "$rc" = 78 ] && has "need squawk $PIN"; } && ok "a squawk that is not the pin refuses" || bad "a squawk that is not the pin refuses" "rc=$rc out=$out"
run; [ "$rc" = 0 ] && has "no SQL files" && ok "no files is a clean no-op" || bad "no files is a clean no-op" "rc=$rc out=$out"
run --bogus; [ "$rc" = 64 ] && ok "an unknown flag is a usage error" || bad "an unknown flag is a usage error" "rc=$rc"

# --- squawk wiring --------------------------------------------------------------------------
printf 'select 1;\n' > "$T/m/clean.sql"; : > "$SQ_LOG"
run "$T/m/clean.sql"
{ [ "$rc" = 0 ] && grep -qF -- "--config $KIT/sql/squawk.toml $T/m/clean.sql" "$SQ_LOG"; } \
  && ok "squawk gets the shipped config and the files" || bad "squawk gets the shipped config and the files" "rc=$rc log=$(cat "$SQ_LOG")"
SQ_RC=1 run "$T/m/clean.sql"
[ "$rc" = 1 ] && ok "squawk's failure is the verdict" || bad "squawk's failure is the verdict" "rc=$rc"

# --- the four rules -------------------------------------------------------------------------
# fx NAME <<SQL : write a fixture; chk NAME RULE LINE : flagged at that line.
fx() { cat > "$T/m/$1.sql"; }
chk() { run "$T/m/$1.sql"; { [ "$rc" = 1 ] && has "$1.sql:$3: quality-kit/sql-$2"; } && ok "$1: $2 flagged at line $3" || bad "$1: $2 flagged at line $3" "rc=$rc out=$out"; }
clean() { run "$T/m/$1.sql"; [ "$rc" = 0 ] && ok "$1: clean" || bad "$1: clean" "rc=$rc out=$out"; }

fx rls_bad <<'SQL'
-- notes
create table public.notes (id uuid primary key);
SQL
chk rls_bad rls-enabled 2
fx rls_ok <<'SQL'
create table public.notes (id uuid primary key);
alter table public.notes enable row level security;
SQL
clean rls_ok
fx rls_unqualified_ok <<'SQL'
create table if not exists notes (id uuid primary key);
alter table only notes enable row level security;
SQL
clean rls_unqualified_ok
fx rls_other_file_a <<'SQL'
create table public.pairs (id uuid primary key);
SQL
fx rls_other_file_b <<'SQL'
alter table public.pairs enable row level security;
SQL
run "$T/m/rls_other_file_a.sql" "$T/m/rls_other_file_b.sql"
[ "$rc" = 0 ] && ok "RLS enabled in another checked file satisfies the rule" || bad "RLS enabled in another checked file satisfies the rule" "rc=$rc out=$out"
fx rls_wrong_schema <<'SQL'
create table public.users (id uuid primary key);
alter table private.users enable row level security;
SQL
chk rls_wrong_schema rls-enabled 1
fx rls_other_schema <<'SQL'
create table private.audit (id int);
SQL
clean rls_other_schema

fx rls_quoted_bad <<'SQL'
create table "public"."notes" (id uuid primary key);
SQL
chk rls_quoted_bad rls-enabled 1
fx rls_quoted_ok <<'SQL'
create table "public"."notes" (id uuid primary key);
alter table "public"."notes" enable row level security;
SQL
clean rls_quoted_ok

fx rls_case_bad <<'SQL'
create table public.notes (id int);
alter table public."Notes" enable row level security;
SQL
chk rls_case_bad rls-enabled 1
fx rls_case_ok <<'SQL'
create table public."Notes" (id int);
alter table public."Notes" enable row level security;
SQL
clean rls_case_ok
fx rls_fold_ok <<'SQL'
create table public.NOTES (id int);
alter table public.notes enable row level security;
SQL
clean rls_fold_ok

fx policy_bad <<'SQL'
create policy "own rows" on public.notes
  for select to authenticated
  using (user_id = auth.uid());
SQL
chk policy_bad policy-initplan 1
fx policy_quoted_bad <<'SQL'
create policy p on public.notes for select to authenticated using ("auth"."uid"() = user_id);
SQL
chk policy_quoted_bad policy-initplan 1
fx policy_quoted_ok <<'SQL'
create policy p on public.notes for select to authenticated using (user_id = (select "auth"."uid"()));
SQL
clean policy_quoted_ok
fx policy_ok <<'SQL'
create policy "own rows" on public.notes
  for select to authenticated
  using (user_id = ( select auth.uid() ));
SQL
clean policy_ok
fx policy_mixed <<'SQL'
create policy p on public.notes for select to authenticated
  using (user_id = (select auth.uid()) and owner = auth.uid());
SQL
chk policy_mixed policy-initplan 1
fx policy_name_only <<'SQL'
create policy "auth.uid() is fine in a name" on public.notes for select to authenticated using (true);
SQL
clean policy_name_only

fx definer_bad <<'SQL'
create or replace function public.f() returns int language sql security definer as $$ select 1 $$;
SQL
chk definer_bad definer-search-path 1
fx definer_ok_after <<'SQL'
create function public.f() returns int language sql security definer set search_path = '' as $$ select 1 $$;
SQL
clean definer_ok_after
fx definer_quoted_path_ok <<'SQL'
create function public.f() returns int language sql security definer set "search_path" = '' as $$ select 1 $$;
SQL
clean definer_quoted_path_ok
fx definer_ok_trailing <<'SQL'
create function public.f() returns int as $$ select 1 $$ language sql security definer set search_path = '';
SQL
clean definer_ok_trailing
fx definer_invoker <<'SQL'
create function public.f() returns int language sql as $$ select 1 $$;
SQL
clean definer_invoker
fx definer_in_body <<'SQL'
create function public.f() returns text language sql as $f$ select 'security definer' $f$;
SQL
clean definer_in_body

fx grant_bad <<'SQL'
select 1;
grant select on public.notes to authenticated, anon;
SQL
chk grant_bad grant-public 2
fx grant_public_bad <<'SQL'
grant execute on function public.f() to public;
SQL
chk grant_public_bad grant-public 1
fx grant_quoted_bad <<'SQL'
grant select on table "public"."notes" to "anon";
SQL
chk grant_quoted_bad grant-public 1
fx grant_glued_bad <<'SQL'
grant select on public.notes to"anon";
SQL
chk grant_glued_bad grant-public 1
fx grant_glued_public_bad <<'SQL'
grant select on public.notes to"public";
SQL
chk grant_glued_public_bad grant-public 1
fx rls_glued_bad <<'SQL'
create table"public"."notes" (id int);
SQL
chk rls_glued_bad rls-enabled 1
fx definer_glued_path_ok <<'SQL'
create function public.f() returns int language sql security definer set"search_path" = '' as $$ select 1 $$;
SQL
clean definer_glued_path_ok
fx grant_keyword_name_ok <<'SQL'
grant select on table "to"."public" to authenticated;
SQL
clean grant_keyword_name_ok
fx grant_ok <<'SQL'
grant select on public.notes to authenticated;
SQL
clean grant_ok
fx grant_comment_only <<'SQL'
-- grant all on public.notes to anon
select 1;
SQL
clean grant_comment_only

# --- review findings on #151: lexical and ordering holes the first masker left ----------------
fx dollar_in_ident_bad <<'SQL'
SELECT 1 AS a$tag$; GRANT SELECT ON public.notes TO anon; SELECT $tag$x$tag$;
SQL
chk dollar_in_ident_bad grant-public 1
fx dollar_body_ok <<'SQL'
SELECT $tag$ grant select on public.notes to anon; $tag$;
SQL
clean dollar_body_ok
fx nested_comment_bad <<'SQL'
/* outer
   /* inner */
   outer */ GRANT SELECT ON public.notes TO anon;
SQL
chk nested_comment_bad grant-public 3
fx nested_comment_ok <<'SQL'
/* outer /* grant select on public.notes to anon; */ still comment; */ select 1;
SQL
clean nested_comment_ok
fx rls_punct_bad <<'SQL'
CREATE TABLE "order-items" (id uuid PRIMARY KEY);
SQL
chk rls_punct_bad rls-enabled 1
fx rls_punct_name <<'SQL'
create table public."a ""b" (id int);
SQL
run "$T/m/rls_punct_name.sql"; { [ "$rc" = 1 ] && has 'table a "b is not left'; } && ok "rls_punct_name: the finding names the doubled-quote identifier" || bad "rls_punct_name: the finding names the doubled-quote identifier" "rc=$rc out=$out"
fx rls_punct_ok <<'SQL'
CREATE TABLE "order-items" (id uuid PRIMARY KEY);
ALTER TABLE "order-items" ENABLE ROW LEVEL SECURITY;
SQL
clean rls_punct_ok
fx rls_punct_other_bad <<'SQL'
CREATE TABLE "order-items" (id uuid PRIMARY KEY);
ALTER TABLE "order items" ENABLE ROW LEVEL SECURITY;
SQL
chk rls_punct_other_bad rls-enabled 1
fx rls_disabled_bad <<'SQL'
create table public.notes (id uuid primary key);
alter table public.notes enable row level security;
alter table public.notes disable row level security;
SQL
chk rls_disabled_bad rls-enabled 1
fx rls_disabled_multi_bad <<'SQL'
create table public.notes (id uuid primary key);
alter table public.notes enable row level security;
alter table public.notes add column c int, disable row level security;
SQL
chk rls_disabled_multi_bad rls-enabled 1
fx rls_reenabled_ok <<'SQL'
create table public.notes (id uuid primary key);
alter table public.notes disable row level security;
alter table public.notes enable row level security;
SQL
clean rls_reenabled_ok
fx grant_case_ok <<'SQL'
GRANT SELECT ON public.notes TO "Anon", "PUBLIC";
SQL
clean grant_case_ok
fx grant_upper_bad <<'SQL'
GRANT SELECT ON public.notes TO ANON;
SQL
chk grant_upper_bad grant-public 1
fx defpriv_bad <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO anon;
SQL
chk defpriv_bad grant-public 1
fx defpriv_ok <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE anon IN SCHEMA public GRANT SELECT ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon;
SQL
clean defpriv_ok

fx estring_comment_bad <<'SQL'
select E'it\'s /* not a comment';
grant select on public.notes to anon;
SQL
chk estring_comment_bad grant-public 2
fx estring_body_ok <<'SQL'
select E'it\'s; grant select on public.notes to anon; --';
select 'a\' as c; select 1;
SQL
clean estring_body_ok
fx multiline_ident_bad <<'SQL'
select 1 as "a
b";
grant select on public.notes to anon;
SQL
chk multiline_ident_bad grant-public 3
fx multiline_ident_waiver <<'SQL'
select 1 as "a
b";
-- sql-allow: quality-kit/sql-grant-public waives only the grant right below it
grant select on public.one to anon;
select 1;
grant select on public.notes to anon;
SQL
chk multiline_ident_waiver grant-public 6
fx estring_continued_bad <<'SQL'
select E'first'
'it\'s /* not a comment';
grant select on public.notes to anon;
SQL
chk estring_continued_bad unsupported-lexical 1
fx estring_continued_comment_bad <<'SQL'
select E'a' /* c
*/ 'x\'' ; grant select on public.notes to anon; select 'y';
SQL
chk estring_continued_comment_bad unsupported-lexical 1
fx estring_continued_line_comment_bad <<'SQL'
select 1;
select E'a' -- c
'it\'s /* x'; grant select on public.notes to anon;
SQL
chk estring_continued_line_comment_bad unsupported-lexical 2
fx estring_alone_ok <<'SQL'
select E'a' -- a trailing note
  from t;
select E'it\'s' || 'x' as v;
SQL
clean estring_alone_ok
fx estring_slash_ok <<'SQL'
select E'a' / 2;
SQL
clean estring_slash_ok
fx estring_quote_in_comment_ok <<'SQL'
select E'a' -- don't continue
  from t;
SQL
clean estring_quote_in_comment_ok
# A long dash run in a comment after an E string must not backtrack: bounded by timeout, so a hang FAILS.
{ printf "select E'a' -- "; head -c 200 /dev/zero | tr '\0' '-'; printf '\nfrom t;\n'; } > "$T/m/estring_dashes_ok.sql"
rc=0; out="$(SQUAWK_BIN="$T/bin/squawk" timeout 20 bash "$SC" "$T/m/estring_dashes_ok.sql" 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "estring_dashes_ok: a 200-dash comment after an E string finishes clean" || bad "estring_dashes_ok: a 200-dash comment after an E string finishes clean" "rc=$rc (124 = timed out) out=$out"
# The armed arm: the same bypass fixture with the finding removed (CONTINUES never matches) passes
# silently, so the finding, and nothing else, is what catches it.
mkdir -p "$T/kit/bin"; ln -sfn "$KIT/sql" "$T/kit/sql"
sed 's/ and CONTINUES.match(raw, i)/ and False/' "$SC" > "$T/kit/bin/sql-check.sh"
cmp -s "$SC" "$T/kit/bin/sql-check.sh" && bad "estring bypass armed arm" "the sed removed nothing" || {
  rc=0; out="$(SQUAWK_BIN="$T/bin/squawk" bash "$T/kit/bin/sql-check.sh" "$T/m/estring_continued_comment_bad.sql" 2>&1)" || rc=$?
  [ "$rc" = 0 ] && ok "estring bypass: without the finding the grant passes silently" || bad "estring bypass: without the finding the grant passes silently" "rc=$rc out=$out"; }
fx unclosed_comment_bad <<'SQL'
select 1;
/* never closed
grant select on public.notes to anon;
SQL
chk unclosed_comment_bad unterminated-comment 2
fx rls_quote_lead_bad <<'SQL'
CREATE TABLE "'notes" (id int);
CREATE TABLE public."'qualified" (id int);
SQL
chk rls_quote_lead_bad rls-enabled 1
run "$T/m/rls_quote_lead_bad.sql"; has "rls_quote_lead_bad.sql:2: quality-kit/sql-rls-enabled" && has "table 'qualified is" \
  && ok "rls_quote_lead_bad: the schema-qualified quote-led name is the table, not its schema" || bad "rls_quote_lead_bad: the schema-qualified quote-led name is the table, not its schema" "out=$out"
fx rls_quote_lead_ok <<'SQL'
CREATE TABLE public."'notes" (id int);
ALTER TABLE public."'notes" ENABLE ROW LEVEL SECURITY;
SQL
clean rls_quote_lead_ok
fx rls_keyword_collision_bad <<'SQL'
create table public.q_disable (id int);
create table public."disable" (id int);
alter table public."disable" enable row level security;
SQL
chk rls_keyword_collision_bad rls-enabled 1
fx rls_keyword_name_ok <<'SQL'
create table public."disable" (id int);
alter table public."disable" enable row level security;
SQL
clean rls_keyword_name_ok
fx waived <<'SQL'
-- sql-allow: quality-kit/sql-grant-public read-only reference data, reviewed 2026-12
grant select on public.countries to anon;
SQL
clean waived
fx waived_same_line <<'SQL'
grant select on public.countries to anon; -- sql-allow: quality-kit/sql-grant-public public reference data
SQL
clean waived_same_line
fx waived_no_reason <<'SQL'
-- sql-allow: quality-kit/sql-grant-public
grant select on public.countries to anon;
SQL
chk waived_no_reason grant-public 2
fx waived_wrong_rule <<'SQL'
-- sql-allow: quality-kit/sql-rls-enabled some reason
grant select on public.countries to anon;
SQL
chk waived_wrong_rule grant-public 2

# --- --changed: only what the change added or modified ----------------------------------------
R="$T/repo"; mkdir -p "$R/supabase/migrations"; cd "$R"
git init -q -b main . && git config user.email t@t && git config user.name t && git config core.hooksPath /dev/null
printf 'grant all on public.legacy to anon;\n' > supabase/migrations/001_legacy.sql
git add -A && git commit -q -m legacy
chg() { rc=0; out="$(cd "$R" && SQUAWK_BIN="$T/bin/squawk" bash "$SC" --changed "$@" 2>&1)" || rc=$?; }
chg HEAD; [ "$rc" = 0 ] && has "no SQL files" && ok "--changed: an untouched legacy file is not linted" || bad "--changed: an untouched legacy file is not linted" "rc=$rc out=$out"
printf 'grant select on public.fresh to anon;\n' > supabase/migrations/002_new.sql
chg HEAD; { [ "$rc" = 1 ] && has "002_new.sql:1: quality-kit/sql-grant-public" && [ "$(grep -cF 001_legacy <<<"$out")" = 0 ]; } \
  && ok "--changed: an untracked new file is linted, the legacy one is not" || bad "--changed: an untracked new file is linted, the legacy one is not" "rc=$rc out=$out"
git add -A && git commit -q -m new && printf 'grant select on public.more to anon;\n' >> supabase/migrations/002_new.sql
chg HEAD; { [ "$rc" = 1 ] && has "002_new.sql"; } && ok "--changed: an unstaged edit is linted" || bad "--changed: an unstaged edit is linted" "rc=$rc out=$out"
git add -A && git commit -q -m more && git mv supabase/migrations/002_new.sql supabase/migrations/003_renamed.sql \
  && printf 'grant select on public.third to anon;\n' >> supabase/migrations/003_renamed.sql
chg HEAD; { [ "$rc" = 1 ] && has "003_renamed.sql"; } && ok "--changed: a renamed and edited file is linted under its new path" || bad "--changed: a renamed and edited file is linted under its new path" "rc=$rc out=$out"
chg nosuchref; [ "$rc" = 64 ] && ok "--changed: an unknown base is a usage error" || bad "--changed: an unknown base is a usage error" "rc=$rc out=$out"
cd "$KIT"

# --- real squawk, when SQUAWK_BIN is the pin --------------------------------------------------
if [ -n "${SQUAWK_BIN:-}" ]; then
  real() { rc=0; out="$(bash "$SC" "$@" 2>&1)" || rc=$?; }
  printf 'create table public.t (id int);\nalter table public.t enable row level security;\ncreate index t_id on public.t (id);\n' > "$T/m/real_ok.sql"
  real "$T/m/real_ok.sql"
  [ "$rc" = 0 ] && ok "real squawk: shipped config passes a clean migration (timeouts and non-concurrent index excluded)" || bad "real squawk: shipped config passes a clean migration" "rc=$rc out=$out"
  printf 'alter table public.t add column c int not null;\n' > "$T/m/real_bad.sql"
  real "$T/m/real_bad.sql"
  { [ "$rc" = 1 ] && has "adding-required-field"; } && ok "real squawk: an unsafe migration is reported" || bad "real squawk: an unsafe migration is reported" "rc=$rc out=$out"
  printf 'alter table public.t drop column c;\n' > "$T/m/real_drop.sql"
  real "$T/m/real_drop.sql"
  { [ "$rc" = 1 ] && has "ban-drop-column"; } && ok "real squawk: a default-on rule outside the exclusions still fires" || bad "real squawk: a default-on rule outside the exclusions still fires" "rc=$rc out=$out"
else
  echo "SKIP real squawk cases (set SQUAWK_BIN to squawk $PIN)"
fi

# --- the pin CI installs is the pin the script enforces ---------------------------------------
grep -qF "squawk-cli==$PIN" "$KIT/.github/workflows/tests.yml" \
  && ok "tests.yml installs the pinned squawk-cli==$PIN" || bad "tests.yml installs the pinned squawk-cli==$PIN" "pin $PIN not in .github/workflows/tests.yml"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
