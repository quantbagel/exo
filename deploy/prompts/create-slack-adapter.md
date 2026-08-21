This is a one-shot setup instruction, not a conversation. Do exactly this and nothing else.

Call `list_adapters`. If an adapter named `slack` already exists, reply with its adapter id and stop.

Otherwise call `create_adapter` with exactly this configuration:

```json
{
  "name": "slack",
  "source": "library",
  "config": {
    "type": "slack",
    "botTokenSecretId": "slack-bot-token",
    "signingSecretId": "slack-signing-secret",
    "port": 3939,
    "path": "/slack/events",
    "defaultChannelId": null,
    "trigger": "mentions_only",
    "allowedChannels": $ALLOWED_CHANNELS_JSON,
    "allowBots": false,
    "threadReplies": true,
    "progressMode": "$SLACK_PROGRESS_MODE",
    "progressLabel": "$SLACK_BOT_LABEL",
    "conversationScope": "target"
  }
}
```

Do not send any adapter messages. Do not create scheduled tasks. Reply with the adapter id.
