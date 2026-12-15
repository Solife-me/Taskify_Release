import assert from "node:assert/strict";
import test from "node:test";
import { voiceRecoveryTaskTitles } from "../src/voiceRecovery.ts";

test("voice recovery separates adjacent unpunctuated requests and removes exact repeats", () => {
  const transcript = "I need to fix the dictation feature I need to update the relay and then I also need to build a chess app I need to fix the dictation feature";
  assert.deepEqual(voiceRecoveryTaskTitles(transcript), [
    "fix the dictation feature",
    "update the relay",
    "build a chess app",
  ]);
});

test("voice recovery keeps passive chores with adjacent subjects", () => {
  const transcript = "Just let me know when you're done with that Start talking Chessboard needs to be set up outside toys need to be put away Inside kitchen picnic table to be brought outside Porch needs to be blowed off";
  assert.deepEqual(voiceRecoveryTaskTitles(transcript), [
    "Chessboard needs to be set up",
    "outside toys need to be put away",
    "Inside kitchen picnic table to be brought outside",
    "Porch needs to be blowed off",
  ]);
});

test("voice recovery rejects chatter and spoken cancellations", () => {
  assert.deepEqual(voiceRecoveryTaskTitles("Can you hear me"), []);
  assert.deepEqual(voiceRecoveryTaskTitles("I need to book flights never mind"), []);
  assert.deepEqual(voiceRecoveryTaskTitles("   "), []);
});
