// The server must accept every beat the game lets a player make (and refuse ones it doesn't).
// Run: node tests/server-rules.mjs   (after node scripts/build-server.mjs)
import { CONFIG, lanesOf, dayPuzzle, modePuzzle, crowdBeats } from "../server/submit-run/core.js";
import { cleanBeat } from "../server/submit-run/logic.js";
let ok = 0, bad = [];
const check = (name, fn, expectOk) => { try { fn(); if (expectOk) ok++; else bad.push(name + ": accepted but should be refused"); } catch (e) { if (expectOk) bad.push(name + ": " + e.message); else ok++; } };
for (let d = 1; d <= 60; d++) for (const [g, pz] of [["day", dayPuzzle(d)], ["mode", modePuzzle(d)]]) {
  // the pretend crowd's Chords part is random filler (can pile 5 on a step, which players can't), so it's left out here
  crowdBeats(pz).forEach((b, i) => check(`day ${d} ${g} crowd beat ${i}`, () => cleanBeat(pz, Object.assign({}, b, { chords: [] })), true));
  const lanes = lanesOf(pz), mel = lanes.find(L => L.id === "mel"), bass = lanes.find(L => L.id === "bass");
  if (mel) {
    const rows = mel.show || [0, 1, 2, 3, 4, 5, 6, 7];
    const chord = rows.slice(0, CONFIG.CHORD_MAX).map(row => ({ step: 0, row }));
    if (chord.length === CONFIG.CHORD_MAX && chord.length <= mel.budget) check(`day ${d} ${g} melody chord of ${CONFIG.CHORD_MAX}`, () => cleanBeat(pz, { mel: chord }), true);
    if (rows.length > CONFIG.CHORD_MAX && mel.budget > CONFIG.CHORD_MAX) check(`day ${d} ${g} melody chord too big`, () => cleanBeat(pz, { mel: rows.slice(0, CONFIG.CHORD_MAX + 1).map(row => ({ step: 0, row })) }), false);
  }
  if (bass) { const r = bass.show || [0, 1]; if (r.length > 1) check(`day ${d} ${g} two 808 notes on one step`, () => cleanBeat(pz, { bass: [{ step: 0, row: r[0] }, { step: 0, row: r[1] }] }), false); }
}
console.log(bad.length ? "FAIL\n" + bad.slice(0, 15).join("\n") + (bad.length > 15 ? `\n… ${bad.length - 15} more` : "") : `server rules ok (${ok} checks)`);
process.exit(bad.length ? 1 : 0);
