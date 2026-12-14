-- Chat, part 3: apply AFTER the chat function that writes through the service role is deployed
-- (rollout order in docs/chat-api.md). From here on only the chat function writes messages and
-- attachments, and the raw transcript (api_json) and retrieval candidates never reach a client.
-- Every column the app was told to read stays readable, so old history queries keep working.

revoke select, insert, update on public.chat_messages from authenticated;
grant select (id, seq, conversation_id, owner_id, role, text, attachments, tools, memories, status,
              model, usage, created_at, request_id, reply_to, replaced_by, "references", actions, error_code)
  on public.chat_messages to authenticated;
-- delete stays (deleting a conversation cascades; the app may also delete single rows of its own)

revoke insert, update on public.chat_attachments from authenticated;
