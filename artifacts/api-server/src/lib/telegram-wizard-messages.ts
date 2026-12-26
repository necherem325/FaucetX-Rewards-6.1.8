import type { SupabaseClient } from "@supabase/supabase-js";

export async function cleanupTelegramWizardMessages(
  chatId: number,
  promptMessageId: number | null | undefined,
  responseMessageId: number | undefined,
  removeMessage: (
    chatId: number | string,
    messageId: number,
  ) => Promise<{ success: boolean; errorDescription?: string }>,
  context: { campaignType: string; step: string },
): Promise<void> {
  const currentPromptMessageId = isMessageId(promptMessageId) ? promptMessageId : undefined;
  const currentUserResponseMessageId = isMessageId(responseMessageId)
    ? responseMessageId
    : undefined;
  const messages = [
    ...(currentPromptMessageId === undefined
      ? []
      : [{ kind: "bot_prompt" as const, id: currentPromptMessageId }]),
    ...(currentUserResponseMessageId === undefined ||
        currentUserResponseMessageId === currentPromptMessageId
      ? []
      : [{ kind: "user_response" as const, id: currentUserResponseMessageId }]),
  ];
  for (const message of messages) {
    let result: { success: boolean; errorDescription?: string };
    try {
      result = await removeMessage(chatId, message.id);
    } catch (error) {
      result = {
        success: false,
        errorDescription: error instanceof Error ? error.message : "Telegram deletion failed.",
      };
    }
    console.info({
      event: "telegram_campaign_wizard_message_cleanup",
      campaign_type: context.campaignType,
      wizard_step: context.step,
      chat_id: chatId,
      bot_prompt_message_id: currentPromptMessageId ?? null,
      user_response_message_id: currentUserResponseMessageId ?? null,
      deletion_target: message.kind,
      deletion_message_id: message.id,
      deletion_succeeded: result.success,
      ...(result.errorDescription ? { telegram_api_error_description: result.errorDescription } : {}),
    });
  }
}

function isMessageId(messageId: number | null | undefined): messageId is number {
  return Number.isSafeInteger(messageId) && Number(messageId) > 0;
}

export async function trackTelegramWizardPrompt(
  admin: SupabaseClient,
  wizardId: string,
  messageId: number,
  context: { campaignType: string; step: string; chatId: number },
): Promise<void> {
  const { data, error } = await admin
    .from("telegram_advertiser_wizards")
    .update({ setup_prompt_message_id: messageId })
    .eq("id", wizardId)
    .eq("campaign_type", context.campaignType)
    .eq("status", "collecting")
    .eq("step", context.step)
    .select("setup_prompt_message_id")
    .maybeSingle();
  const tracked = !error && data?.setup_prompt_message_id === messageId;
  console.info({
    event: "telegram_campaign_wizard_prompt_tracking",
    campaign_type: context.campaignType,
    wizard_step: context.step,
    chat_id: context.chatId,
    bot_prompt_message_id: messageId,
    prompt_tracking_succeeded: tracked,
    ...(!tracked
      ? { tracking_error_description: error?.message ?? "Prompt ID was not persisted on the active wizard." }
      : {}),
  });
  if (!tracked) {
    console.error("Telegram campaign prompt tracking failed; the wizard may not be able to delete this prompt.");
  }
}
