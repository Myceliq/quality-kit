#!/usr/bin/env bash
# What: tests for loc-budget.sh. Where: quality-kit/bin.
# Why:  the counting engine is the whole point of the tool; a wrong count in
#       either direction either lets bloat through or blocks a clean PR.
set -euo pipefail
# Cleared for the WHOLE suite, not per-test: `loc-budget.sh` short-circuits on
# `FACTORY_GATE=1` (#15), and this suite can itself run inside the gate container, which
# injects exactly that. Inherited, it turns EVERY invocation below into the skip path and
# reds the file wholesale for a reason unrelated to the code under test — measured, not
# assumed: with it set, `python docstring free` and `heredoc body counted` both fail
# reporting "budget unmeasurable in gate". The one test that WANTS gate mode sets the flag
# on its own command line, so clearing it here cannot mask what that test measures.
unset FACTORY_GATE
DIR="$(cd "$(dirname "$0")" && pwd)"
LB="$DIR/loc-budget.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

mkrepo() { local d; d="$(mktemp -d)"; git -C "$d" init -q; git -C "$d" config user.email t@t; git -C "$d" config user.name t; echo "$d"; }

# --- python docstrings are free ---
R="$(mkrepo)"
cat > "$R/a.py" <<'EOF'
"""module docstring, free."""


def f():
    """docstring, free."""
    return 1
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.py' bash "$LB" "$R")" || { bad "python docstring free" "$out"; }
# code-only lines: def f():  return 1  -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "python docstring free" || bad "python docstring free" "$out"

# --- shell heredoc body is counted, including a '#' inside it ---
R="$(mkrepo)"
cat > "$R/b.sh" <<'EOF'
cat <<END
# not a comment, heredoc payload

END
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.sh' bash "$LB" "$R")"
# cat <<END / # not a comment / blank / END -> 4 counted lines
echo "$out" | grep -q "^4 tracked source lines" && ok "heredoc body counted" || bad "heredoc body counted" "$out"

# --- ts template literal with // inside is counted, not treated as comment ---
R="$(mkrepo)"
printf 'const s = `has // inside`;\n// a real comment\nconst n = 1;\n' > "$R/c.ts"
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# line1 + line3 counted, line2 (real //) skipped -> 2
echo "$out" | grep -q "^2 tracked source lines" && ok "ts template literal // counted" || bad "ts template literal // counted" "$out"

# --- ts block comment header is free ---
R="$(mkrepo)"
cat > "$R/header.ts" <<'EOF'
/**
 * What: something
 * Where: somewhere
 * Why: issue 66
 */

export const x = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# header is 5 lines of comment, 1 blank line, export const x = 1 is 1 line -> 1 counted line
echo "$out" | grep -q "^1 tracked source lines" && ok "ts header block comment free" || bad "ts header block comment free" "$out"

# --- ts single-line block comment is free ---
R="$(mkrepo)"
cat > "$R/single.ts" <<'EOF'
/* single-line block comment */
const a = 1;
/* another block comment */
const b = 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# 2 block comments skipped, const a = 1 and const b = 2 counted -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts single-line block comment free" || bad "ts single-line block comment free" "$out"

# --- ts code after block-comment close on same line is counted ---
R="$(mkrepo)"
cat > "$R/inline_close.ts" <<'EOF'
/*
 * multi-line block comment
 */ const x = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# lines 1-2 are block comment, line 3 closes comment and has const x = 1 -> 1 counted line
echo "$out" | grep -q "^1 tracked source lines" && ok "ts code after block comment close counted" || bad "ts code after block comment close counted" "$out"

# --- ts /* inside template literal is counted payload, not comment ---
R="$(mkrepo)"
cat > "$R/template_block.ts" <<'EOF'
const query = `
  /* not a block comment */
  SELECT 1;
`;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# template literal spans 4 lines (lines 1-4 all counted) -> 4 counted lines
echo "$out" | grep -q "^4 tracked source lines" && ok "ts /* inside template literal counted" || bad "ts /* inside template literal counted" "$out"

# --- ts template literal interpolation with block comment is free ---
R="$(mkrepo)"
cat > "$R/tmpl_interp.ts" <<'EOF'
const x = `${
  /* explanation
  more comment
  */
  value
}`;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# lines 1, 5, 6 counted; lines 2-4 (block comment) free -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "ts template interpolation comment free" || bad "ts template interpolation comment free" "$out"


# --- ts /* inside quoted strings is string payload, not comment ---
R="$(mkrepo)"
cat > "$R/quoted.ts" <<'EOF'
const s1 = "/* double-quoted block opener";
const s2 = '/* single-quoted block opener';
// real line comment
const s3 = "/* not a comment */";
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# s1, s2, s3 lines counted (3), line comment skipped -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "ts /* inside quoted strings counted" || bad "ts /* inside quoted strings counted" "$out"

# --- ts continued string with trailing backslash preserves quote state ---
R="$(mkrepo)"
cat > "$R/continued_str.ts" <<'EOF'
const s = "line 1 \
/* not a block comment \
line 3";
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# all 3 lines of continued string counted -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "ts continued string /* counted" || bad "ts continued string /* counted" "$out"

# --- ts division followed by block comment enters comment mode ---
R="$(mkrepo)"
cat > "$R/division_comment.ts" <<'EOF'
const x = a / /* explanation
more comment
*/ 2;
const y = a / /* see https://example.com/foo
another comment
*/ 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# (const x = a / /*) and (*/ 2;) for x (2 lines), same for y (2 lines) -> 4 counted lines
echo "$out" | grep -q "^4 tracked source lines" && ok "ts division before block comment enters comment" || bad "ts division before block comment enters comment" "$out"

# --- ts regex with /* inside character class does not open a comment ---
R="$(mkrepo)"
cat > "$R/regex.ts" <<'EOF'
const marker = /[/*]/;
if (ok) /[/*]/.test(value);
if (ok) {}
/[/*]/.test(value);
const ok = value instanceof /[/*]/;
const a = 1;
const b = 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# marker, if 1, if 2 line 1, if 2 line 2, ok, a, b all counted -> 7 counted lines
echo "$out" | grep -q "^7 tracked source lines" && ok "ts regex /* in character class does not open comment" || bad "ts regex /* in character class does not open comment" "$out"

# --- ts generic arrow function followed by block comment ---
R="$(mkrepo)"
cat > "$R/ts_generic.ts" <<'EOF'
const identity = <T,>(x: T) => x;
/* block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# identity and const a = 1 counted (2 lines); block comment free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts generic function followed by block comment counted" || bad "ts generic function followed by block comment counted" "$out"

# --- tsx generic arrow with default type parameter ---
R="$(mkrepo)"
cat > "$R/tsx_generic_default.tsx" <<'EOF'
const id = <T = string>(x: T) => x;
/* block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# id and const a = 1 counted (2 lines); block comment free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "tsx generic arrow with default type param counted" || bad "tsx generic arrow with default type param counted" "$out"

# --- tsx single letter uppercase JSX component with child text ---
R="$(mkrepo)"
cat > "$R/single_letter_jsx.tsx" <<'EOF'
export function Comp() {
  return <X>/* literal text</X>;
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 3 lines of TSX code -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx single letter JSX component counted" || bad "tsx single letter JSX component counted" "$out"

# --- tsx simple generic arrow function ---
R="$(mkrepo)"
cat > "$R/tsx_simple_generic.tsx" <<'EOF'
const id = <T>(x: T) => x;
/* block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# id and const a = 1 counted (2 lines); block comment free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "tsx simple generic arrow counted" || bad "tsx simple generic arrow counted" "$out"

# --- tsx attribute expression with regex character class ---
R="$(mkrepo)"
cat > "$R/jsx_attr_regex.tsx" <<'EOF'
export function Comp() {
  return <div pattern={/[/*]/} />;
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 3 lines of TSX code -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx attr expr with regex counted" || bad "tsx attr expr with regex counted" "$out"



# --- tsx multiline generic arrow function ---
R="$(mkrepo)"
cat > "$R/tsx_multiline_generic.tsx" <<'EOF'
const id = <T,>
(x: T) => x;
/* block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# lines 1, 2, 6 counted (3 lines); block comment free -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx multiline generic arrow counted" || bad "tsx multiline generic arrow counted" "$out"

# --- tsx generic arrow with comment between type and params ---
R="$(mkrepo)"
cat > "$R/tsx_delayed_generic.tsx" <<'EOF'
const id = <T,>
/* explanation */
(x: T) => x;
/* standalone block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# lines 1, 3, 7 counted (3 lines); comments free -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx delayed generic arrow counted" || bad "tsx delayed generic arrow counted" "$out"



# --- tsx generic arrow with comment in type parameters ---
R="$(mkrepo)"
cat > "$R/tsx_generic_comment.tsx" <<'EOF'
const id = <
  /* type */
  T,
>(x: T) => x;
/* block comment
more comment
*/
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# lines 1, 3, 4, 8 counted (4 lines); comments free -> 4 counted lines
echo "$out" | grep -q "^4 tracked source lines" && ok "tsx generic with comment in type param counted" || bad "tsx generic with comment in type param counted" "$out"




# --- tsx raw child text with /* does not open block comment ---
R="$(mkrepo)"
cat > "$R/jsx_child.tsx" <<'EOF'
export function Comp() {
  return <div>/* literal text</div>;
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 3 lines of TSX code -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx raw child text with /* counted" || bad "tsx raw child text with /* counted" "$out"

# --- tsx attribute with expression does not confuse child text /* ---
R="$(mkrepo)"
cat > "$R/jsx_attr_expr.tsx" <<'EOF'
export function Comp() {
  return (
    <div title={name}>
      /* literal child text
    </div>
  );
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 7 lines of TSX code -> 7 counted lines
echo "$out" | grep -q "^7 tracked source lines" && ok "tsx attr expr with child text /* counted" || bad "tsx attr expr with child text /* counted" "$out"

# --- tsx generic component with type arguments preserves child text ---
R="$(mkrepo)"
cat > "$R/jsx_generic_comp.tsx" <<'EOF'
export function App() {
  return (
    <Foo<T, U>>
      // child line 1
      /* child line 2 */
    </Foo>
  );
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 8 lines of TSX code including child text -> 8 counted lines
echo "$out" | grep -q "^8 tracked source lines" && ok "tsx generic component with child text counted" || bad "tsx generic component with child text counted" "$out"

# --- tsx attribute with expression containing block comment is free ---
R="$(mkrepo)"
cat > "$R/jsx_attr_comment.tsx" <<'EOF'
export function Comp() {
  return (
    <div value={
      /* multiline explanation */
      value
    }>
      content
    </div>
  );
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 10 lines, line 4 (/* multiline explanation */) free -> 9 counted lines
echo "$out" | grep -q "^9 tracked source lines" && ok "tsx attr expr with block comment free" || bad "tsx attr expr with block comment free" "$out"





# --- ts regex followed by multiplication across lines ---
R="$(mkrepo)"
cat > "$R/regex_mul.ts" <<'EOF'
const n = /x/*
2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# regex line and multiplication operand line both counted -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts regex followed by multiplication counted" || bad "ts regex followed by multiplication counted" "$out"

# --- ts control condition call followed by division comment ---
R="$(mkrepo)"
cat > "$R/if_div.ts" <<'EOF'
if (ok) fn() / /* explanation
more comment
*/ 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# line 1 (if fn() / /*) and line 3 (*/ 2;) counted; line 2 (more comment) free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts control call division before comment counted" || bad "ts control call division before comment counted" "$out"

# --- ts division after postfix increment with comment ---
R="$(mkrepo)"
cat > "$R/postfix_div.ts" <<'EOF'
const x = a++ / "foo/*" /* explanation
more comment
*/ 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# line 1 (const x = a++ / "foo/*" /*) and line 3 (*/ 2;) counted; line 2 (more comment) free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts postfix division before comment counted" || bad "ts postfix division before comment counted" "$out"

# --- ts spread operator followed by regex with /* ---
R="$(mkrepo)"
cat > "$R/spread_regex.ts" <<'EOF'
const values = [.../[/*]/];
const a = 1;
const b = 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# values, a, b all counted -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "ts spread regex counted" || bad "ts spread regex counted" "$out"


# --- ts division with regex operand followed by block comment ---
R="$(mkrepo)"
cat > "$R/regex_comment.ts" <<'EOF'
const n = divisor / /x/ /* explanation
more comment
*/ 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# line 1 (const n = divisor / /x/ /*) and line 3 (*/ 2;) counted; line 2 free -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "ts regex operand followed by block comment counted" || bad "ts regex operand followed by block comment counted" "$out"




# --- ts division before quoted url does not trigger false regex/comment ---
R="$(mkrepo)"
cat > "$R/div_url.ts" <<'EOF'
const x = divisor / "https://host/*".length;
const a = 1;
const b = 2;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# x, a, b all counted -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "ts division before quoted string with /* counted" || bad "ts division before quoted string with /* counted" "$out"




# --- ts unterminated /* at EOF gives its swallowed lines back ---
# a block comment still open at EOF is invalid source or a misread opener; either
# way the lines it ate are unverifiable, so they are counted rather than skipped.
R="$(mkrepo)"
cat > "$R/unterminated.ts" <<'EOF'
const a = 1;
const b = 2;
/* unterminated block comment at end of file
line in unclosed comment
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.ts' bash "$LB" "$R")"
# lines 1-2 are code (2); lines 3-4 were swallowed by a comment that never closed
# and are handed back rather than silently erased -> 4 counted lines
echo "$out" | grep -q "^4 tracked source lines" && ok "ts unterminated /* at EOF returns swallowed lines" || bad "ts unterminated /* at EOF returns swallowed lines" "$out"


# --- tsx nested JSX in an attribute expression cannot hide the rest of the file ---
# <span> inside child={...} is consumed as tag text, so its raw child text '/*'
# opens a false block comment. Unclosed at EOF, that used to swallow every line
# below it — an unbounded, silent undercount in a budget gate.
R="$(mkrepo)"
cat > "$R/nested.tsx" <<'EOF'
const view = <Comp child={<span>/* literal text</span>} />;
const a = 1;
const b = 2;
const c = 3;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
echo "$out" | grep -q "^4 tracked source lines" && ok "tsx nested JSX in attr expr does not hide the file" || bad "tsx nested JSX in attr expr does not hide the file" "$out"

# --- tsx nested JSX in an attribute expression: a BOUNDED false comment (#10) ---
# The EOF fail-safe above only catches a false comment that never closes. When one
# closes at a real `*/` further down, the lines between are silently lost and
# nothing notices — the undercount this issue is about. An expression container
# now parses from a clean state, so <span>'s child text is raw text and its '/*'
# opens nothing. Counter-based parsing counted 2 here.
R="$(mkrepo)"
cat > "$R/bounded.tsx" <<'EOF'
const view = <Comp child={<span>/* literal</span>} />;
const a = 1;
const b = 2;
/* a real comment */
const c = 3;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# lines 1, 2, 3, 5 are code; line 4 is a comment-only line and free -> 4 counted
echo "$out" | grep -q "^4 tracked source lines" && ok "tsx bounded false comment from nested JSX" || bad "tsx bounded false comment from nested JSX" "$out"

# --- tsx nested JSX child text containing */ leaves comment state alone ---
# The mirror of the case above: raw child text must not close a comment either,
# or the real block comment below it stops being free.
R="$(mkrepo)"
cat > "$R/nested_closer.tsx" <<'EOF'
const view = <Comp child={<span>*/ literal</span>} />;
/* a real comment
   spanning two lines */
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# lines 1 and 4 counted; lines 2-3 are the real comment -> 2 counted lines
echo "$out" | grep -q "^2 tracked source lines" && ok "tsx nested child text with */ counted" || bad "tsx nested child text with */ counted" "$out"

# --- tsx multi-line {/* … */} JSX comment stays free (#42) ---
# The guard the two reverted narrow fixes broke: a legitimate JSX comment must not
# start counting. A child-position container that wraps nothing but a comment is
# how JSX spells a comment, so its opener and closer lines are free as well.
R="$(mkrepo)"
cat > "$R/jsx_comment_block.tsx" <<'EOF'
export function Comp() {
  return (
    <div>
      {/* explanation
          middle line of the comment
          continues here */}
      <span>text</span>
    </div>
  );
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 10 lines, lines 4-6 (the whole comment container) free -> 7 counted lines
echo "$out" | grep -q "^7 tracked source lines" && ok "tsx multiline JSX comment container free" || bad "tsx multiline JSX comment container free" "$out"

# --- single-line {/* … */} in JSX child position is free, .tsx and .jsx (#42) ---
for ext in tsx jsx; do
  R="$(mkrepo)"
  cat > "$R/jsx_comment_inline.$ext" <<'EOF'
export function Comp() {
  return (
    <div>
      {/* one-line explanation */}
      <span>text</span>
    </div>
  );
}
EOF
  git -C "$R" add -A
  rc=0; out="$(LOC_PATHS="*.$ext" bash "$LB" "$R")" || rc=$?
  # 8 lines, line 4 free -> 7 counted lines
  [ "$rc" = 0 ] && echo "$out" | grep -q "^7 tracked source lines" && ok "$ext single-line JSX comment container free" || bad "$ext single-line JSX comment container free" "rc=$rc out=$out"
done

# --- after a free container the parser is still reading JSX children (#42) ---
# Line 5 is raw child text that happens to look like a comment, so it is payload;
# line 9 is past the element and is a real comment.
R="$(mkrepo)"
cat > "$R/jsx_comment_resume.tsx" <<'EOF'
export function Comp() {
  return (
    <div>
      {/* one-line explanation */}
      /* raw child text */
    </div>
  );
}
/* real comment */
const a = 1;
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 10 lines, lines 4 and 9 free -> 8 counted lines
echo "$out" | grep -q "^8 tracked source lines" && ok "tsx JSX child mode resumes after comment container" || bad "tsx JSX child mode resumes after comment container" "$out"

# --- containers with any code in or beside them stay counted (#42) ---
# Only a comment-only payload is freed; the fixtures reuse the free cases' shapes
# so a fix that frees by shape rather than by payload shows up here.
T="$(mktemp -d)"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      {foo && <Bar/>}' \
  '      <span>text</span>' '    </div>' '  );' '}' > "$T/jsx_expr_and.tsx"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      {items.map(renderItem)}' \
  '      <span>text</span>' '    </div>' '  );' '}' > "$T/jsx_expr_map.tsx"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      {items.map((item) =>' \
  '          <Item key={item} />' '        )}' '      <span>text</span>' '    </div>' '  );' '}' > "$T/jsx_expr_block.tsx"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      {/* explanation' \
  '          middle line of the comment' '          continues here */ fallback}' '      <span>text</span>' \
  '    </div>' '  );' '}' > "$T/jsx_comment_then_code.tsx"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      {/* note */' '        fallback}' \
  '      <span>text</span>' '    </div>' '  );' '}' > "$T/jsx_comment_split.tsx"
printf '%s\n' 'export function Comp() {' '  return (' '    <div>' '      <span>a</span>{/* note */}' \
  '      {/* note */ foo}' '    </div>' '  );' '}' > "$T/jsx_comment_mixed.tsx"
printf '%s\n' 'function f() {' '  if (x)' '  {/* empty */}' '  return 1;' '}' > "$T/block_stmt.ts"
cp "$T/block_stmt.ts" "$T/block_stmt.tsx"
# fixture, then the count it must report: every line is code except the interior
# comment line of jsx_comment_then_code; block statements are not JSX children.
while read -r f want; do
  R="$(mkrepo)"
  cp "$T/$f" "$R/"
  git -C "$R" add -A
  out="$(LOC_PATHS="*.${f##*.}" bash "$LB" "$R" </dev/null)"
  echo "$out" | grep -q "^$want tracked source lines" && ok "container with code counted: $f" || bad "container with code counted: $f" "$out"
done <<'CASES'
jsx_expr_and.tsx 8
jsx_expr_map.tsx 8
jsx_expr_block.tsx 10
jsx_comment_then_code.tsx 9
jsx_comment_split.tsx 9
jsx_comment_mixed.tsx 8
block_stmt.ts 5
block_stmt.tsx 5
CASES
rm -r "$T"

# --- tsx {foo && <Bar/>} is code ---
# A container holding JSX is still an expression: nothing in it becomes free.
R="$(mkrepo)"
cat > "$R/jsx_logical.tsx" <<'EOF'
export function Comp() {
  return <div>{foo && <Bar/>}</div>;
}
EOF
git -C "$R" add -A
out="$(LOC_PATHS='*.tsx' bash "$LB" "$R")"
# 3 lines of TSX code -> 3 counted lines
echo "$out" | grep -q "^3 tracked source lines" && ok "tsx logical-and JSX in container counted" || bad "tsx logical-and JSX in container counted" "$out"


# --- the brace stack is empty when a well-formed file ends (#10) ---
# The JSX frame stack and the template-interpolation state are separate, so a
# '}' was owned by branch order instead of by nesting: a container opened inside
# `${...}` had its closing brace claimed by the interpolation, and its frame was
# never popped. No count moves when that happens — after the leak the parser is
# in ordinary-JS mode, where nothing pops — so no count can catch it. The
# invariant has to be read off the parser itself: the embedded counter is
# extracted and js_lines traced for the stack depth it returns at.
stack_at_eof() {  # <fixture.tsx> -> "<counted lines> <frames left at EOF>"
  { awk "/<<'PY'/{f=1;next} /^rows = \[\]\$/{f=0} f" "$LB"
    cat <<'DRV'
depth = []
def trace(frame, event, arg):
    if event == "return" and frame.f_code.co_name == "js_lines":
        depth.append(len(frame.f_locals["jsx_stack"]))
    return trace
lines = open(sys.argv[1]).read().splitlines()
sys.settrace(trace)
n = js_lines(lines, is_jsx=True)
sys.settrace(None)
print(n, depth[-1])
DRV
  } | python3 - "$1"
}
T="$(mktemp -d)"
printf 'const view = <div>{`x ${<span>{value}</span>}`}</div>;\nconst a = 1;\nconst b = 2;\n/* real */\n' > "$T/interp_jsx.tsx"
printf 'const view = <div>{`x ${<span attr={q}>{value}</span>}`}</div>;\nconst a = 1;\nconst b = 2;\n/* real */\n' > "$T/interp_attr.tsx"
printf 'const view = <div>{`${<a>{b}</a>}`}</div>;\nconst a = 1;\nconst b = 2;\n/* real */\n' > "$T/interp_bare.tsx"
printf 'const view = <div>{`x ${<span>{value}</span>} y ${<i>{j}</i>}`}</div>;\nconst a = 1;\nconst b = 2;\n/* real */\n' > "$T/interp_twice.tsx"
for f in "$T"/interp_*.tsx; do
  # 3 code lines, the block comment free, and nothing left on the stack
  got="$(stack_at_eof "$f")"
  [ "$got" = "3 0" ] && ok "template interpolation holding JSX balances: $(basename "$f")" \
    || bad "template interpolation holding JSX balances: $(basename "$f")" "$got"
done
rm -r "$T"

# --- over budget: exit 1 ---
R="$(mkrepo)"
printf 'x = 1\ny = 2\nz = 3\n' > "$R/d.py"
git -C "$R" add -A
rc=0; out="$(LOC_PATHS='*.py' LOC_BUDGET=2 bash "$LB" "$R")" || rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "OVER BUDGET" && ok "over budget exits 1" || bad "over budget exits 1" "rc=$rc out=$out"

# --- zero counted lines is a measurement failure, not a pass ---
R="$(mkrepo)"
printf '# only a comment\n\n' > "$R/e.sh"
git -C "$R" add -A
rc=0; out="$(LOC_PATHS='*.sh' bash "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "zero counted source lines" && ok "zero total fails closed" || bad "zero total fails closed" "rc=$rc out=$out"

# --- unconfigured paths: loud refusal, not a default-everything sweep ---
R="$(mkrepo)"
printf 'x = 1\n' > "$R/f.py"
git -C "$R" add -A
rc=0; err="$(bash "$LB" "$R" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 64 ] && echo "$err" | grep -q "no source paths configured" && ok "unconfigured paths refuses loudly" || bad "unconfigured paths refuses loudly" "rc=$rc err=$err"

# --- go: comments and blanks are free, everything in a literal is code ---
# gocase NAME EXPECTED: the file body arrives on stdin. A raw string and a
# block comment both span lines, so each case is its own one-file repo.
gocase() {
  local r out; r="$(mkrepo)"
  cat > "$r/a.go"
  git -C "$r" add -A
  out="$(LOC_PATHS='*.go' bash "$LB" "$r" 2>&1)" || true
  echo "$out" | grep -q "^$2 tracked source lines" && ok "go $1" || bad "go $1" "want $2, got: $out"
}
gocase "comment line and blank are free" 1 <<'EOF'
// only a comment

x := 1
EOF
gocase "3-line block comment is free" 1 <<'EOF'
/*
 three
*/
x := 1
EOF
gocase "single-line block comment is free" 1 <<'EOF'
/* one line */
x := 1
EOF
gocase "4-line raw string counts 4" 4 <<'EOF'
s := `a
// not a comment
/* nor this */
b`
EOF
# a scanner that ended the line at the // in the URL would never see the backtick, so the next line
# would read as a comment: 1 instead of 2
gocase "// inside a double-quoted string is code" 2 <<'EOF'
// c
u := "http://x" + `
// raw payload`
EOF
gocase "/* inside a raw string does not open a comment" 3 <<'EOF'
s := `/*`
x := 1
y := 2
EOF
gocase "slash as a rune is code" 2 <<'EOF'
r := '/'
// c
q := '/'
EOF
gocase "escaped quote keeps the string open" 1 <<'EOF'
s := "a\"//b"
// c
EOF
# closing the string at the escaped quote would open a raw string that swallows the next line
gocase "escaped quote before a backtick keeps the string open" 1 <<'EOF'
s := "a\"`"
// c
EOF
gocase "rune quote does not open a string" 2 <<'EOF'
q := '"'
r := '\''
// c
EOF
gocase "code then trailing block comment counts" 1 <<'EOF'
x := 1 /* trailing */
EOF
gocase "code then trailing line comment counts" 1 <<'EOF'
x := 1 // trailing
EOF
gocase "block comment opened after code: first line counts, middle free" 2 <<'EOF'
x := 1 /* opens
middle
still middle */
y := 2
EOF
gocase "code after a block close counts" 1 <<'EOF'
/*
 c
*/ x := 1
EOF
# Go ends a // comment at \n only: U+2028 inside one is not a line break, so the /* after it is comment text
# and the two code lines stay counted (str.splitlines() would open a block comment there and hide them)
# input redirected, not piped: a pipeline would run gocase in a subshell, where bad() cannot fail the suite
gocase "U+2028 inside a // comment does not open a block comment" 3 < <(printf 'x := 1\n// note\xe2\x80\xa8/*\ny := 2\nz := 3\n// */\n')
gocase "CRLF line endings count the same" 2 < <(printf 'x := 1\r\n// note\r\ny := 2\r\n')
# a /* inside a double-quoted string opens nothing: the next line is code, then a closing // */ is a comment
gocase "/* inside a double-quoted string does not open a comment" 2 <<'EOF'
s := "/*"
y := 2
// */
EOF
# a block comment open at EOF hands back the opener line and the lines it ate,
# as js_lines does: x, the opener, foo() and bar() are all counted
gocase "unterminated /* at EOF returns its swallowed lines" 4 <<'EOF'
x
/* unterminated
foo()
bar()
EOF
gocase "// inside a block comment stays free" 1 <<'EOF'
/*
// still free
*/
x := 1
EOF
gocase "raw string then comment on its closing line counts" 2 <<'EOF'
s := `a
b` // trailing
EOF
gocase "a doc comment before an ordinary import is free" 2 <<'EOF'
package p
// fmt formats
import "fmt"
EOF

# --- go profile: go list names the cgo files, whose comments all count (a preamble is C source) ---
# cgorepo: a stamped-looking go-profile module, its one file a.go from stdin
cgorepo() {
  local r; r="$(mkrepo)"
  printf '{"profile": "go"}\n' > "$r/.quality-kit.json"
  printf 'module example.com/cg\n\ngo %s\n' "${GO_VERSION%.*}" > "$r/go.mod"
  cat > "$r/a.go"
  git -C "$r" add -A
  echo "$r"
}
# cgocase NAME EXPECTED — a.go from stdin, counted in a go-profile module
cgocase() {
  local r out; r="$(cgorepo)"
  out="$(LOC_PATHS='*.go' bash "$LB" "$r" 2>&1)" || true
  echo "$out" | grep -q "^$2 tracked source lines" && ok "go cgo: $1" || bad "go cgo: $1" "want $2, got: $out"
}
# shellcheck source=go/PINS
. "$DIR/../go/PINS"
# shellcheck source=go/toolchain-test.sh
. "$DIR/../go/toolchain-test.sh"
GOMISS="$(go_missing go)"
if [ -n "$GOMISS" ]; then
  go_unavailable "go cgo cases (go list names the cgo files)" "$GOMISS"
else
# package, import and func lines, plus every comment line of the file: the preamble and the doc comment
cgocase "a cgo file's preamble and documentation both count" 8 <<'EOF'
package p

/*
#include <stdlib.h>

int two(void) { return 2; }
*/
import "C"

// Two returns two.
func Two() int { return int(C.two()) }
EOF
# `import` and "C" on lines of their own: a line scanner looking for `import "C"` misses it, go does not
cgocase "import and \"C\" on split lines is a cgo file" 4 <<'EOF'
package p

// #include <stdlib.h>
import
"C"
EOF
# a "C" argument in a pure-Go file is just a string: its comments stay free. The call starts its own
# line, so a scanner keyed on lines starting with `import` and holding "C" would charge the comment.
cgocase "an importGrade(\"C\") call in a pure-Go file does not charge its comments" 6 <<'EOF'
package p

// Grade returns the pass mark.
func Grade() string {
importGrade("C")
return "C"
}

func importGrade(s string) string { return s }
EOF
# go list failing (here on a go.mod it cannot parse) fails the budget closed, naming the step
R="$(cgorepo <<'EOF'
package p
EOF
)"
printf 'module example.com/cg\n\ngo 1.27\n\nrequire (\n' > "$R/go.mod"
rc=0; out="$(LOC_PATHS='*.go' bash "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "cannot tell cgo files from pure Go — go list" && ! echo "$out" | grep -q "tracked source lines" \
  && ok "go cgo: go list failing fails the budget closed" || bad "go cgo: go list failing fails the budget closed" "rc=$rc out=$out"
fi
# no go on PATH in the go profile: fails closed too, never counting every file as pure Go (needs no go)
NG="$(mktemp -d)"
for t in bash python3 git mktemp rm cat grep; do ln -s "$(command -v "$t")" "$NG/$t"; done
R="$(cgorepo <<'EOF'
package p
EOF
)"
rc=0; out="$(PATH="$NG" LOC_PATHS='*.go' "$NG/bash" "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "go is not on PATH" && ! echo "$out" | grep -q "tracked source lines" \
  && ok "go cgo: no go on PATH fails the budget closed" || bad "go cgo: no go on PATH fails the budget closed" "rc=$rc out=$out"
# outside the go profile a .go file is counted as pure Go, with no go needed
R="$(mkrepo)"; printf 'package p\n// a comment\n' > "$R/a.go"; git -C "$R" add -A
rc=0; out="$(PATH="$NG" LOC_PATHS='*.go' "$NG/bash" "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "^1 tracked source lines" \
  && ok "go: outside the go profile .go files count as pure Go without go" || bad "go: outside the go profile .go files count as pure Go without go" "rc=$rc out=$out"

# --- FACTORY_GATE short-circuits before any measurement (#15) ---
# The factory's gate mounts a content snapshot with no .git, so `git ls-files` fails
# and the budget cannot be measured there. Without the skip this exits 1 and a
# fail-closed gate deadlocks the repo. Two properties, not one: that it skips, AND
# that it emits no summary line — consumers parse that line, and a number nothing
# measured is worse than no number.
R="$(mkrepo)"
printf 'x = 1\n' > "$R/a.py"
git -C "$R" add -A
rm -r "$R/.git"   # what the gate's snapshot looks like: content, no history
rc=0; out="$(LOC_PATHS='*.py' FACTORY_GATE=1 bash "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "unmeasurable in gate" \
  && ! echo "$out" | grep -q "tracked source lines" \
  && ok "FACTORY_GATE skips before measuring, and prints no summary line" \
  || bad "FACTORY_GATE skip" "rc=$rc out=$out"

# --- gate-ness is never INFERRED from git failing (#15) ---
# The same unmeasurable tree without the flag must still refuse. If a broken git
# implied "in a gate", any broken git anywhere would silently disarm the budget.
R="$(mkrepo)"
printf 'x = 1\n' > "$R/a.py"
git -C "$R" add -A
rm -r "$R/.git"
# `FACTORY_GATE=` explicitly, not merely absent from the caller: this suite can itself be
# run INSIDE the gate container, which injects `FACTORY_GATE=1`. Inheriting it would put
# this case into gate mode and red it for a reason unrelated to the code under test — a
# test asserting "without the flag" has to establish that, not assume the ambient shell.
rc=0; out="$(FACTORY_GATE= LOC_PATHS='*.py' bash "$LB" "$R" 2>&1)" || rc=$?
[ "$rc" != 0 ] && ok "an unmeasurable tree without the flag still refuses" \
  || bad "no-flag refusal" "passed without FACTORY_GATE: out=$out"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
