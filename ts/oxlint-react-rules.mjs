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
// ponytail: top-level bindings only; onReact() below reads the whole file.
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
// Aliases the file declares are onReact()'s job below.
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

// What a value may be, as a list: the name of a React export, "*" for react itself, UNKNOWN for a
// value this file does not show. Nothing at all means it is certainly not React's.
const UNKNOWN = "?";
const FOREIGN_VALUES = new Set([
  "ArrayExpression",
  "ArrowFunctionExpression",
  "BinaryExpression",
  "ClassDeclaration",
  "ClassExpression",
  "FunctionDeclaration",
  "FunctionExpression",
  "JSXElement",
  "JSXFragment",
  "Literal",
  "ObjectExpression",
  "TemplateLiteral",
  "UnaryExpression",
]);

// The expressions an expression passes on: every branch of `a ? b : c`, `a ?? b`, and so on.
const PASSED_ON = {
  AssignmentExpression: (n) => [n.right],
  AwaitExpression: (n) => [n.argument],
  ChainExpression: (n) => [n.expression],
  ConditionalExpression: (n) => [n.consequent, n.alternate],
  LogicalExpression: (n) => [n.left, n.right],
  ParenthesizedExpression: (n) => [n.expression],
  SequenceExpression: (n) => [n.expressions.at(-1)],
  TSAsExpression: (n) => [n.expression],
  TSNonNullExpression: (n) => [n.expression],
  TSSatisfiesExpression: (n) => [n.expression],
  TSTypeAssertion: (n) => [n.expression],
};

// The name a member access or a destructured property reads: `a.b`, `a["b"]`, `{ b: c }`.
const keyName = (key, computed) => {
  if (key.type === "Literal") {
    return String(key.value);
  }
  return computed || key.type !== "Identifier" ? UNKNOWN : key.name;
};

const fromModule = (source) => {
  if (source?.type !== "Literal") {
    return [UNKNOWN];
  }
  return source.value === "react" ? ["*"] : [];
};

// A name whose value the file does not show is taken at its word: `React`, `useEffect`, and
// `React.useEffect` where the file assigns that member.
const byName = (name) =>
  name === "React" ? "*" : name.replace(/^React\./u, "");

// What a name is where the file does not declare it.
const fromOutside = (name) => [byName(name), UNKNOWN];

// Reading `key` off each of `values`; `window.React` is React by the same word.
const member = (values, key) =>
  values.map((value) => {
    if (value === "*") {
      return key === "default" ? "*" : key;
    }
    return key === "React" ? "*" : UNKNOWN;
  });

// Whether the file declares the name `id` where `id` stands, so that it is not the global one.
const isDeclared = (context, id) => {
  let scope = context.sourceCode.getScope(id);
  while (scope && !scope.set.get(id.name)?.defs.length) {
    scope = scope.upper;
  }
  return Boolean(scope);
};

// What `node` may be; `names(id)` is what the identifier `id` may be. An unknown value stays
// UNKNOWN beside its name, so a second name for it is taken at its word too.
const valuesOf = (node, names) => {
  if (!node) {
    return [UNKNOWN];
  }
  if (node.type in PASSED_ON) {
    return PASSED_ON[node.type](node).flatMap((n) => valuesOf(n, names));
  }
  if (FOREIGN_VALUES.has(node.type)) {
    return [];
  }
  switch (node.type) {
    case "Identifier": {
      return names(node);
    }
    case "MemberExpression": {
      const key = keyName(node.property, node.computed);
      return [
        ...member(valuesOf(node.object, names), key),
        ...(node.object.type === "Identifier"
          ? names({ member: true, name: `${node.object.name}.${key}` })
          : []),
      ];
    }
    case "ImportExpression": {
      return fromModule(node.source);
    }
    case "CallExpression": {
      return node.callee.name === "require"
        ? fromModule(node.arguments[0])
        : [UNKNOWN];
    }
    default: {
      return [UNKNOWN];
    }
  }
};

// `[name, value]` for each name a pattern binds, `value` giving what it may be once `names` is
// known. A default (`{ a = R }`) is one more value, never instead of the other.
const patternBindings = (pattern, value) => {
  switch (pattern?.type) {
    case "Identifier": {
      return [[pattern.name, value]];
    }
    case "MemberExpression": {
      // `React.useEffect = useEffect` is kept under the name "React.useEffect".
      const key = keyName(pattern.property, pattern.computed);
      return pattern.object.type === "Identifier" && key !== UNKNOWN
        ? [[`${pattern.object.name}.${key}`, value]]
        : [];
    }
    case "AssignmentPattern": {
      return patternBindings(pattern.left, (names) => [
        ...value(names),
        ...valuesOf(pattern.right, names),
      ]);
    }
    case "ArrayPattern": {
      return pattern.elements.flatMap((e) =>
        patternBindings(e?.argument ?? e, () => [UNKNOWN])
      );
    }
    case "ObjectPattern": {
      return pattern.properties.flatMap((p) =>
        p.type === "RestElement"
          ? patternBindings(p.argument, value)
          : patternBindings(p.value, (names) =>
              member(value(names), keyName(p.key, p.computed))
            )
      );
    }
    default: {
      return [];
    }
  }
};

const importBindings = (node) =>
  node.specifiers.map((s) => [
    s.local.name,
    () =>
      s.type === "ImportSpecifier"
        ? member(fromModule(node.source), s.imported.name ?? s.imported.value)
        : fromModule(node.source),
  ]);

// What every name of the file may be: the union over all its bindings, wherever they are and
// whichever runs first. Repeated until nothing is added, so an alias of an alias is followed in
// any order; the lists only grow and are drawn from the names in the file, so it ends.
// Where the file does not declare a name, it is the global one as well: a `const React = {}` in
// one function says nothing about the React of another.
const solve = (context, bindings) => {
  const names = new Map(bindings.map(([name]) => [name, new Set()]));
  const lookup = (id) => {
    const known = names.get(id.name);
    if (id.member) {
      return [...(known ?? [])];
    }
    if (!known) {
      return fromOutside(id.name);
    }
    return id.exported || isDeclared(context, id)
      ? [...known]
      : [...known, ...fromOutside(id.name)];
  };
  let grew = true;
  while (grew) {
    grew = false;
    for (const [name, value] of bindings) {
      const known = names.get(name);
      const before = known.size;
      // In `var React = React ?? {}` the inner React may also be the one from outside the file.
      const outer = (id) =>
        id.name === name ? [...known, ...fromOutside(name)] : lookup(id);
      for (const v of value(outer)) {
        known.add(v);
        if (v === UNKNOWN) {
          known.add(byName(name));
        }
      }
      grew ||= known.size > before;
    }
  }
  return lookup;
};

// What each name an `export` statement hands on may be, one list per name, so that a burn-down
// counts every added one. A caller in another file sees only a repo path, so its call cannot be
// recognised there.
const exportedValues = (node, names) => {
  if (node.type === "ExportAllDeclaration") {
    return [fromModule(node.source)];
  }
  if (node.type === "ExportDefaultDeclaration") {
    return [valuesOf(node.declaration, names)];
  }
  if (node.source) {
    return node.specifiers.map((s) =>
      member(fromModule(node.source), keyName(s.local, false))
    );
  }
  return [
    ...node.specifiers.map((s) => s.local),
    ...(node.declaration?.declarations ?? []).flatMap((d) =>
      patternBindings(d.id).map(([name]) => ({
        exported: true,
        name,
        type: "Identifier",
      }))
    ),
  ].map((n) => valuesOf(n, names));
};

// Runs `check(names, node)` for every call and exported name of the file, `names` being the React
// exports it may be ("*" for react itself). It is a may-analysis that ignores order and scope: a
// name is a hook if any binding or assignment of it in the file may be one, or if it is the
// global one there, so another meaning elsewhere never hides a call. The lookup by name stays beside it, so it can only add reports.
// ponytail: one file, and values that pass through a call, an object literal or an array
// are not followed, and a member only from `Name.key = value`; more needs a program-wide
// data-flow analysis, not a lint rule.
const onReact = (context, check) => {
  const bindings = [];
  const uses = [];
  const bind = (pattern, node) => {
    bindings.push(
      ...patternBindings(pattern, (names) => valuesOf(node, names))
    );
  };
  const onFunction = (node) => {
    if (node.type === "FunctionDeclaration" && node.id) {
      bind(node.id, node);
    }
    for (const p of node.params) {
      bind(p);
    }
  };
  const onUse = (node) => {
    uses.push(node);
  };
  return {
    ArrowFunctionExpression: onFunction,
    AssignmentExpression(node) {
      bind(node.left, node.right);
    },
    CallExpression: onUse,
    ClassDeclaration(node) {
      bind(node.id, node);
    },
    ExportAllDeclaration: onUse,
    ExportDefaultDeclaration: onUse,
    ExportNamedDeclaration: onUse,
    FunctionDeclaration: onFunction,
    FunctionExpression: onFunction,
    ImportDeclaration(node) {
      bindings.push(...importBindings(node));
    },
    "Program:exit"() {
      const names = solve(context, bindings);
      for (const node of uses) {
        if (node.type === "CallExpression") {
          const called = valuesOf(node.callee, names);
          // Calling react itself is not a call of any export.
          const hooks = called.filter((name) => name !== "*");
          check(new Set([reactCallee(context, node), ...hooks]), node);
        } else {
          for (const values of exportedValues(node, names)) {
            check(new Set(values), node);
          }
        }
      }
    },
    TSImportEqualsDeclaration(node) {
      const { expression } = node.moduleReference;
      bindings.push([node.id.name, () => fromModule(expression)]);
    },
    VariableDeclarator(node) {
      bind(node.id, node.init);
    },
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
      return onReact(context, (names, node) => {
        const name = [...names].find((n) => EFFECT_HOOKS.has(n));
        if (name) {
          report(
            context,
            node,
            "no-use-effect",
            `${name} is off-limits outside an effects/ directory: it is usually derived state (compute it during render), an event handler (move the code there) or data fetching (use a server component or route). A real subscription to an external system goes in effects/ as a named hook with its own test.`
          );
        } else if (names.has("*")) {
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
      return onReact(context, (names, node) => {
        if (names.has("forwardRef")) {
          report(
            context,
            node,
            "react19-no-forwardref",
            "React 19 passes ref as a regular prop; take ref from props instead of wrapping the component in forwardRef()"
          );
        } else if (names.has("useContext")) {
          report(
            context,
            node,
            "react19-no-forwardref",
            "React 19's use() replaces useContext()"
          );
        } else if (names.has("*")) {
          report(
            context,
            node,
            "react19-no-forwardref",
            "Exporting the whole of react from a repo file hides forwardRef and useContext from this rule in every file that imports it; import from react where it is used."
          );
        }
      });
    },
  },
  "rerender-lazy-state-init": {
    create(context) {
      return onReact(context, (names, node) => {
        const [initial] = node.arguments ?? [];
        if (
          names.has("useState") &&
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
      });
    },
  },
};

export default { meta: { name: PLUGIN }, rules };
