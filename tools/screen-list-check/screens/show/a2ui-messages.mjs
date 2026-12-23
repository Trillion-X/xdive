/** A saved screen file carries A2UI v0.9 messages. The upstream processor owns their schema. */
export function isA2UIv09(messages) {
  return Array.isArray(messages) && messages.length > 0 && messages.every(message => message?.version === 'v0.9');
}
