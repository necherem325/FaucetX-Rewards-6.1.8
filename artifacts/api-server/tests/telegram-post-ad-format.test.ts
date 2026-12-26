import assert from "node:assert/strict";
import test from "node:test";
import { telegramPostAdNoTaskResponse } from "../src/lib/telegram-post-ad-format.ts";

test("View Post empty state includes retry, earning and Home navigation", () => {
  const response = telegramPostAdNoTaskResponse(
    "00000000-0000-4000-8000-000000000102",
    3,
  );
  assert.equal(response.text, "😞 No tasks available right now");
  assert.deepEqual(
    response.replyMarkup.inline_keyboard.flat().map(({ text }) => text),
    ["🔄 Try Again", "💸 Back to Start Earning", "🏠 Home"],
  );
  assert.equal(
    response.replyMarkup.inline_keyboard[0]?.[0]?.callback_data,
    "pa:again:00000000-0000-4000-8000-000000000102:3",
  );
});

test("View Post empty state escapes notices and distinguishes isolated tests", () => {
  const response = telegramPostAdNoTaskResponse("test", 0, true, "<Notice>");
  assert.equal(
    response.text,
    "&lt;Notice&gt;\n\nNo isolated test posts are available right now.",
  );
});
