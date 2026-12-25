import type { SupabaseClient } from "@supabase/supabase-js";

export async function cleanupTelegramWizardMessages(
  chatId: number,
  promptMessageId: number | null | undefined,
  responseMessageId: number | undefined,
  removeMessage: (chatId: number | string, messageId: number) => Promise<boolean>,
): Promise<void> {
  const messageIds = [...new Set(
    [promptMessageId, responseMessageId]
      .filter((messageId): messageId is number =>
        Number.isSafeInteger(messageId) && Number(messageId) > 0),
  )];
  for (const messageId of messageIds) {
    try {
      if (!await removeMessage(chatId, messageId)) {
        console.warn("Telegram campaign wizard message cleanup was not permitted");
      }
    } catch (error) {
      console.warn(
        "Telegram campaign wizard message cleanup failed",
        error instanceof Error ? error.message : "Unknown Telegram deletion error",
      );
    }
  }
}

export async function trackTelegramWizardPrompt(
  admin: SupabaseClient,
  wizardId: string,
  version: number,
  messageId: number,
): Promise<void> {
  const { data, error } = await admin
    .from("telegram_advertiser_wizards")
    .update({ setup_prompt_message_id: messageId })
    .eq("id", wizardId)
    .eq("version", version)
    .eq("status", "collecting")
    .select("id")
    .maybeSingle();
  if (error || !data) {
    console.warn(
      "Telegram campaign prompt message could not be tracked",
      error?.message ?? "The active wizard was not found",
    );
  }
}
