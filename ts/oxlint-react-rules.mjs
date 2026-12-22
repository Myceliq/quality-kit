// quality-kit stamped file — do not edit in the repo; change the kit instead.
// What: the oxlint JS plugin behind the `custom` rows of ts/react-rules/coverage.json,
//       one rule per Vercel React rule a machine can decide, named after that
//       rule's id. Where: stamped beside oxlint.config.ts in nextjs-profile repos.
// Why:  no oxlint rule covers these, and each one here is proved on its own
//       vendored incorrect and correct examples by ts/react-rules.test.sh.
//       oxlint prints a plugin rule as `quality-kit(<id>)`, so every message
//       ends with the `quality-kit/<id>` name the config and coverage.json use.
//       no-use-effect is the one rule not named after a Vercel rule: it bans a
//       primitive rather than deciding one rule's examples, and its own test is
//       ts/no-use-effect.test.sh.

import path from "node:path";

const PLUGIN = "quality-kit";
// The lint root: stamp.sh writes this plugin beside oxlint.config.ts at the repo
// root, so its own directory does not move with the directory oxlint runs from.
const ROOT = import.meta.dirname;
// A directory segment named `effects`, matched on the path relative to ROOT, so a
// checkout that itself sits under a directory called `effects` is still checked.
// Either separator, since path.relative returns `\` on Windows.
const EFFECTS_DIR = /(?:^|[/\\])effects[/\\]/u;
const EFFECT_HOOKS = new Set(["useEffect", "useLayoutEffect"]);
const SCROLL_BLOCKING_EVENTS = new Set([
  "mousewheel",
  "touchmove",
  "touchstart",
  "wheel",
]);
// addEventListener(type, listener, options): the options are the third argument.
const OPTIONS_INDEX = 2;
const WORD = /[$A-Z_a-z][\w$]*/gu;

const report = (context, node, id, text) => {
  context.report({ message: `${text} (${PLUGIN}/${id})`, node });
};

// What one top-level statement binds: `[name, binding]` pairs.
const statementBindings = (statement) => {
  const node =
    ((statement.type === "ExportNamedDeclaration" ||
      statement.type === "ExportDefaultDeclaration") &&
      statement.declaration) ||
    statement;
  if (node.type === "ImportDeclaration") {
    return node.specifiers.map((s) => {
      const imported =
        s.type === "ImportSpecifier"
          ? (s.imported.name ?? s.imported.value)
          : "*";
      // `{ default as R }` is the default import spelled out.
      return [
        s.local.name,
        {
          from: node.source.value,
          imported: imported === "default" ? "*" : imported,
        },
      ];
    });
  }
  if (node.type === "FunctionDeclaration" && node.id) {
    return [[node.id.name, { from: "" }]];
  }
  return node.type === "VariableDeclaration"
    ? node.declarations
        .filter((d) => d.id.type === "Identifier")
        .map((d) => [d.id.name, { from: "" }])
    : [];
};

// One index per file, keyed by its syntax tree: every call looks its name up.
const indexes = new WeakMap();

// How the top level of this file binds `name`: `{ from, imported }` for an import
// (`imported` is "*" for a namespace or default import), `{ from: "" }` for a local
// function or variable declaration, undefined when nothing binds it.
// ponytail: top-level bindings only; trace() below reads scopes.
const binding = (context, name) => {
  const { ast } = context.sourceCode;
  let index = indexes.get(ast);
  if (!index) {
    // Reversed, so the first statement to bind a name wins.
    index = new Map(ast.body.flatMap(statementBindings).toReversed());
    indexes.set(ast, index);
  }
  return index.get(name);
};

// Whether `name` is bound at the top level to a namespace or default import of "react".
const isReactImport = (context, name) => {
  const b = binding(context, name);
  return b?.from === "react" && b.imported === "*";
};

// The React export a call to `f(...)` or `ns.f(...)` invokes; "" for any other callee.
// Aliases the file declares are trace()'s job below.
// An unqualified name counts as React's unless the file binds it to an import from
// another module or declares it locally (the vendored examples import nothing), and
// a name imported from "react" under an alias resolves to the export it aliases. A
// qualified call counts when its object is an unbound global `React` or a namespace
// or default import of "react" (#120: `const React = { useState }` is not React).
const reactCallee = (context, call) => {
  const { callee } = call;
  if (callee.type === "Identifier") {
    const b = binding(context, callee.name);
    if (!b) {
      return callee.name;
    }
    return b.from === "react" && b.imported !== "*" ? b.imported : "";
  }
  if (
    callee.type === "MemberExpression" &&
    !callee.computed &&
    callee.object.type === "Identifier" &&
    ((callee.object.name === "React" && !binding(context, "React")) ||
      isReactImport(context, callee.object.name))
  ) {
    return callee.property.name;
  }
  return "";
};

const REACT = { from: "react", imported: "*" };
// A value that is certainly not React's, against undefined for one that cannot be traced.
const FOREIGN = { from: "", imported: "" };
const FOREIGN_VALUES = new Set([
  "ArrowFunctionExpression",
  "ClassExpression",
  "FunctionExpression",
  "Literal",
  "ObjectExpression",
]);
// TypeScript wrappers that change a value's type and not the value.
const TYPE_WRAPPERS = new Set([
  "ParenthesizedExpression",
  "TSAsExpression",
  "TSNonNullExpression",
  "TSSatisfiesExpression",
  "TSTypeAssertion",
]);

// The name a member access or a destructured property reads: `a.b`, `a["b"]`, `{ b: c }`.
const keyName = (key, computed) => {
  if (key.type === "Literal") {
    return String(key.value);
  }
  return computed || key.type !== "Identifier" ? "" : key.name;
};

const isReactModule = (source) =>
  source?.type === "Literal" && source.value === "react";

// What reading `key` off `b` gives: an export of react, or react again for `default`.
const member = (b, key) => {
  if (b === FOREIGN) {
    return FOREIGN;
  }
  if (b?.imported !== "*" || !key) {
    return;
  }
  return key === "default" ? REACT : { from: "react", imported: key };
};

// What `const <pattern> = <value>` binds `name` to. `valueOf` traces a default (`{ a = R }`).
const fromPattern = (pattern, value, name, valueOf) => {
  if (pattern.type === "Identifier") {
    return pattern.name === name ? value : undefined;
  }
  if (pattern.type === "AssignmentPattern") {
    const { left, right } = pattern;
    return fromPattern(left, value ?? valueOf(right), name, valueOf);
  }
  if (pattern.type !== "ObjectPattern") {
    return;
  }
  for (const p of pattern.properties) {
    const found =
      p.type === "RestElement"
        ? fromPattern(p.argument, value, name, valueOf)
        : fromPattern(
            p.value,
            member(value, keyName(p.key, p.computed)),
            name,
            valueOf
          );
    if (found) {
      return found;
    }
  }
};

const fromImport = ({ node, parent }) => {
  if (node.type === "TSImportEqualsDeclaration") {
    return isReactModule(node.moduleReference?.expression) ? REACT : FOREIGN;
  }
  if (!isReactModule(parent.source)) {
    return FOREIGN;
  }
  return node.type === "ImportSpecifier"
    ? member(REACT, keyName(node.imported, false))
    : REACT;
};

// What one declaration of `name` binds it to.
const fromDeclaration = (def, name, valueOf) => {
  switch (def.type) {
    case "ImportBinding": {
      return fromImport(def);
    }
    case "Variable": {
      const { id, init } = def.node;
      return fromPattern(id, valueOf(init), name, valueOf);
    }
    case "Parameter": {
      for (const p of def.node.params) {
        const found = fromPattern(p, undefined, name, valueOf);
        if (found) {
          return found;
        }
      }
      return;
    }
    case "FunctionName":
    case "ClassName": {
      return FOREIGN;
    }
    default:
  }
};

// The nearest declaration that can be traced decides. One that cannot (`const React =
// window.React`, a parameter) does not mean "not React": the search goes on outwards, and a
// `React` nothing accounts for is React.
const fromName = (context, node, valueOf) => {
  const { name } = node;
  let declared = false;
  for (
    let scope = context.sourceCode.getScope(node);
    scope;
    scope = scope.upper
  ) {
    for (const def of scope.set.get(name)?.defs ?? []) {
      declared = true;
      const found = fromDeclaration(def, name, valueOf);
      if (found) {
        return found;
      }
    }
  }
  if (name === "React") {
    return REACT;
  }
  // The vendored examples import nothing, so an unbound name is React's export of that name.
  return declared ? undefined : { from: "react", imported: name };
};

// The React value an expression is, followed through the aliases the file declares:
// `const R = React`, `const { useState: s } = React`, `const s = React.useState`. `imported` is
// the export, "*" for the module itself, "" when the value is certainly not React's; undefined
// when it cannot be traced. It only ever adds to what reactCallee() reports.
// ponytail: single file and declarations only. A later assignment (`R = React`), a value built
// by a function or a conditional, and an import from a repo file that re-exports react are not
// followed; reexports() below reports that last one in the file that does it.
const trace = (context, node, depth = 0) => {
  if (!node || depth > 20) {
    return;
  }
  if (TYPE_WRAPPERS.has(node.type)) {
    return trace(context, node.expression, depth + 1);
  }
  if (node.type === "Identifier") {
    return fromName(context, node, (init) => trace(context, init, depth + 1));
  }
  if (node.type === "MemberExpression") {
    return member(
      trace(context, node.object, depth + 1),
      keyName(node.property, node.computed)
    );
  }
  if (FOREIGN_VALUES.has(node.type)) {
    return FOREIGN;
  }
  const source =
    node.type === "AwaitExpression"
      ? node.argument.type === "ImportExpression" && node.argument.source
      : node.type === "CallExpression" &&
        node.callee.name === "require" &&
        node.arguments[0];
  if (source?.type !== "Literal") {
    return;
  }
  return isReactModule(source) ? REACT : FOREIGN;
};

// The React exports a call may invoke: by name, and through an alias.
const reactCallees = (context, call) =>
  new Set([
    reactCallee(context, call),
    trace(context, call.callee)?.imported ?? "",
  ]);

// The names a declaration's pattern binds.
const patternNames = (pattern) => {
  if (pattern?.type === "Identifier") {
    return [pattern];
  }
  if (pattern?.type === "AssignmentPattern") {
    return patternNames(pattern.left);
  }
  return pattern?.type === "ObjectPattern"
    ? pattern.properties.flatMap((p) => patternNames(p.argument ?? p.value))
    : [];
};

// The React exports an `export` statement hands on, "*" for the whole module. A caller in
// another file sees only a repo path, so its call cannot be recognised there.
const reexports = (context, node) => {
  if (node.source) {
    if (!isReactModule(node.source)) {
      return [];
    }
    return node.type === "ExportAllDeclaration"
      ? ["*"]
      : node.specifiers.map((s) =>
          keyName(s.local, false).replace(/^default$/u, "*")
        );
  }
  const exported =
    node.type === "ExportDefaultDeclaration"
      ? [node.declaration]
      : [
          ...(node.specifiers ?? []).map((s) => s.local),
          ...(node.declaration?.declarations ?? []).flatMap((d) =>
            patternNames(d.id)
          ),
        ];
  return exported.flatMap((e) => trace(context, e)?.imported ?? []);
};

// Runs `check(name, node)` on every React export this file calls or exports.
const onReact = (context, check) => {
  const onExport = (node) => {
    for (const name of new Set(reexports(context, node))) {
      check(name, node);
    }
  };
  return {
    CallExpression(node) {
      for (const name of reactCallees(context, node)) {
        // Calling the module itself is not a call of any export.
        check(name === "*" ? "" : name, node);
      }
    },
    ExportAllDeclaration: onExport,
    ExportDefaultDeclaration: onExport,
    ExportNamedDeclaration: onExport,
  };
};

// The method name `m` of a call to `x.m(...)`; "" for any other callee.
const methodName = (call) => {
  const { callee } = call;
  if (callee.type === "MemberExpression" && !callee.computed) {
    return callee.property.name;
  }
  return "";
};

const words = (context, node) =>
  new Set(context.sourceCode.getText(node).match(WORD));

const isAwaitedDeclaration = (statement) =>
  statement.type === "VariableDeclaration" &&
  statement.declarations.length === 1 &&
  statement.declarations[0].init?.type === "AwaitExpression";

// Consecutive `const x = await ...` declarations in one statement list, where a
// later await reads no name an earlier one in the run declared. Read as text, so
// a name that only appears in a string still counts as read: a missed report,
// never a false one. Bare `await save();` statements are left alone — their
// order is usually the point.
// ponytail: names, not scopes — a shadowing callback parameter reads as a
// dependency; resolve references through context.sourceCode.getScope if it matters.
const checkAwaits = (context, statements) => {
  let declared = new Set();
  for (const statement of statements) {
    if (isAwaitedDeclaration(statement)) {
      const [declarator] = statement.declarations;
      const read = words(context, declarator.init);
      if (declared.size > 0 && ![...declared].some((n) => read.has(n))) {
        report(
          context,
          statement,
          "async-parallel",
          "This await reads nothing the await before it produced, so the two run one after the other; start them together with Promise.all()"
        );
      }
      declared = new Set([...declared, ...words(context, declarator.id)]);
    } else {
      declared = new Set();
    }
  }
};

const rules = {
  "async-parallel": {
    create(context) {
      return {
        BlockStatement(node) {
          checkAwaits(context, node.body);
        },
        Program(node) {
          checkAwaits(context, node.body);
        },
      };
    },
  },
  "client-passive-event-listeners": {
    create(context) {
      return {
        CallExpression(node) {
          const [type] = node.arguments;
          if (
            methodName(node) === "addEventListener" &&
            node.arguments.length <= OPTIONS_INDEX &&
            type?.type === "Literal" &&
            SCROLL_BLOCKING_EVENTS.has(type.value)
          ) {
            report(
              context,
              node,
              "client-passive-event-listeners",
              "A touch or wheel listener without options makes scrolling wait for it; pass { passive: true }, or { passive: false } when it calls preventDefault()"
            );
          }
        },
      };
    },
  },
  "js-flatmap-filter": {
    create(context) {
      return {
        CallExpression(node) {
          const [predicate] = node.arguments;
          const { object } = node.callee;
          if (
            methodName(node) === "filter" &&
            node.arguments.length === 1 &&
            predicate.type === "Identifier" &&
            predicate.name === "Boolean" &&
            object.type === "CallExpression" &&
            methodName(object) === "map"
          ) {
            report(
              context,
              node,
              "js-flatmap-filter",
              ".map(...).filter(Boolean) builds an intermediate array and iterates twice; use .flatMap() and return [] for the dropped items"
            );
          }
        },
      };
    },
  },
  "no-use-effect": {
    create(context) {
      if (EFFECTS_DIR.test(path.relative(ROOT, context.filename))) {
        return {};
      }
      return onReact(context, (name, node) => {
        if (EFFECT_HOOKS.has(name)) {
          report(
            context,
            node,
            "no-use-effect",
            `${name} is off-limits outside an effects/ directory: it is usually derived state (compute it during render), an event handler (move the code there) or data fetching (use a server component or route). A real subscription to an external system goes in effects/ as a named hook with its own test.`
          );
        } else if (name === "*") {
          report(
            context,
            node,
            "no-use-effect",
            "Exporting the whole of react from a repo file hides useEffect from this rule in every file that imports it; import from react where it is used."
          );
        }
      });
    },
  },
  "react19-no-forwardref": {
    create(context) {
      return onReact(context, (name, node) => {
        if (name === "forwardRef") {
          report(
            context,
            node,
            "react19-no-forwardref",
            "React 19 passes ref as a regular prop; take ref from props instead of wrapping the component in forwardRef()"
          );
        } else if (name === "useContext") {
          report(
            context,
            node,
            "react19-no-forwardref",
            "React 19's use() replaces useContext()"
          );
        }
      });
    },
  },
  "rerender-lazy-state-init": {
    create(context) {
      return {
        CallExpression(node) {
          const [initial] = node.arguments;
          if (
            reactCallees(context, node).has("useState") &&
            (initial?.type === "CallExpression" ||
              initial?.type === "NewExpression")
          ) {
            report(
              context,
              node,
              "rerender-lazy-state-init",
              "useState runs this initial-value call on every render; pass a function instead, useState(() => ...)"
            );
          }
        },
      };
    },
  },
};

export default { meta: { name: PLUGIN }, rules };
