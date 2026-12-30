import test from "node:test";
import assert from "node:assert/strict";
import { agentNotes, patch } from "../src/agent.mjs";
import { setup } from "./fixtures.mjs";

test("edits rebase on unrelated changes but never on changed or ambiguous targets", () => {
  const edits = [{ old_text: "Friday", new_text: "Monday" }];
  assert.equal(
    patch("on Friday", "due on Friday", edits).result,
    "due on Monday",
  );
  assert.throws(() => patch("on Friday", "on Thursday", edits), /conflict/);
  assert.throws(() => patch("Friday Friday", "Friday Friday", edits), /unique/);
  assert.throws(
    () => patch("Friday", "Friday", edits.concat(edits)),
    /overlap/,
  );
});
test("scoped search, edits, history, undo and permission enforcement", async () => {
  const { store, note, book } = await setup();
  const call = agentNotes(store),
    args = { note_id: note.id };
  await store.save(note, "# Title\nFriday\n## Todo\n- [ ] test\n");
  const read = await call("read", { ...args, section: "Todo" });
  assert.equal(read.line, 3);
  assert.equal((await call("outline", args)).sections.length, 2);
  await store.save(note, "intro\n" + note.markdown);
  await call("structure", {
    ...args,
    kind: "task",
    checked: true,
    line: 4,
    revision: read.revision,
  });
  assert.match((await call("read", args)).text, /intro[\s\S]*\[x\]/);
  const { rows } = await call("history", args, {}, true);
  assert.equal(rows.length, 1);
  assert.ok(!(await store.files()).some((x) => x.includes("agent-history")));
  await assert.rejects(call("undo", { ...args, id: rows[0].id }));
  await call("undo", { ...args, id: rows[0].id }, {}, true);
  assert.equal((await call("read", args)).text, note.markdown);
  const blocked = { [book.id]: 0 };
  assert.deepEqual(
    (await call("search", { query: "Friday" }, blocked)).hits,
    [],
  );
  assert.equal((await call("list", {}, blocked)).notes.length, 0);
  await assert.rejects(call("read", args, blocked));
  await assert.rejects(call("delete_note", args, { [book.id]: 1 }));
  await call("delete_note", args);
  assert.equal((await call("trash", {}, blocked)).items.length, 0);
  await assert.rejects(call("restore", { type: "note", id: note.id }, blocked));
  await call("restore", { type: "note", id: note.id });
  assert.equal((await call("read", args)).text, note.markdown);
});
test("table cell, all-or-nothing patch and capped history", async () => {
  const { store, note } = await setup();
  const call = agentNotes(store),
    args = { note_id: note.id };
  await store.save(note, "|key|value|\n|---|---|\n|a|b|\n");
  const { revision } = await call("read", args);
  await assert.rejects(
    call("patch", {
      ...args,
      revision,
      edits: [
        { old_text: "key", new_text: "x" },
        { old_text: "missing", new_text: "" },
      ],
    }),
  );
  assert.equal((await call("read", args)).text, note.markdown);
  await call("structure", {
    ...args,
    revision,
    kind: "cell",
    line: 3,
    column: 2,
    value: "c",
  });
  assert.match((await call("read", args)).text, /a\| c \|/);
  for (let i = 0; i < 101; i++) await call("append", { ...args, text: "!" });
  assert.equal((await call("history", args, {}, true)).rows.length, 100);
});
test("structured row, column and heading moves preserve adjacent blocks", async () => {
  const { store, note } = await setup();
  const call = agentNotes(store),
    note_id = note.id;
  await store.save(note, "# A\npara\n# B\n| a | b |\n|---|---|\n| 1 | 2 |\n");
  const apply = async (args) =>
    call("structure", {
      note_id,
      revision: (await call("read", { note_id })).revision,
      ...args,
    });
  await apply({ kind: "add_row", line: 6, values: ["3", "4"] });
  await apply({
    kind: "add_column",
    line: 4,
    column: 3,
    values: ["c", "5", "6"],
  });
  assert.match((await call("read", { note_id })).text, /3 \| 4 \| 6/);
  await apply({ kind: "remove_column", line: 6, column: 2 });
  await apply({ kind: "remove_row", line: 6 });
  await apply({ kind: "move_section", line: 3, before: 1 });
  assert.match(
    (await call("read", { note_id })).text,
    /^# B[\s\S]+3 \| 6[\s\S]+# A\npara/,
  );
});
