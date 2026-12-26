function escapeHtml(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

export function telegramPostAdNoTaskResponse(
  browseId: string,
  version: number,
  adminTest = false,
  notice?: string,
) {
  const message = adminTest
    ? "No isolated test posts are available right now."
    : "😞 No tasks available right now";
  return {
    text: `${notice ? `${escapeHtml(notice)}\n\n` : ""}${message}`,
    replyMarkup: {
      inline_keyboard: [
        [{
          text: "🔄 Try Again",
          callback_data: `pa:again:${browseId}:${version.toString(36)}`,
        }],
        [{ text: "💸 Back to Start Earning", callback_data: "pa:again:earning:0" }],
        [{ text: "🏠 Home", callback_data: "pa:again:home:0" }],
      ],
    },
  };
}
