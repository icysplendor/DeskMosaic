import { diffChars } from "diff";
import MarkdownIt from "markdown-it";
import { digest, encode, id } from "./core.mjs";

const parser = new MarkdownIt();
const check = (ok, error = "invalid_request", details = {}) => {
  if (!ok) throw Object.assign(new Error(error), { details });
};
const revision = (text) => digest(encode(text));
const position = (text, i) => text.slice(0, i).split("\n").length;
const validId = (x) => typeof x === "string" && /^[\w-]+$/.test(x);

function sections(text) {
  const tokens = parser.parse(text, {}),
    headings = [];
  for (const [i, t] of tokens.entries())
    if (t.type === "heading_open" && t.level === 0)
      headings.push({
        title: tokens[i + 1].content,
        level: Number(t.tag[1]),
        line: t.map[0] + 1,
      });
  const count = text.split("\n").length;
  for (let i = 0; i < headings.length; i++) {
    const h = headings[i];
    h.end = count;
    for (let j = i + 1; j < headings.length; j++)
      if (headings[j].level <= h.level) {
        h.end = headings[j].line - 1;
        break;
      }
  }
  return headings;
}
function range(text, a) {
  const lines = text.split("\n");
  let { line = 1, end = lines.length } = a;
  if (a.section !== undefined) {
    const found = sections(text).filter((h) => h.title === a.section);
    check(found.length === 1, "ambiguous_section", { found });
    ({ line, end } = found[0]);
  }
  check(
    Number.isInteger(line) &&
      Number.isInteger(end) &&
      line > 0 &&
      end >= line &&
      end <= lines.length,
  );
  const start = line === 1 ? 0 : lines.slice(0, line - 1).join("\n").length + 1;
  return [start, start + lines.slice(line - 1, end).join("\n").length];
}
function locate(text, e) {
  check(typeof e.new_text === "string");
  const [from, to] = range(text, e);
  const source = text.slice(from, to);
  if (e.kind === "insert") return { start: from, old: "", value: e.new_text };
  if (e.kind === "range") {
    check(source === e.old_text, "conflict");
    return { start: from, old: source, value: e.new_text };
  }
  const old = e.old_text;
  check(typeof old === "string" && old.length);
  const first = source.indexOf(old);
  check(
    first >= 0 && source.indexOf(old, first + 1) < 0,
    "expected_unique_match",
    {
      lines: source
        .split("\n")
        .flatMap((s, i) =>
          s.includes(old.split("\n")[0]) ? [i + position(text, from)] : [],
        )
        .slice(0, 20),
    },
  );
  return { start: from + first, old, value: e.new_text };
}
function changes(before, after) {
  const parts = diffChars(before, after, { maxEditLength: 3000, timeout: 150 });
  check(parts, "revision_too_different");
  let offset = 0,
    out = [],
    current;
  for (const p of parts) {
    if (!p.added && !p.removed) {
      offset += p.value.length;
      current = null;
      continue;
    }
    if (!current) {
      current = { start: offset, old: "", value: "" };
      out.push(current);
    }
    if (p.added) current.value += p.value;
    else {
      current.old += p.value;
      offset += p.value.length;
    }
  }
  return out;
}
export function patch(base, current, edits) {
  check(Array.isArray(edits) && edits.length > 0 && edits.length <= 100);
  const external = base === current ? [] : changes(base, current);
  const ops = edits
    .map((e) => locate(base, e))
    .sort((a, b) => a.start - b.start);
  return applyOperations(current, ops, external);
}
function applyOperations(current, ops, external = []) {
  let result = "",
    cursor = 0;
  const inverse = [];
  for (const op of ops) {
    let start = op.start;
    for (const change of external) {
      if (
        change.start + change.old.length <= op.start &&
        change.start < op.start
      )
        start += change.value.length - change.old.length;
      else if (
        change.start < op.start + op.old.length ||
        change.start === op.start
      ) {
        const line = position(current, start);
        check(false, "conflict", {
          line,
          current: current
            .split("\n")
            .slice(line - 1, line + 2)
            .join("\n"),
        });
      }
    }
    check(
      start >= cursor && current.slice(start, start + op.old.length) === op.old,
      "overlap",
    );
    result += current.slice(cursor, start);
    inverse.push({ start: result.length, old: op.value, value: op.old });
    result += op.value;
    cursor = start + op.old.length;
  }
  result += current.slice(cursor);
  for (const op of inverse) {
    op.left = result.slice(Math.max(0, op.start - 24), op.start);
    op.right = result.slice(
      op.start + op.old.length,
      op.start + op.old.length + 24,
    );
    op.line = position(result, op.start);
  }
  return { result, inverse };
}
function reverse(current, row, exact) {
  const ops = row.inverse.map((op) => {
    let at = op.start;
    if (!exact) {
      const key = op.left + op.old + op.right;
      check(
        key &&
          current.indexOf(key) >= 0 &&
          current.indexOf(key) === current.lastIndexOf(key),
        "undo_conflict",
      );
      at = current.indexOf(key) + op.left.length;
    }
    check(current.slice(at, at + op.old.length) === op.old, "undo_conflict");
    return { ...op, start: at };
  });
  return applyOperations(current, ops);
}
// Preserve escaped pipes without relying on RegExp lookbehind in older WKWebView.
function splitCells(line) {
  const cells = [""];
  let escaped = false;
  for (const ch of line) {
    if (ch === "|" && !escaped) cells.push("");
    else cells[cells.length - 1] += ch;
    escaped = ch === "\\" && !escaped;
  }
  return cells;
}
function structureEdits(text, a) {
  const lines = text.split("\n");
  if (a.kind === "move_section") {
    const headings = sections(text);
    const source = headings.find((h) => h.line === a.line);
    check(
      source &&
        Number.isInteger(a.before) &&
        a.before > 0 &&
        a.before <= lines.length &&
        (a.before < a.line || a.before > source.end),
    );
    const block = lines.slice(a.line - 1, source.end).join("\n");
    const newline = source.end < lines.length ? "\n" : "";
    return [
      {
        kind: "range",
        line: a.line,
        end: Math.min(lines.length, source.end + 1),
        old_text: block + newline + (lines[source.end] ?? ""),
        new_text: lines[source.end] ?? "",
      },
      { kind: "insert", line: a.before, new_text: block + "\n" },
    ];
  }
  if (
    !["add_row", "remove_row", "add_column", "remove_column"].includes(a.kind)
  )
    return [structured(text, a)];
  const table = parser
    .parse(text, {})
    .find(
      (t) =>
        t.type === "table_open" &&
        t.level === 0 &&
        t.map[0] < a.line &&
        t.map[1] >= a.line,
    );
  check(table, "table_not_found");
  const [start, end] = table.map;
  const before = lines.slice(start, end);
  const cells = before.map((s) => {
    const row = splitCells(s.trim());
    if (row[0] === "") row.shift();
    if (row.at(-1) === "") row.pop();
    return row;
  });
  const width = cells[0].length;
  check(
    cells.every((row) => row.length === width),
    "irregular_table",
  );
  const values = a.values ?? [];
  check(
    Array.isArray(values) &&
      values.every((v) => typeof v === "string" && !/[\n\r|]/.test(v)),
  );
  if (a.kind === "add_row") {
    check(values.length === width);
    cells.splice(
      Math.max(a.line - start, 2),
      0,
      values.map((v) => " " + v + " "),
    );
  } else if (a.kind === "remove_row") {
    check(a.line - start > 2);
    cells.splice(a.line - start - 1, 1);
  } else {
    const add = a.kind === "add_column";
    check(
      Number.isInteger(a.column) &&
        a.column >= 1 &&
        a.column <= width + Number(add),
    );
    check(add ? values.length === cells.length - 1 : width > 1);
    for (const [i, row] of cells.entries()) {
      if (add)
        row.splice(
          a.column - 1,
          0,
          i === 1 ? " --- " : " " + values[i > 1 ? i - 1 : i] + " ",
        );
      else row.splice(a.column - 1, 1);
    }
  }
  return [
    {
      kind: "range",
      line: start + 1,
      end,
      old_text: before.join("\n"),
      new_text: cells.map((row) => "|" + row.join("|") + "|").join("\n"),
    },
  ];
}
function structured(text, a) {
  const lines = text.split("\n"),
    line = lines[a.line - 1];
  check(Number.isInteger(a.line) && typeof line === "string");
  let value;
  if (a.kind === "task") {
    check(/^\s*[-*+] \[[ xX]\]/.test(line) && typeof a.checked === "boolean");
    value = line.replace(/\[[ xX]\]/, a.checked ? "[x]" : "[ ]");
  } else if (a.kind === "cell") {
    check(
      parser
        .parse(text, {})
        .some((t) => t.type === "tr_open" && t.map?.[0] === a.line - 1),
    );
    const cells = splitCells(line),
      index = a.column - 1 + (line.trimStart().startsWith("|") ? 1 : 0);
    check(
      Number.isInteger(a.column) &&
        a.column >= 1 &&
        index < cells.length - Number(line.trimEnd().endsWith("|")) &&
        typeof a.value === "string" &&
        !/[\n\r|]/.test(a.value),
    );
    cells[index] = " " + a.value + " ";
    value = cells.join("|");
  } else check(false);
  return {
    line: a.line,
    end: a.line,
    kind: "range",
    old_text: line,
    new_text: value,
  };
}
export function agentNotes(store, ui = {}) {
  const snapshots = new Map();
  return async function run(tool, a = {}, permissions = {}, local = false) {
    const level = (book) =>
      Object.hasOwn(permissions, book) ? permissions[book] : 2;
    const allowed = (book) => level(book) > 0;
    const writable = (book) => check(level(book) === 2, "read_only");
    const { notes, books } = await store.catalog({
      includeBook: allowed,
      includeNote: (id) =>
        tool === "search" || tool === "list" || a.note_id === id,
      metadataOnly: tool === "list",
    });
    const book = books.find((b) => b.id === a.book_id);
    const note = notes.find((n) => n.id === a.note_id);
    const summary = ({ id, title, bookId, updated }) => ({
      id,
      title,
      book_id: bookId,
      updated,
    });
    if (tool === "list")
      return {
        books: books.filter((b) => allowed(b.id)).map(summary),
        notes: notes
          .filter(
            (n) => allowed(n.bookId) && (!a.book_id || a.book_id === n.bookId),
          )
          .map(summary),
      };
    if (tool === "search") {
      check(typeof a.query === "string" && a.query.length);
      const hits = [];
      for (const n of notes)
        if (allowed(n.bookId) && (!a.book_id || a.book_id === n.bookId)) {
          const lines = n.markdown.split("\n");
          for (const [i, s] of lines.entries())
            if (s.toLowerCase().includes(a.query.toLowerCase())) {
              hits.push({
                note_id: n.id,
                title: n.title,
                line: i + 1,
                text: lines
                  .slice(Math.max(0, i - 1), i + 2)
                  .join("\n")
                  .slice(0, 2048),
              });
              if (hits.length === 100) return { hits, truncated: true };
            }
        }
      return { hits };
    }
    if (tool === "trash" || tool === "restore") {
      const rows = [];
      for (const [type, items] of [
        ["book", await store.deletedBooks()],
        ["note", await store.deletedNotes()],
      ])
        for (const row of items) {
          const [, bid, nid] = row.original.split("/");
          if (
            !validId(bid) ||
            !allowed(bid) ||
            row.original !==
              (type === "book" ? "books/" + bid : "books/" + bid + "/" + nid) ||
            (type === "note" && !validId(nid))
          )
            continue;
          rows.push({
            type,
            id: nid || bid,
            title: row.title,
            book_id: bid,
            row,
          });
        }
      if (tool === "trash")
        return { items: rows.map(({ row, ...meta }) => meta) };
      const item = rows.find((r) => r.type === a.type && r.id === a.id);
      check(item, "not_found");
      writable(item.book_id);
      if (item.type === "book") await store.restoreBook(item.row);
      else await store.restoreNote(item.row);
      return { ok: true };
    }
    if (tool === "create_book") {
      check(a.title?.trim());
      return summary(await store.createBook(a.title));
    }
    if (["delete_book", "create_note"].includes(tool)) {
      check(book && allowed(book.id), "not_found");
      writable(book.id);
      if (tool === "delete_book") {
        await store.deleteBook(book);
        return { ok: true };
      }
      check(a.title?.trim());
      return summary(await store.createNote(book, a.title));
    }
    check(note && validId(note.id) && allowed(note.bookId), "not_found");
    check(!ui.stale?.(note), "stale_editor");
    const text = note.markdown,
      rev = await revision(text);
    const key = note.path + ":" + rev;
    const path = note.path + "/.agent-history.json";
    if (tool === "read" || tool === "outline") {
      if (text.length <= 4000000) {
        snapshots.set(key, text);
        while (snapshots.size > 16)
          snapshots.delete(snapshots.keys().next().value);
      }
      const [from, to] = range(text, a);
      return {
        revision: rev,
        ...(tool === "outline"
          ? { sections: sections(text) }
          : { text: text.slice(from, to), line: position(text, from) }),
      };
    }
    if (tool === "attachments")
      return {
        items:
          (await store.json(note.path + "/.attachments.json"))?.entries || {},
      };
    if (
      ["read_attachment", "restore_attachment", "delete_attachment"].includes(
        tool,
      )
    ) {
      check(
        typeof a.filename === "string" &&
          !/[\\/:]/.test(a.filename) &&
          !a.filename.startsWith("."),
      );
      const state = await store.json(note.path + "/.attachments.json");
      check(state && Object.hasOwn(state.entries, a.filename), "not_found");
      if (tool === "read_attachment")
        return {
          data: await store.io.readBinary(
            note.path + "/reference/" + a.filename,
          ),
        };
      writable(note.bookId);
      if (tool === "restore_attachment")
        await store.restoreAttachment(note, a.filename);
      else await store.recycleAttachment(note, a.filename);
      return { ok: true };
    }
    writable(note.bookId);
    if (tool === "add_attachment")
      return store.importAttachment(note, a.name, a.data);
    if (tool === "delete_note") {
      await store.deleteNote(note);
      return { ok: true };
    }
    if (tool === "move_note") {
      check(book && allowed(book.id), "not_found");
      writable(book.id);
      await store.moveNote(note, book);
      return { ok: true };
    }
    if (tool === "rename_note") {
      check(a.title?.trim());
      await store.renameNote(note, a.title);
      return { ok: true };
    }
    const rows = await store.json(path, []);
    if (tool === "history" && local) return { rows };
    let plan;
    if (tool === "undo" && local) {
      const row = rows.find((x) => x.id === a.id);
      check(row, "not_found");
      plan = reverse(text, row, row.after === rev);
    } else if (tool === "append") {
      check(typeof a.text === "string" && a.text.length);
      plan = applyOperations(text, [
        { start: text.length, old: "", value: a.text },
      ]);
    } else {
      check(["patch", "edit", "structure"].includes(tool), "unknown_tool");
      const base =
        a.revision === rev ? text : snapshots.get(note.path + ":" + a.revision);
      check(base !== undefined, "refresh_revision");
      const edits =
        tool === "edit"
          ? [a]
          : tool === "structure"
            ? structureEdits(base, a)
            : a.edits;
      plan = patch(base, text, edits);
    }
    const { result, inverse } = plan;
    if (result === text) return { revision: rev, changes: 0 };
    const after = await revision(result);
    check(!ui.busy?.(), "editor_busy");
    await store.put(
      path,
      [{ id: id(), at: Date.now(), tool, after, inverse }, ...rows].slice(
        0,
        100,
      ),
    );
    try {
      await store.save(note, result);
    } catch (error) {
      await store.put(path, rows);
      throw error;
    }
    await ui.changed?.(note, text, inverse);
    return {
      revision: after,
      changes: inverse.length,
      lines: inverse.map((x) => x.line),
    };
  };
}
